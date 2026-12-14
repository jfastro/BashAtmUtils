#!/usr/bin/env python3
"""
pbs_qdel_gui.py - pick PBS jobs in a window and delete them with qdel.

Lists your jobs (from `qstat -u USER`), lets you filter and multi-select
them, then runs `qdel` on the selection after a confirmation dialog.

Usage:
    pbs_qdel_gui.py                  # your own jobs
    pbs_qdel_gui.py --user someone   # another user's jobs (qdel needs rights)
    pbs_qdel_gui.py --dry-run        # start with "Dry run" ticked
    pbs_qdel_gui.py --demo           # fake jobs, no PBS needed (try the GUI)

Needs only the Python 3 standard library (tkinter). On a remote login node
connect with X forwarding (ssh -X / ssh -Y) so the window can open.

Keys:  Ctrl-A select all shown   Esc clear selection   Delete  qdel selection
       F5 refresh                Double-click a row    show `qstat -f` for it
"""

import argparse
import getpass
import queue
import random
import re
import shutil
import subprocess
import sys
import threading

try:
    import tkinter as tk
    from tkinter import ttk, messagebox
except ImportError:  # pragma: no cover
    sys.exit("tkinter is not available in this Python. "
             "Try another python3 (e.g. a module/conda env with Tk).")


# Columns shown in the table: (key, heading, width)
COLUMNS = [
    ("jobid",    "Job ID",      190),
    ("name",     "Job name",    280),
    ("user",     "User",         90),
    ("queue",    "Queue",       110),
    ("state",    "S",            35),
    ("nodes",    "NDS",          50),
    ("tasks",    "TSK",          50),
    ("mem",      "Req'd mem",    80),
    ("req_time", "Req'd time",   80),
    ("elapsed",  "Elapsed",      80),
]

# Standard 11-column layout of `qstat -u` (PBS Pro and Torque)
QSTAT_FIELDS = ["jobid", "user", "queue", "name", "sessid", "nodes",
                "tasks", "mem", "req_time", "state", "elapsed"]

STATE_NAMES = {
    "Q": "Queued", "R": "Running", "H": "Held", "W": "Waiting",
    "E": "Exiting", "B": "Array (running)", "S": "Suspended",
    "U": "User-suspended", "T": "Transit", "M": "Moved",
    "X": "Subjob finished", "F": "Finished", "C": "Completed",
}

QDEL_BATCH = 50  # ids per qdel call


# --------------------------------------------------------------------------
# PBS helpers
# --------------------------------------------------------------------------

def run_cmd(cmd, timeout=120):
    """Run a command; return (returncode, stdout, stderr). Python 3.6-safe."""
    try:
        p = subprocess.Popen(cmd, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, universal_newlines=True)
    except OSError as exc:
        return 127, "", str(exc)
    try:
        out, err = p.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        p.kill()
        out, err = p.communicate()
        err += "\n(timed out after %d s)" % timeout
        return 124, out, err
    return p.returncode, out, err


def clean_jobid(jobid):
    """Torque/PBS may truncate long ids with '*'; fall back to the sequence
    number (e.g. '1234' or '1234[]'), which qdel resolves on the default
    server."""
    if jobid.endswith("*") or jobid.endswith("+"):
        return jobid.rstrip("*+").split(".", 1)[0]
    return jobid


def parse_qstat(text):
    """Parse the table printed by `qstat -u USER [-w]` into a list of dicts."""
    lines = text.splitlines()
    dash_idx = None
    for i, line in enumerate(lines):
        s = line.strip()
        if s and "-" in s and set(s) <= set("- "):
            dash_idx = i
            break
    if dash_idx is None:
        return []

    starts = [m.start() for m in re.finditer(r"-+", lines[dash_idx])]
    jobs = []
    for line in lines[dash_idx + 1:]:
        if not line.strip():
            continue
        if line[:1].isspace():          # comment lines (qstat -s etc.)
            continue
        tokens = line.split()
        if len(tokens) == len(QSTAT_FIELDS):
            values = tokens               # robust even if a field overflowed
        elif len(starts) == len(QSTAT_FIELDS):
            values = []
            for k, st in enumerate(starts):
                end = starts[k + 1] if k + 1 < len(starts) else None
                values.append(line[st:end].strip())
        else:                             # unknown layout: best effort
            job = {"jobid": tokens[0], "name": " ".join(tokens[1:])}
            job["jobid"] = clean_jobid(job["jobid"])
            jobs.append(job)
            continue
        job = dict(zip(QSTAT_FIELDS, values))
        job["jobid"] = clean_jobid(job["jobid"])
        jobs.append(job)
    return jobs


