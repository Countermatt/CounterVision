#!/usr/bin/env python3
"""Kick-detector debug plot (prompt.md task, 2026-11-30).

Reads the per-hop trace written by the kick evaluation (KICK_TRACE_DIR=<dir>, see KICK_DETECTION.md) and draws, on one
time axis: the waveform, the kick-band energy (+ its peak-hold reference), the energy derivative, the low-frequency
flux (lower / upper filterbank half), the click rise, and the onset function against its adaptive threshold, with
detected kicks (red) and true kicks (green). Shows WHY each hop fired, e.g. a bass note passing the threshold.

Usage:  Scripts/kick-plot.py <trace dir> <case name> [start s] [end s] [out.png]
        (case name = a CSV in the dir without .csv, e.g. psy-rolling-pluck)
"""
import csv
import sys

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402


def load(path):
    with open(path) as f:
        rows = list(csv.DictReader(f))
    return {k: [float(r[k]) for r in rows] for k in rows[0]}


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        sys.exit(2)
    d, name = sys.argv[1], sys.argv[2]
    t0 = float(sys.argv[3]) if len(sys.argv) > 3 else 4.0
    t1 = float(sys.argv[4]) if len(sys.argv) > 4 else t0 + 3.0
    out = sys.argv[5] if len(sys.argv) > 5 else f"{d}/{name}.png"
    tr = load(f"{d}/{name}.csv")
    try:
        wv = load(f"{d}/{name}.wave.csv")
    except OSError:
        wv = None
    sel = [i for i, t in enumerate(tr["t"]) if t0 <= t <= t1]
    t = [tr["t"][i] for i in sel]
    col = lambda k: [tr[k][i] for i in sel]  # noqa: E731
    kicks = [tr["t"][i] for i in sel if tr["kick"][i] > 0]
    truth = [tr["t"][i] for i in sel if tr["truth"][i] > 0]

    fig, ax = plt.subplots(6, 1, figsize=(14, 12), sharex=True)
    if wv:
        ws = [i for i, x in enumerate(wv["t"]) if t0 <= x <= t1]
        ax[0].plot([wv["t"][i] for i in ws], [wv["x"][i] for i in ws], lw=0.4, color="0.3")
    ax[0].set_ylabel("waveform")
    ax[1].plot(t, col("energy"), label="kick-band energy (dB)")
    ax[1].plot(t, col("reference"), ls="--", label="peak-hold reference")
    ax[1].set_ylabel("dB")
    ax[2].plot(t, col("derivative"), label="energy derivative")
    ax[2].set_ylabel("dB rise")
    ax[3].plot(t, col("fluxlo"), label="LF flux, lower bands (< 95 Hz)")
    ax[3].plot(t, col("fluxhi"), label="LF flux, upper bands (≥ 95 Hz)")
    ax[3].set_ylabel("dB rise")
    ax[4].plot(t, col("click"), label="click rise (1.5–6 kHz)", color="tab:purple")
    ax[4].set_ylabel("dB rise")
    ax[5].plot(t, col("onset"), label="onset function", color="k")
    ax[5].plot(t, col("threshold"), label="adaptive threshold", color="tab:orange")
    ax[5].set_ylabel("onset")
    for a in ax:
        for x in truth:
            a.axvline(x, color="tab:green", alpha=0.35, lw=1.2)
        for x in kicks:
            a.axvline(x, color="tab:red", alpha=0.6, lw=0.8, ls=":")
        if a.get_legend_handles_labels()[0]:
            a.legend(loc="upper right", fontsize=8)
    ax[0].set_title(f"{name}: green = true kicks, red dotted = detected kicks ({t0:.1f}–{t1:.1f} s)")
    ax[-1].set_xlabel("time (s)")
    fig.tight_layout()
    fig.savefig(out, dpi=110)
    print(out)


if __name__ == "__main__":
    main()
