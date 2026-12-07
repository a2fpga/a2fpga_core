#!/usr/bin/env python3
"""
roll_timing.py — one-line (or JSON) timing digest of Gowin *_tr_content.html reports.

Pulls the numbers a timing-closure campaign compares across rolls:
  - setup / hold violated endpoint counts (the build.sh verdict),
  - per-clock worst SETUP slack. Two sources: Gowin's "Max Frequency Summary"
    gives, for every clock, actual Fmax = 1 / (period - worst same-clock setup
    slack), so period - 1/Fmax_actual is the exact worst over the paths that
    start and end in that clock (checked on every committed report: equal to
    the table to 0.001 ns). Paths from ANOTHER clock into it appear only in the
    Setup Paths Table (the 25 worst paths by default; more with report_timing
    -max_paths N). The reported worst is the minimum of the two, exact when
    the clock is in the table or the Fmax value is below the table's last row;
    otherwise the table's last row is a guaranteed lower bound, shown ">=".
    Multicycle caveat (found on the 138B accelerator core, 2026-11-28): for a
    path under set_multicycle_path N, Gowin's Fmax uses that path's slack / N
    (a per-period frequency margin), so the Fmax-derived figure can sit below
    every listed row. When a listed same-clock row's slack / N (N = relation /
    period) reproduces the Fmax figure, the table's worst row is the absolute
    margin and the cell is marked "m"; an Fmax figure below the table's reach
    that no listed row explains is marked "?" (table reading kept).
  - per-clock worst HOLD slack from the Hold Paths Table only (there is no
    hold Fmax): exact when the clock is in the table, else ">=" its last row,
  - per-clock setup / hold TNS (Total Negative Slack) and endpoint counts,
  - per-clock constraint vs. actual Fmax.

Usage:
  tools/roll_timing.py <tr_content.html> [...]        # text table, one block per report
  tools/roll_timing.py --json <tr_content.html> [...] # JSON list
  tools/roll_timing.py --summary <tr_content.html> ... # one compact row per report
                                                       # + a MIN row (worst slack per clock)
The MIN row is the number the no-skating rule asks for: the minimum margin per
clock across every roll of the same source (docs/gotchas.md, Timing closure).
It is always filled: a ">=" there means a lower bound from a roll whose table
did not reach that clock (raise -max_paths in the SDC to make it exact).
"""
import argparse, html, json, os, re, sys


def tokens(path):
    raw = open(path, encoding="utf-8", errors="replace").read()
    txt = re.sub(r"<[^>]+>", "|", raw)
    txt = html.unescape(txt)
    toks = [t.strip() for t in txt.split("|")]
    return [t for t in toks if t]


def find(toks, label):
    for i, t in enumerate(toks):
        if t == label:
            return i
    return -1


_num = re.compile(r"^-?\d+(\.\d+)?$")


def parse_paths_table(toks, title):
    """Return {clock: worst_slack} from a 'Setup Paths Table' / 'Hold Paths Table'.
    Row layout: N slack from to from_clk to_clk relation skew data."""
    i = find(toks, title)
    out, rows = {}, []
    if i < 0:
        return out, None, rows
    # skip to the header's last column then walk rows
    j = find(toks[i:], "Data Delay")
    if j < 0:
        return out, None, rows
    j += i + 1
    nth = None
    while j + 8 < len(toks) and _num.match(toks[j]) and _num.match(toks[j + 1]):
        slack = float(toks[j + 1])
        from_clk = toks[j + 4].split(":")[0]
        to_clk = toks[j + 5].split(":")[0]
        relation = float(toks[j + 6]) if _num.match(toks[j + 6]) else None
        out[to_clk] = min(out.get(to_clk, slack), slack)
        rows.append((slack, from_clk, to_clk, relation))
        nth = slack
        j += 9
    return out, nth, rows  # nth = slack of the last (worst-listed) row