def get_jobs(qstat, user):
    """Return (jobs, error_message). Tries the wide format first."""
    rc, out, err = run_cmd([qstat, "-u", user, "-w"])
    if rc != 0 and re.search(r"(invalid|unknown|illegal).*option|usage",
                             err, re.IGNORECASE):
        rc, out, err = run_cmd([qstat, "-u", user])   # e.g. Torque: no -w
    if rc != 0:
        # PBS returns non-zero with no output when the user has no jobs on
        # some versions; treat an empty stderr as "no jobs".
        if not err.strip():
            return [], None
        return [], err.strip()
    return parse_qstat(out), None


# --------------------------------------------------------------------------
# Demo backend (no PBS needed)
# --------------------------------------------------------------------------

class DemoPBS:
    def __init__(self, user):
        self.user = user
        names = ["gem_run_d1", "snh-b03-e25_m01", "postproc", "nudge_test",
                 "pack_output", "archive_2026", "spin_up", "diag_tm"]
        self.jobs = []
        for i in range(25):
            st = random.choice("RRQQQH")
            self.jobs.append({
                "jobid": "%d.pbs01" % (812300 + i), "user": user,
                "queue": random.choice(["development", "production", "xfer"]),
                "name": "%s_%02d" % (random.choice(names), i),
                "sessid": "--", "nodes": str(random.choice([1, 1, 2, 4])),
                "tasks": str(random.choice([1, 40, 80, 160])),
                "mem": random.choice(["--", "8gb", "180gb"]),
                "req_time": random.choice(["01:00", "03:00", "06:00"]),
                "state": st,
                "elapsed": "00:%02d" % random.randint(1, 59) if st == "R" else "--",
            })

    def get_jobs(self):
        return [dict(j) for j in self.jobs], None

    def qdel(self, ids, force=False):
        gone = set(ids)
        self.jobs = [j for j in self.jobs if j["jobid"] not in gone]
        return 0, "", ""

    def qstat_full(self, jobid):
        for j in self.jobs:
            if j["jobid"] == jobid:
                return 0, "\n".join("    %s = %s" % kv for kv in j.items()), ""
        return 1, "", "qstat: Unknown Job Id %s" % jobid


class RealPBS:
    def __init__(self, user, qstat, qdel):
        self.user, self.qstat, self.qdel_cmd = user, qstat, qdel

    def get_jobs(self):
        return get_jobs(self.qstat, self.user)

    def qdel(self, ids, force=False):
        cmd = [self.qdel_cmd] + (["-W", "force"] if force else []) + list(ids)
        return run_cmd(cmd)

    def qstat_full(self, jobid):
        return run_cmd([self.qstat, "-f", jobid])


# --------------------------------------------------------------------------
# GUI
# --------------------------------------------------------------------------

