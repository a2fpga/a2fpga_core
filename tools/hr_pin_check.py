#!/usr/bin/env python3
"""
hr_pin_check.py - PSRAM / HyperRAM write-pin check (CK against DQ and RWDS)
from a Gowin *_tr_content.html report.

The HyperBus/Xccela PHY in CK_MODE 1 (hdl/hyperram/hyperram_phy_gw5a.sv)
clocks CK, DQ, RWDS and CS# from the same clk_mem net and centres CK on
each byte with a static output IODELAY. Gowin's analyzer cannot relate one
output pin to another (no propagation of a generated clock through an ODDR
and output buffer, no virtual clocks), so the SDC gives every PSRAM output
a probe output delay that never fails and asks for two reports:

  report_timing -setup -to [get_ports {hr_ck hr_cs_n hr_dq[*] hr_rwds}] ...
  report_timing -hold  -to [get_ports {hr_ck hr_cs_n hr_dq[*] hr_rwds}] ...

Each row gives, for one pin, the clock delay to its ODDR ("Clock Skew"
against the probe's ideal capture clock) and the ODDR-to-pad delay ("Data
Delay"); arrival = their sum. The setup report is the slow corner, the hold
report the fast one. For each corner this script requires

  tDS: CK - latest data pin            >= TDS
  tDH: earliest data pin + T/2 - CK    >= TDH

with data pins = hr_dq[*] and hr_rwds (RWDS is the write data mask). CK
rises T/4 after the first byte starts and falls T/4 after the second, so
both CK edges see the same two margins; ideal centring gives T/4 each.

Exit status: 0 pass, 1 a margin below its limit, 2 the reports are missing
or incomplete (the build gate treats both as a failure).

Usage: tools/hr_pin_check.py <tr_content.html> [--period 9.259]
       [--tds 1.1] [--tdh 1.1] [--dq-width 8]
Defaults are the a2mega 1.0a5 APS6408L at CK 108 MHz (datasheet Table 29).
"""
import argparse, html, re, sys

PIN_RE = re.compile(r'^(hr_(?:dq_\d+|rwds|ck|cs_n))(?:_[io]*buf|_iobuf|_obuf)?(?:/\w+)?$')


def lines(path):
    s = open(path, encoding='utf-8', errors='replace').read()
    t = re.sub(r'<(br|tr|/tr|p|/p|h\d|/h\d|div|/div|td|/td|th|/th)[^>]*>', '\n', s, flags=re.I)
    t = re.sub(r'<[^>]+>', ' ', t)
    t = html.unescape(t)
    return [l.strip() for l in t.split('\n') if l.strip()]


def table(L, kind):
    """Rows of the 'report_timing -<kind> -to [get_ports {hr_ck ...' table."""
    hdr = [i for i, l in enumerate(L)
           if l.startswith('Report Command:report_timing -%s -to [get_ports {hr_ck' % kind)]
    if not hdr:
        return None
    j = hdr[0]
    while j < len(L) and L[j] != 'Data Delay':
        j += 1
    j += 1
    rows = []
    num = re.compile(r'^-?\d+(\.\d+)?$')
    while j + 8 < len(L) and re.fullmatch(r'\d+', L[j]) and num.match(L[j + 1]):
        rows.append(L[j:j + 9])
        j += 9
    return rows


def arrivals(rows, pick):
    """{launch_edge: {pin: arrival}} from rows
    [n, slack, from, to, from_clk, to_clk, relation, skew, data].
    Only ODDR Q0 (data) paths count: a bidirectional pin's other path is
    its tristate enable (Q1 -> buffer OE), which is not a data transition.
    Arrivals are relative to the launching clock edge, so they are only
    compared within one launch edge ("clk_mem:[R]" / "clk_mem:[F]")."""
    by_edge = {}
    for r in rows:
        if not r[2].endswith('/Q0'):
            continue
        m = PIN_RE.match(r[3].split()[0])
        if not m:
            continue
        pin = m.group(1)
        a = float(r[7]) + float(r[8])
        arr = by_edge.setdefault(r[4], {})
        arr[pin] = pick(arr[pin], a) if pin in arr else a
    return by_edge


def main():
    ap = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    ap.add_argument('report')
    ap.add_argument('--period', type=float, default=9.259, help='CK period, ns')
    ap.add_argument('--tds', type=float, default=1.1, help='device DQ/DM setup, ns')
    ap.add_argument('--tdh', type=float, default=1.1, help='device DQ/DM hold, ns')
    ap.add_argument('--dq-width', type=int, default=8)
    a = ap.parse_args()

    L = lines(a.report)
    data_pins = ['hr_dq_%d' % i for i in range(a.dq_width)] + ['hr_rwds']
    half = a.period / 2
    ok = True
    print('PSRAM write pins vs CK (T = %.3f ns, tDS %.2f, tDH %.2f; ideal margin T/4 = %.3f each)'
          % (a.period, a.tds, a.tdh, a.period / 4))
    for kind, corner, pick in (('setup', 'slow', max), ('hold', 'fast', min)):
        rows = table(L, kind)
        if rows is None:
            print('  %s corner: no "report_timing -%s -to [get_ports {hr_ck ..." table in the report'
                  % (corner, kind))
            sys.exit(2)
        judged = 0
        for edge, arr in sorted(arrivals(rows, pick).items()):
            missing = [p for p in ['hr_ck'] + data_pins if p not in arr]
            if missing:
                print('  %s, launch %s: incomplete (no Q0 path for %s), not judged'
                      % (corner, edge, ' '.join(missing)))
                continue
            judged += 1
            ck = arr['hr_ck']
            late = max(data_pins, key=lambda p: arr[p])
            early = min(data_pins, key=lambda p: arr[p])
            tds = ck - arr[late]
            tdh = arr[early] + half - ck
            cs = ('  CS# %.3f' % arr['hr_cs_n']) if 'hr_cs_n' in arr else ''
            print('  %s, launch %s: CK %.3f  data %.3f (%s) .. %.3f (%s)%s' %
                  (corner, edge, ck, arr[early], early, arr[late], late, cs))
            for name, val, lim in (('tDS', tds, a.tds), ('tDH', tdh, a.tdh)):
                good = val >= lim
                ok &= good
                print('    %s %.3f ns (need %.2f, margin %+.3f)%s'
                      % (name, val, lim, val - lim, '' if good else '  <-- FAIL'))
        if not judged:
            print('  %s corner: no launch edge with a Q0 data path for every pin'
                  ' (raise -max_common_paths / -max_paths in the SDC)' % corner)
            sys.exit(2)
    print('  PASS' if ok else '  FAIL: CK is not centred on the data within tDS/tDH')
    sys.exit(0 if ok else 1)


if __name__ == '__main__':
    main()