def parse_tns(toks):
    i = find(toks, "Total Negative Slack Summary:")
    out = {}
    if i < 0:
        return out
    j = find(toks[i:], "Number of Endpoints")
    if j < 0:
        return out
    j += i + 1
    while j + 3 < len(toks) and toks[j + 1] in ("Setup", "Hold") and _num.match(toks[j + 2]):
        out.setdefault(toks[j], {})[toks[j + 1].lower()] = (float(toks[j + 2]), int(toks[j + 3]))
        j += 4
    return out


def parse_fmax(toks):
    i = find(toks, "Max Frequency Summary:")
    out = {}
    if i < 0:
        return out
    j = find(toks[i:], "Entity")
    if j < 0:
        return out
    j += i + 1
    mhz = re.compile(r"^(-?\d+(\.\d+)?)\(MHz\)$")
    while j + 5 < len(toks) and toks[j].isdigit() and mhz.match(toks[j + 2]):
        out[toks[j + 1]] = (float(mhz.match(toks[j + 2]).group(1)),
                            float(mhz.match(toks[j + 3]).group(1)) if mhz.match(toks[j + 3]) else None)
        j += 6
    return out


def count_after(toks, label):
    i = find(toks, label)
    if i >= 0 and i + 1 < len(toks) and toks[i + 1].isdigit():
        return int(toks[i + 1])
    return None


def setup_slack_from_fmax(fmax):
    """clock -> worst setup slack (ns) from constraint vs actual Fmax (MHz)."""
    out = {}
    for clk, (constr, actual) in fmax.items():
        if constr and actual:
            out[clk] = round(1000.0 / constr - 1000.0 / actual, 3)
    return out


def per_period_min(rows, clk, period):
    """min over listed same-clock rows of slack / N, N = relation / period:
    what Gowin's Fmax reports for a clock whose paths carry multicycle
    exceptions. None when no row or no period."""
    if not period:
        return None
    best = None
    for slack, fclk, tclk, rel in rows:
        if fclk != clk or tclk != clk or not rel or rel <= 0:
            continue
        n = max(1, int(round(rel / period)))
        v = slack / n
        best = v if best is None else min(best, v)
    return best


def resolve_worst(clocks, table, floor, intra=None, rows=None, periods=None):
    """Split clocks into exact worst slacks and guaranteed lower bounds.
    table: clock -> worst listed path into it (may be a cross-clock path);
    floor: slack of the table's last row (every unlisted path is >= it);
    intra: clock -> worst same-clock slack from Fmax (setup only; for a clock
           with multicycle paths this is slack / N, a per-period figure).
    Returns exact, bound, multicycle {clk: (fmax_figure, N)}, suspect {clk: fmax_figure}."""
    intra = intra or {}; rows = rows or []; periods = periods or {}
    exact, bound, multi, suspect = {}, {}, {}, {}
    for clk in clocks:
        t, i = table.get(clk), intra.get(clk)
        if t is not None:
            exact[clk] = min(t, i) if i is not None else t
            # A same-clock path worse than the listed worst would itself be
            # listed when it lies within the table's reach. An Fmax figure
            # below the table's last row with no such row is either a
            # multicycle path's slack / N (explained by a listed row) or a
            # contradiction; either way the table's reading is the margin.
            if i is not None and i < t - 0.002 and floor is not None and i < floor:
                exact[clk] = t
                pp = per_period_min(rows, clk, periods.get(clk))
                if pp is not None and abs(pp - i) <= 0.003:
                    multi[clk] = i
                else:
                    suspect[clk] = i
        elif i is not None and (floor is None or i <= floor):
            exact[clk] = i   # exact for single-cycle paths; conservative (slack/N) if multicycle
        elif floor is not None:
            bound[clk] = floor
    return exact, bound, multi, suspect