class QdelApp(tk.Tk):
    AUTO_REFRESH_MS = 30000

    def __init__(self, backend, user, dry_run=False, demo=False):
        super().__init__()
        self.backend = backend
        self.user = user
        self.jobs = []
        self.sort_key, self.sort_reverse = "jobid", False
        self._results = queue.Queue()
        self._busy = False
        self._auto_id = None

        self.title("PBS job killer - %s%s" % (user, "  [DEMO]" if demo else ""))
        self.geometry("1100x640")
        self.minsize(700, 400)

        self.var_filter = tk.StringVar()
        self.var_state = tk.StringVar(value="All")
        self.var_force = tk.BooleanVar(value=False)
        self.var_dry = tk.BooleanVar(value=dry_run)
        self.var_auto = tk.BooleanVar(value=False)
        self.var_status = tk.StringVar(value="")

        self._build()
        self._bind_keys()
        self.after(100, self._poll_results)
        self.refresh()

    # ---- layout --------------------------------------------------------
    def _build(self):
        top = ttk.Frame(self, padding=(8, 8, 8, 4))
        top.pack(fill="x")
        ttk.Label(top, text="Filter:").pack(side="left")
        ent = ttk.Entry(top, textvariable=self.var_filter, width=30)
        ent.pack(side="left", padx=(4, 12))
        self.var_filter.trace_add("write", lambda *a: self._populate())
        ttk.Label(top, text="State:").pack(side="left")
        cb = ttk.Combobox(top, textvariable=self.var_state, width=16,
                          state="readonly",
                          values=["All"] + ["%s - %s" % kv for kv in
                                            sorted(STATE_NAMES.items())])
        cb.pack(side="left", padx=(4, 12))
        cb.bind("<<ComboboxSelected>>", lambda e: self._populate())
        ttk.Checkbutton(top, text="Auto-refresh (30 s)", variable=self.var_auto,
                        command=self._toggle_auto).pack(side="left")
        self.btn_refresh = ttk.Button(top, text="Refresh (F5)",
                                      command=self.refresh)
        self.btn_refresh.pack(side="right")

        # Paned: table above, log below
        paned = ttk.PanedWindow(self, orient="vertical")
        paned.pack(fill="both", expand=True, padx=8)

        tframe = ttk.Frame(paned)
        self.tree = ttk.Treeview(tframe, columns=[c[0] for c in COLUMNS],
                                 show="headings", selectmode="extended")
        for key, head, width in COLUMNS:
            self.tree.heading(key, text=head,
                              command=lambda k=key: self._sort_by(k))
            anchor = "w" if key in ("jobid", "name", "queue", "user") else "center"
            self.tree.column(key, width=width, anchor=anchor,
                             stretch=(key == "name"))
        vsb = ttk.Scrollbar(tframe, orient="vertical", command=self.tree.yview)
        hsb = ttk.Scrollbar(tframe, orient="horizontal", command=self.tree.xview)
        self.tree.configure(yscrollcommand=vsb.set, xscrollcommand=hsb.set)
        self.tree.grid(row=0, column=0, sticky="nsew")
        vsb.grid(row=0, column=1, sticky="ns")
        hsb.grid(row=1, column=0, sticky="ew")
        tframe.rowconfigure(0, weight=1)
        tframe.columnconfigure(0, weight=1)
        self.tree.tag_configure("R", foreground="#1a7f37")
        self.tree.tag_configure("H", foreground="#9a6700")
        self.tree.bind("<<TreeviewSelect>>", lambda e: self._update_status())
        self.tree.bind("<Double-1>", self._show_details)
        paned.add(tframe, weight=4)

        lframe = ttk.Frame(paned)
        self.log = tk.Text(lframe, height=8, wrap="word", state="disabled",
                           font=("TkFixedFont", 9))
        lsb = ttk.Scrollbar(lframe, orient="vertical", command=self.log.yview)
        self.log.configure(yscrollcommand=lsb.set)
        self.log.pack(side="left", fill="both", expand=True)
        lsb.pack(side="right", fill="y")
        paned.add(lframe, weight=1)

        bot = ttk.Frame(self, padding=8)
        bot.pack(fill="x")
        ttk.Button(bot, text="Select all shown",
                   command=self.select_all).pack(side="left")
        ttk.Button(bot, text="Select none",
                   command=self.select_none).pack(side="left", padx=4)
        ttk.Label(bot, textvariable=self.var_status).pack(side="left", padx=12)
        self.btn_delete = tk.Button(bot, text="qdel selected",
                                    command=self.delete_selected,
                                    bg="#c62828", fg="white",
                                    activebackground="#8e0000",
                                    activeforeground="white", padx=12)
        self.btn_delete.pack(side="right")
        ttk.Checkbutton(bot, text="Dry run (only print commands)",
                        variable=self.var_dry).pack(side="right", padx=8)
        ttk.Checkbutton(bot, text="Force (-W force)",
                        variable=self.var_force).pack(side="right", padx=8)

    def _bind_keys(self):
        self.bind("<F5>", lambda e: self.refresh())
        self.tree.bind("<Control-a>", lambda e: (self.select_all(), "break")[1])
        self.tree.bind("<Escape>", lambda e: self.select_none())
        self.tree.bind("<Delete>", lambda e: self.delete_selected())

    # ---- background work ----------------------------------------------
    def _bg(self, func, callback):
        """Run func() in a thread; deliver its result to callback in Tk."""
        def worker():
            try:
                res = func()
            except Exception as exc:  # report, never crash the GUI
                res = exc
            self._results.put((callback, res))
        threading.Thread(target=worker, daemon=True).start()

    def _poll_results(self):
        try:
            while True:
                callback, res = self._results.get_nowait()
                callback(res)
        except queue.Empty:
            pass
        self.after(100, self._poll_results)

    def _set_busy(self, busy, msg=""):
        self._busy = busy
        state = "disabled" if busy else "normal"
        self.btn_refresh.configure(state=state)
        self.btn_delete.configure(state=state)
        self.configure(cursor="watch" if busy else "")
        if msg:
            self.var_status.set(msg)
        elif not busy:
            self._update_status()

    # ---- actions -------------------------------------------------------
    def refresh(self):
        if self._busy:
            return
        self._set_busy(True, "Querying qstat...")
        self._bg(self.backend.get_jobs, self._on_jobs)

    def _on_jobs(self, res):
        self._set_busy(False)
        if isinstance(res, Exception):
            self.write_log("ERROR running qstat: %s" % res)
            return
        jobs, err = res
        if err:
            self.write_log("qstat: " + err)
        self.jobs = jobs
        self._populate()

    def _populate(self):
        keep = set(self.tree.selection())
        self.tree.delete(*self.tree.get_children())
        text = self.var_filter.get().strip().lower()
        state = self.var_state.get()
        state = None if state == "All" else state.split(" ", 1)[0]

        def sort_val(job):
            v = job.get(self.sort_key, "")
            m = re.match(r"(\d+)", v)
            if self.sort_key == "jobid" and m:
                return (0, int(m.group(1)), v)
            return (1, 0, v.lower())

        for job in sorted(self.jobs, key=sort_val, reverse=self.sort_reverse):
            if state and job.get("state") != state:
                continue
            if text and text not in " ".join(job.values()).lower():
                continue
            jid = job["jobid"]
            if self.tree.exists(jid):   # duplicate id guard
                continue
            self.tree.insert("", "end", iid=jid,
                             values=[job.get(c[0], "") for c in COLUMNS],
                             tags=(job.get("state", ""),))
        still = [i for i in keep if self.tree.exists(i)]
        if still:
            self.tree.selection_set(still)
        self._update_status()

    def _sort_by(self, key):
        if self.sort_key == key:
            self.sort_reverse = not self.sort_reverse
        else:
            self.sort_key, self.sort_reverse = key, False
        self._populate()

    def _update_status(self):
        if self._busy:
            return
        shown = len(self.tree.get_children())
        sel = len(self.tree.selection())
        counts = {}
        for j in self.jobs:
            counts[j.get("state", "?")] = counts.get(j.get("state", "?"), 0) + 1
        summary = ", ".join("%s:%d" % kv for kv in sorted(counts.items()))
        self.var_status.set("%d jobs (%s) | %d shown | %d selected"
                            % (len(self.jobs), summary or "none", shown, sel))

    def select_all(self):
        self.tree.selection_set(self.tree.get_children())

    def select_none(self):
        self.tree.selection_remove(self.tree.selection())

    def delete_selected(self):
        if self._busy:
            return
        ids = list(self.tree.selection())
        if not ids:
            messagebox.showinfo("Nothing selected",
                                "Select one or more jobs first.", parent=self)
            return
        by_id = {j["jobid"]: j for j in self.jobs}
        n_run = sum(1 for i in ids if by_id.get(i, {}).get("state") == "R")
        lines = ["%s  %s  [%s]" % (i, by_id.get(i, {}).get("name", ""),
                                   by_id.get(i, {}).get("state", "?"))
                 for i in ids[:20]]
        if len(ids) > 20:
            lines.append("... and %d more" % (len(ids) - 20))
        msg = "qdel %d job(s)%s?\n\n%s" % (
            len(ids), " (%d running)" % n_run if n_run else "",
            "\n".join(lines))
        if self.var_force.get():
            msg += "\n\n-W force is ON."
        if self.var_dry.get():
            msg = "[DRY RUN - nothing will be deleted]\n\n" + msg
        if not messagebox.askyesno("Confirm qdel", msg, icon="warning",
                                   default="no", parent=self):
            return

        force, dry = self.var_force.get(), self.var_dry.get()
        self._set_busy(True, "Deleting %d job(s)..." % len(ids))

        def work():
            out = []
            for k in range(0, len(ids), QDEL_BATCH):
                chunk = ids[k:k + QDEL_BATCH]
                shown = "qdel %s%s" % ("-W force " if force else "",
                                       " ".join(chunk))
                if dry:
                    out.append(("DRY RUN: " + shown, 0, "", ""))
                    continue
                rc, so, se = self.backend.qdel(chunk, force=force)
                out.append((shown, rc, so, se))
            return out

        self._bg(work, self._on_deleted)

    def _on_deleted(self, res):
        self._set_busy(False)
        if isinstance(res, Exception):
            self.write_log("ERROR running qdel: %s" % res)
        else:
            for shown, rc, so, se in res:
                self.write_log("$ " + shown)
                for txt in (so, se):
                    if txt.strip():
                        self.write_log(txt.rstrip())
                if rc not in (0, None) and not shown.startswith("DRY"):
                    self.write_log("(qdel exit code %d)" % rc)
        self.refresh()

    def _show_details(self, event):
        jid = self.tree.identify_row(event.y)
        if not jid:
            return
        self.write_log("$ qstat -f %s" % jid)
        self._bg(lambda: self.backend.qstat_full(jid),
                 lambda res: self.write_log(
                     str(res) if isinstance(res, Exception)
                     else (res[1] + res[2]).rstrip()))

    def _toggle_auto(self):
        if self._auto_id:
            self.after_cancel(self._auto_id)
            self._auto_id = None
        if self.var_auto.get():
            self._auto_tick()

    def _auto_tick(self):
        self.refresh()
        self._auto_id = self.after(self.AUTO_REFRESH_MS, self._auto_tick)

    def write_log(self, text):
        self.log.configure(state="normal")
        self.log.insert("end", text + "\n")
        self.log.see("end")
        self.log.configure(state="disabled")


