#!/usr/bin/env python3
"""
fst_minmax.py -- Find the global min and max of a given nomvar across
all RPN standard (FST) files in a directory.

For both extremes, prints the file path, the record that holds it
(nomvar, typvar, etiket, ip1/ip2/ip3, level, dates, grid) and the
(i, j, k) grid point where it occurs.

Requires rpnpy (e.g. after loading the ECCC rpnpy environment).

Usage:
    fst_minmax.py DIR NOMVAR [-r] [--typvar P] [--etiket LABEL]
                             [--ip1 N] [--ip2 N] [--ip3 N]
                             [--ignore VALUE] [--latlon]

Examples:
    fst_minmax.py /path/to/output TT
    fst_minmax.py /path/to/output UU -r --ip1 93423264
    fst_minmax.py ./pres PN --latlon
"""
import argparse
import os
import sys

import numpy as np

try:
    import rpnpy.librmn.all as rmn
except ImportError:
    sys.exit("ERROR: rpnpy not found. Load the rpnpy environment first.")


def parse_args():
    p = argparse.ArgumentParser(
        description="Find min/max of a nomvar across all FST files in a directory.")
    p.add_argument("directory", help="Directory containing FST files")
    p.add_argument("nomvar", help="Variable name (up to 4 characters, e.g. TT, UU, PN)")
    p.add_argument("-r", "--recursive", action="store_true",
                   help="Also search subdirectories")
    p.add_argument("--typvar", default=" ", help="Restrict to this typvar")
    p.add_argument("--etiket", default=" ", help="Restrict to this etiket")
    p.add_argument("--ip1", type=int, default=-1, help="Restrict to this ip1")
    p.add_argument("--ip2", type=int, default=-1, help="Restrict to this ip2")
    p.add_argument("--ip3", type=int, default=-1, help="Restrict to this ip3")
    p.add_argument("--ignore", type=float, default=None,
                   help="Value to treat as missing (e.g. -999.)")
    p.add_argument("-v", "--verbose", action="store_true",
                   help="Report what happens to each file (for troubleshooting)")
    p.add_argument("--latlon", action="store_true",
                   help="Also print lat/lon of the min and max points")
    return p.parse_args()


def list_files(directory, recursive):
    """Yield every regular file path in the directory (sorted)."""
    if recursive:
        for root, dirs, files in os.walk(directory):
            dirs.sort()
            for f in sorted(files):
                yield os.path.join(root, f)
    else:
        for f in sorted(os.listdir(directory)):
            path = os.path.join(directory, f)
            if os.path.isfile(path):
                yield path


def decode_level(ip1):
    """Return a readable level string for an ip1 value."""
    try:
        value, kind = rmn.convertIp(rmn.CONVIP_DECODE, ip1)
        try:
            unit = rmn.kindToString(kind).strip()
        except Exception:
            unit = "kind=%d" % kind
        return "%g %s" % (value, unit)
    except Exception:
        return "?"


def stamp_to_str(stamp):
    """Convert an RPN date stamp to 'YYYY-MM-DD HH:MM:SS'."""
    if stamp in (0, -1):
        return "n/a"
    try:
        yyyymmdd, hhmmss = rmn.newdate(rmn.NEWDATE_STAMP2PRINT, stamp)
        d = "%08d" % yyyymmdd
        t = "%08d" % hhmmss
        return "%s-%s-%s %s:%s:%s" % (d[0:4], d[4:6], d[6:8], t[0:2], t[2:4], t[4:6])
    except Exception:
        return str(stamp)


def latlon_at(path, meta, i, j):
    """Return (lat, lon) at 0-based (i, j) of the record's grid, or None."""
    funit = None
    try:
        funit = rmn.fstopenall(path, rmn.FST_RO)
        grid = rmn.readGrid(funit, meta)
        ll = rmn.gdll(grid["id"])
        return float(ll["lat"][i, j]), float(ll["lon"][i, j])
    except Exception:
        return None
    finally:
        if funit is not None:
            rmn.fstcloseall(funit)