def digest(path):
    toks = tokens(path)
    setup_tbl, setup_nth, setup_rows = parse_paths_table(toks, "Setup Paths Table")
    hold_tbl, hold_nth, _ = parse_paths_table(toks, "Hold Paths Table")
    fmax = parse_fmax(toks)
    tns = parse_tns(toks)
    intra = setup_slack_from_fmax(fmax)
    periods = {clk: 1000.0 / c for clk, (c, a) in fmax.items() if c}
    clocks = []
    for k in list(fmax) + list(tns) + list(setup_tbl) + list(hold_tbl):
        if k not in clocks:
            clocks.append(k)
    setup, setup_lb, setup_m, setup_q = resolve_worst(clocks, setup_tbl, setup_nth, intra, setup_rows, periods)
    hold, hold_lb, _, _ = resolve_worst(clocks, hold_tbl, hold_nth)
    return {
        "report": path,
        "clocks": clocks,
        "setup_violations": count_after(toks, "Numbers of Setup Violated Endpoints"),
        "hold_violations": count_after(toks, "Numbers of Hold Violated Endpoints"),
        "worst_setup": setup,            # clock -> ns, exact
        "setup_lower_bound": setup_lb,   # clock -> ns, worst is >= this (not exact)
        "setup_fmax_multicycle": setup_m,     # clock -> Fmax-derived ns = a listed multicycle
                                         # row's slack / N; table reading kept, cell marked "m"
        "setup_fmax_contradiction": setup_q,  # clock -> Fmax-derived ns below the table's
                                         # reach that no listed row explains; table kept, cell "?"
        "worst_setup_intra": intra,      # clock -> ns, same-clock paths only (Fmax-derived)
        "worst_setup_table": setup_tbl,  # clock -> ns, worst listed path into the clock
        "worst_hold": hold,              # clock -> ns, exact (from the table)
        "hold_lower_bound": hold_lb,
        "setup_table_floor": setup_nth,  # slack of the table's last listed row
        "hold_table_floor": hold_nth,
        "tns": tns,                      # clock -> {setup:(tns,n), hold:(tns,n)}
        "fmax": fmax,                    # clock -> (constraint, actual)
    }


def fmt_slack(exact, bound, clk, suspect=None, multi=None):
    if clk in exact:
        mark = "?" if suspect and clk in suspect else ("m" if multi and clk in multi else "")
        return f"{exact[clk]:+.3f}" + mark
    if clk in bound:
        return f">={bound[clk]:+.3f}"
    return "-"


def lower(exact, bound, clk):
    """(value, is_bound) usable as a guaranteed margin, or None."""
    if clk in exact:
        return (exact[clk], False)
    if clk in bound:
        return (bound[clk], True)
    return None


def clocks_of(d):
    return d["clocks"]


def print_block(d):
    print(f"{d['report']}")
    print(f"  setup violations: {d['setup_violations']}   hold violations: {d['hold_violations']}")
    print(f"  (w.setup/w.hold: worst over all paths into the clock, '>=' = lower bound from the"
          f" table's last row; same-clk: worst same-clock setup slack from the Fmax summary;"
          f" 'm' = that figure is a multicycle path's slack / N, the table row is the margin;"
          f" '?' = Fmax summary claims a worse path than the table lists within its reach)")
    for clk, v in d["setup_fmax_multicycle"].items():
        print(f"  -- {clk}: Fmax summary figure {v:+.3f} ns is a listed multicycle row's slack / N"
              f" (per-period); the absolute worst is the table's {d['worst_setup'][clk]:+.3f} ns.")
    for clk, v in d["setup_fmax_contradiction"].items():
        print(f"  !! {clk}: Fmax summary implies {v:+.3f} ns but no such path is listed (table reaches"
              f" {d['setup_table_floor']:+.3f}); table reading kept. Check SDC exceptions on this clock.")
    print(f"  {'clock':<12} {'w.setup':>9} {'same-clk':>9} {'w.hold':>9} {'TNS.s':>9} {'#':>4} {'constr':>9} {'Fmax':>9}")
    for clk in clocks_of(d):
        tns = d["tns"].get(clk, {}).get("setup", (0.0, 0))
        fm = d["fmax"].get(clk, (None, None))
        intra = d["worst_setup_intra"].get(clk)
        print(f"  {clk:<12} {fmt_slack(d['worst_setup'], d['setup_lower_bound'], clk, d['setup_fmax_contradiction'], d['setup_fmax_multicycle']):>9} "
              f"{(f'{intra:+.3f}' if intra is not None else '-'):>9} "
              f"{fmt_slack(d['worst_hold'], d['hold_lower_bound'], clk):>9} "
              f"{tns[0]:>9.3f} {tns[1]:>4} "
              f"{(fm[0] if fm[0] is not None else float('nan')):>9.3f} "
              f"{(fm[1] if fm[1] is not None else float('nan')):>9.3f}")


