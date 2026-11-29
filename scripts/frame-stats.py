#!/usr/bin/env python3
"""Frame-tail statistics from a `VICTORY_FRAME_LOG` CSV.

Usage: python frame-stats.py <frames.csv> [window_seconds]

Reads the last `window_seconds` (default 30) of a run, the same stretch the
benchmark measures, and prints p50/p90/p95/p99, the slowest 1% mean ("1% low"),
how many frames went past the 30 FPS budget (33.3 ms) and the p99 budget
(40 ms), the draws per frame and the ms per 1000 draws.
"""
import csv
import statistics as st
import sys


def main() -> None:
    path = sys.argv[1]
    window = float(sys.argv[2]) if len(sys.argv) > 2 else 30.0
    rows = []
    with open(path, newline="", encoding="utf-8", errors="replace") as f:
        for x in csv.DictReader(f):
            try:
                rows.append((float(x["TimeInMs"]), float(x["MsBetweenFrames"]), int(x["Draws"])))
            except (KeyError, ValueError):
                continue
    if not rows:
        sys.exit("no frames in the CSV")
    end = rows[-1][0]
    start = max(0.0, end - window * 1000.0)
    w = [(ms, d) for at, ms, d in rows if at >= start and ms > 0]
    if not w:
        sys.exit("no frames in that window")
    ms_sorted = sorted(ms for ms, _ in w)
    n = len(ms_sorted)

    def p(q: float) -> float:
        return ms_sorted[min(n - 1, int(n * q))]

    slow = max(1, int(n * 0.01))
    low1 = st.mean(ms_sorted[-slow:])
    over = lambda t: 100.0 * sum(1 for m in ms_sorted if m >= t) / n
    draws = [d for _, d in w]
    per1000 = [1000.0 * m / d for m, d in w if d > 0]
    print(f"frames={n}  window={window:.0f}s  (from {start:.0f}ms to {end:.0f}ms of the CSV)")
    print(
        "frame ms: p50=%.1f  p90=%.1f  p95=%.1f  p99=%.1f  max=%.1f  mean=%.1f  "
        "1%%low=%.1f  (fps from p50=%.2f)" %
        (st.median(ms_sorted), p(.90), p(.95), p(.99), ms_sorted[-1], st.mean(ms_sorted), low1,
         1000.0 / st.median(ms_sorted))
    )
    print(f"past 33.3 ms (30 fps): {over(33.3):.1f}%   past 40 ms (p99 budget): {over(40.0):.1f}%   past 100 ms: {over(100.0):.1f}%")
    print(f"draws/frame: p50={st.median(draws):.0f}  min={min(draws)}  max={max(draws)};  ms per 1000 draws: p50={st.median(per1000):.2f}")


if __name__ == "__main__":
    main()