# --------------------------------------------------------------------------

def main():
    ap = argparse.ArgumentParser(
        description="GUI for selecting PBS jobs and deleting them with qdel.")
    ap.add_argument("-u", "--user", default=getpass.getuser(),
                    help="whose jobs to list (default: you)")
    ap.add_argument("--qstat", default="qstat", help="qstat command/path")
    ap.add_argument("--qdel", default="qdel", help="qdel command/path")
    ap.add_argument("-n", "--dry-run", action="store_true",
                    help="start with 'Dry run' ticked")
    ap.add_argument("--demo", action="store_true",
                    help="use fake jobs; no PBS required")
    args = ap.parse_args()

    if args.demo:
        backend = DemoPBS(args.user)
    else:
        for exe in (args.qstat, args.qdel):
            if not shutil.which(exe):
                sys.exit("'%s' not found in PATH. Load the PBS module, pass "
                         "--qstat/--qdel, or try --demo." % exe)
        backend = RealPBS(args.user, args.qstat, args.qdel)

    try:
        app = QdelApp(backend, args.user, dry_run=args.dry_run, demo=args.demo)
    except tk.TclError as exc:
        sys.exit("Cannot open a window (%s).\nIs DISPLAY set? On a remote "
                 "host connect with ssh -X or ssh -Y." % exc)
    app.mainloop()


if __name__ == "__main__":
    main()