def print_summary(ds):
    clocks = []
    for d in ds:
        for c in clocks_of(d):
            if c not in clocks:
                clocks.append(c)
    name_w = max(8, max(len(os.path.basename(os.path.dirname(os.path.dirname(os.path.dirname(d["report"])))) or "roll")
                        for d in ds)) if ds else 8
    hdr = f"{'roll':<{name_w}} {'setup':>5} {'hold':>5}  " + " ".join(f"{c:>16}" for c in clocks)
    print(hdr)
    print("-" * len(hdr))
    mins = {}
    for d in ds:
        # roll name = directory three levels above impl/pnr/<file>, else the file
        parts = os.path.normpath(d["report"]).split(os.sep)
        name = parts[-4] if len(parts) >= 4 and parts[-3] == "impl" else os.path.basename(d["report"])
        cells = []
        for c in clocks:
            s = fmt_slack(d["worst_setup"], d["setup_lower_bound"], c, d["setup_fmax_contradiction"], d["setup_fmax_multicycle"])
            h = fmt_slack(d["worst_hold"], d["hold_lower_bound"], c)
            cells.append(f"{s + '/' + h:>16}")
            m = mins.setdefault(c, [None, None])
            for k, lo in enumerate((lower(d["worst_setup"], d["setup_lower_bound"], c),
                                    lower(d["worst_hold"], d["hold_lower_bound"], c))):
                if lo is not None and (m[k] is None or lo[0] < m[k][0]):
                    m[k] = lo
        sv = d["setup_violations"]; hv = d["hold_violations"]
        print(f"{name:<{name_w}} {str(sv):>5} {str(hv):>5}  " + " ".join(cells))
    if len(ds) > 1:
        cells = []
        for c in clocks:
            m = mins.get(c, [None, None])
            s = ("-" if m[0] is None else (">=" if m[0][1] else "") + f"{m[0][0]:+.3f}")
            h = ("-" if m[1] is None else (">=" if m[1][1] else "") + f"{m[1][0]:+.3f}")
            cells.append(f"{s + '/' + h:>16}")
        print(f"{'MIN':<{name_w}} {'':>5} {'':>5}  " + " ".join(cells))
    print("cells are worst setup/hold slack in ns: setup = min(Fmax-derived same-clock worst, "
          "listed cross-clock paths), hold from the listed paths; '>=' = guaranteed lower bound "
          "(clock below the table's reach; raise report_timing -max_paths for exact); "
          "'m' = Fmax figure is a multicycle path's slack/N, table row kept; "
          "'?' = Fmax summary contradicts the table (table kept; see the per-report block); MIN = across rolls")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("reports", nargs="+")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--summary", action="store_true")
    a = ap.parse_args()
    ds = []
    for p in a.reports:
        if not os.path.isfile(p):
            print(f"!! missing report: {p}", file=sys.stderr)
            continue
        ds.append(digest(p))
    if a.json:
        print(json.dumps(ds, indent=2))
    elif a.summary:
        print_summary(ds)
    else:
        for d in ds:
            print_block(d)
    return 0 if len(ds) == len(a.reports) else 1


if __name__ == "__main__":
    sys.exit(main())