def main():
    args = parse_args()
    if not os.path.isdir(args.directory):
        sys.exit("ERROR: %s is not a directory" % args.directory)

    # Quiet librmn output: only show catastrophic errors
    rmn.fstopt(rmn.FSTOP_MSGLVL, rmn.FSTOPI_MSG_CATAST)

    nomvar = args.nomvar.upper()
    gmin = None  # dict with value, path, meta, index
    gmax = None
    n_files = n_records = 0
    n_scanned = n_fst = 0

    def log(msg):
        if args.verbose:
            print("  [file] " + msg, file=sys.stderr)

    seen = set()
    for linkpath in list_files(args.directory, args.recursive):
        n_scanned += 1
        # librmn may not recognize a symlink as FST, so always work on the
        # real file. Also read each real file only once.
        path = os.path.realpath(linkpath)
        if not os.path.isfile(path):
            log("%s: broken link, skipped" % linkpath)
            continue
        if path in seen:
            log("%s: same file as %s, already read" % (linkpath, path))
            continue
        seen.add(path)
        if linkpath != path and os.path.islink(linkpath):
            log("%s: symlink, reading real file %s" % (linkpath, path))
        # Detect FST files. If isFST is missing or fails, try opening anyway
        # instead of silently skipping the file.
        try:
            if not rmn.isFST(path):
                log("%s: not recognized as FST, skipped" % path)
                continue
        except Exception as e:
            log("%s: isFST check failed (%s: %s), trying to open anyway"
                % (path, type(e).__name__, e))

        try:
            funit = rmn.fstopenall(path, rmn.FST_RO)
        except Exception as e:
            print("WARNING: cannot open %s (%s: %s)" % (path, type(e).__name__, e),
                  file=sys.stderr)
            continue
        n_fst += 1

        try:
            keys = rmn.fstinl(funit, nomvar=nomvar, typvar=args.typvar,
                              etiket=args.etiket, ip1=args.ip1,
                              ip2=args.ip2, ip3=args.ip3)
            if keys:
                n_files += 1
                log("%s: %d record(s) of %s" % (path, len(keys), nomvar))
            elif args.verbose:
                # Show which nomvars the file does contain, to spot mismatches
                try:
                    allkeys = rmn.fstinl(funit)
                    names = sorted({rmn.fstprm(k)["nomvar"].strip() for k in allkeys})
                    log("%s: no %s matching the filters; %d record(s), nomvars: %s"
                        % (path, nomvar, len(allkeys), " ".join(names)))
                except Exception as e:
                    log("%s: no %s found (could not list contents: %s)" % (path, nomvar, e))
            for key in keys:
                rec = rmn.fstluk(key)
                data = np.asarray(rec["d"], dtype=np.float64)
                del rec["d"]
                if args.ignore is not None:
                    data = np.where(data == args.ignore, np.nan, data)
                if np.all(np.isnan(data)):
                    continue
                n_records += 1

                imin = np.nanargmin(data)
                imax = np.nanargmax(data)
                vmin = data.flat[imin]
                vmax = data.flat[imax]

                if gmin is None or vmin < gmin["value"]:
                    gmin = dict(value=vmin, path=path, meta=rec,
                                index=np.unravel_index(imin, data.shape))
                if gmax is None or vmax > gmax["value"]:
                    gmax = dict(value=vmax, path=path, meta=rec,
                                index=np.unravel_index(imax, data.shape))
        finally:
            rmn.fstcloseall(funit)

    if gmin is None:
        msg = ("No records with nomvar '%s' found in %s\n"
               "  files scanned: %d, opened as FST: %d%s"
               % (nomvar, args.directory, n_scanned, n_fst,
                  "" if args.recursive else " (subdirectories not searched; use -r)"))
        if not args.verbose:
            msg += "\n  Rerun with -v to see what happened to each file."
        sys.exit(msg)

    print("Searched %d record(s) of '%s' in %d file(s)\n" % (n_records, nomvar, n_files))
    for label, res in (("MINIMUM", gmin), ("MAXIMUM", gmax)):
        m = res["meta"]
        idx = tuple(int(x) for x in res["index"]) + (0, 0)
        i, j, k = idx[0], idx[1], idx[2]
        print("=" * 60)
        print("%s = %.6g" % (label, res["value"]))
        print("  File     : %s" % os.path.abspath(res["path"]))
        print("  Record   : nomvar=%-4s typvar=%-2s etiket=%s"
              % (m["nomvar"].strip(), m["typvar"].strip(), m["etiket"].strip()))
        print("  ip1/2/3  : %d / %d / %d   (level: %s)"
              % (m["ip1"], m["ip2"], m["ip3"], decode_level(m["ip1"])))
        print("  dateo    : %s   datev: %s   deet=%d npas=%d"
              % (stamp_to_str(m["dateo"]), stamp_to_str(m["datev"]),
                 m["deet"], m["npas"]))
        print("  grid     : grtyp=%s ni=%d nj=%d nk=%d"
              % (m["grtyp"], m["ni"], m["nj"], m["nk"]))
        print("  location : i=%d j=%d k=%d  (1-based, Fortran order)" % (i + 1, j + 1, k + 1))
        if args.latlon:
            ll = latlon_at(res["path"], m, i, j)
            if ll:
                print("  lat/lon  : %.4f, %.4f" % ll)
            else:
                print("  lat/lon  : unavailable (grid descriptors not found)")
    print("=" * 60)


if __name__ == "__main__":
    main()
