#!/usr/bin/env python3
"""plot_latency_cdf.py -- anonymous page-fault latency CDFs.

Usage: plot_latency_cdf.py [RESULTS_DIR]      (default: <repo>/results)

  - Loads the per-variant CSVs written by run_qemu.sh
    (buddy_4k, buddy_thp, revelator_4k, revelator_thp, spot_4k, spot_thp)
  - Applies threshold / percentile filtering
  - Writes a two-panel CDF comparison (PNG + PDF) into RESULTS_DIR

Requires numpy, pandas and matplotlib.
"""

from __future__ import annotations

import os, sys
from pathlib import Path

import numpy as np
import pandas as pd
import matplotlib as mpl
mpl.use("Agg")  # headless backend
import matplotlib.font_manager as fm
import matplotlib.pyplot as plt
from matplotlib.ticker import FuncFormatter

# ----------- paths -------------------------------------------------------
REPO_ROOT = Path(__file__).resolve().parent.parent
RESULTS_DIR = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else REPO_ROOT / "results"

VARIANTS = ["buddy_4k", "buddy_thp", "revelator_4k", "revelator_thp", "spot_4k", "spot_thp"]


def _csv_path(variant):
    """Accept both plain and gzip-compressed CSVs."""
    for name in (f"{variant}.csv", f"{variant}.csv.gz"):
        if (RESULTS_DIR / name).exists():
            return RESULTS_DIR / name
    return RESULTS_DIR / f"{variant}.csv"


CSV_PATHS = {v: _csv_path(v) for v in VARIANTS}
OUTDIR   = RESULTS_DIR
BASENAME = "anon_fault_latency_cdf"

# ----------- font --------------------------------------------------------
def _ensure_roboto():
    if any("Roboto" in f.name for f in fm.fontManager.ttflist):
        return
    # Optional: drop Roboto .ttf files into <repo>/fonts/ to match the paper style.
    candidates = sorted(str(p) for p in (REPO_ROOT / "fonts").glob("Roboto*.ttf"))
    for pth in candidates:
        if os.path.exists(pth):
            try:
                fm.fontManager.addfont(pth)
            except Exception:
                pass

def set_paper_style():
    try:
        _ensure_roboto()
    except Exception:
        pass  # fallback to default font
    # Prefer Roboto; fall back gracefully
    _roboto_available = any("Roboto" in f.name for f in fm.fontManager.ttflist)
    _font_family = "Roboto" if _roboto_available else "sans-serif"
    mpl.rcParams.update({
        "font.family": _font_family,
        "figure.figsize": (4.9, 0.8),
        "figure.dpi": 400,
        "savefig.dpi": 400,
        "savefig.bbox": "tight",
        "savefig.pad_inches": 0.03,
        "font.size": 7.0,
        "font.weight": "medium",
        "axes.labelsize": 7.0,
        "axes.labelweight": "medium",
        "axes.titleweight": "semibold",
        "legend.fontsize": 6,
        "axes.linewidth": 0.9,
        "xtick.direction": "out",
        "ytick.direction": "out",
        "xtick.major.size": 3,
        "ytick.major.size": 3,
        "axes.grid": True,
        "grid.color": "#cccccc",
        "grid.alpha": 0.4,
        "grid.linewidth": 0.3,
        "axes.edgecolor": "black",
        "xtick.color": "black",
        "ytick.color": "black",
        "xtick.major.width": 1.0,
        "ytick.major.width": 1.0,
        "legend.frameon": False,
        "legend.handlelength": 1.0,
        "legend.handleheight": 1.0,
        "legend.borderaxespad": 0.6,
        "legend.handletextpad": 0.6,
        "axes.spines.top": False,
        "axes.spines.right": False,
        "axes.spines.left": True,
        "axes.spines.bottom": True,
        "hatch.linewidth": 0.6,
    })

# ----------- helpers -----------------------------------------------------
def ecdf(data):
    x = np.sort(data)
    y = np.arange(1, x.size + 1) / x.size
    return x, y

PALETTE = ["#e15759", "#d39c59", "#9ecae1", "#2f4b7c", "#59a14f", "#b07aa1"]
CURVE_STYLE = {
    "buddy_4k":      dict(color=PALETTE[0], linewidth=1.5, linestyle="-",  label="Default 4KB"),
    "buddy_thp":     dict(color=PALETTE[1], linewidth=1.5, linestyle="--", label="Default THP"),
    "revelator_4k":  dict(color=PALETTE[2], linewidth=1.5, linestyle=":",  label="Revelator"),
    "revelator_thp": dict(color=PALETTE[3], linewidth=1.5, linestyle="--", label="Revelator+THP"),
    "spot_4k":       dict(color=PALETTE[4], linewidth=1.5, linestyle="-.", label="SpOT"),
    "spot_thp":      dict(color=PALETTE[5], linewidth=1.5, linestyle="-.", label="SpOT+THP"),
}

# Threshold switches per label
THRESHOLDS = {
    "buddy_4k":      (True,  True),
    "buddy_thp":     (True,  False),
    "revelator_4k":  (True,  True),
    "revelator_thp": (True,  False),
    "spot_4k":       (True,  True),
    "spot_thp":      (True,  False),
}
min_threshold_ns = 10.0
max_threshold_ns = 15_000.0
pmin, pmax = 0.0, 99.9

def save_figure(fig, outdir, base):
    outdir.mkdir(parents=True, exist_ok=True)
    for ext in ("png", "pdf"):
        fig.savefig(outdir / f"{base}.{ext}")

def _plot_two_panel(no_thp_labels, thp_labels, out_base):
    left_labels = [l for l in no_thp_labels if l in datasets]
    right_labels = [l for l in thp_labels if l in datasets]
    if not left_labels and not right_labels:
        print(f"SKIP plot {out_base}: no data")
        return

    fig, (ax_left, ax_right) = plt.subplots(1, 2, sharey=True)
    panel_info = [
        (ax_left, left_labels, "Minor fault latency (without THP)", "ns", 1.0, 15000.0),
        (ax_right, right_labels, "Minor fault latency (with THP)", "ms", 1_000_000.0, 3.0),
    ]

    for ax, labels, title, unit, scale, x_cutoff in panel_info:
        if not labels:
            ax.set_visible(False)
            continue

        # Baseline is the first label in each panel (Default 4KB / Default THP)
        baseline_key = labels[0]
        baseline_med = datasets[baseline_key]["median"] / scale

        # Pre-compute interpolated baseline CDF for shading
        bx, by = ecdf(datasets[baseline_key]["lat_window"])
        bx = bx / scale

        for label in labels:
            style = CURVE_STYLE.get(label, dict(linewidth=1.5, label=label))
            x, y = ecdf(datasets[label]["lat_window"])
            x = x / scale
            curve_style = dict(style)
            curve_name = curve_style.pop("label", label)
            med = datasets[label]["median"] / scale

            # Build legend: median (shown as μ) 
            if unit == "ns":
                legend_label = f"{curve_name} (\u03bc={med:.0f} {unit})"
            else:
                legend_label = f"{curve_name} (\u03bc={med:.2f} {unit})"

            ax.plot(x, y, label=legend_label, **curve_style)
            # Median vertical marker – same colour, thin dotted
            ax.axvline(med, color=curve_style.get("color", "black"), linestyle=":",
                       linewidth=0.8, alpha=0.75)

            # Shade area between this curve and baseline to show accumulated gap
            if label != baseline_key:
                common_x = np.sort(np.unique(np.concatenate([bx, x])))
                common_x = common_x[common_x <= x_cutoff]
                base_interp = np.interp(common_x, bx, by, left=0, right=1)
                cur_interp = np.interp(common_x, x, y, left=0, right=1)
                # Shade gap between this CDF and the baseline
                ax.fill_between(
                    common_x, base_interp, cur_interp,
                    alpha=0.10, color=curve_style.get("color", "grey"),
                    linewidth=0,
                )

        for side in ("top", "right", "bottom", "left"):
            ax.spines[side].set_visible(True)
            ax.spines[side].set_linewidth(0.9)

        ax.set_title(title, fontsize=7.0, fontweight="semibold", pad=3)  # titles stay semibold
        ax.set_xlim(0.0, x_cutoff)
        ax.set_ylim(0.0, 1.0)
        ax.set_xlabel(f"Page fault latency ({unit})", fontweight="medium")
        if unit == "ns":
            ax.xaxis.set_major_formatter(
                FuncFormatter(lambda v, _: "0" if v == 0 else f"{v/1000:g}K")
            )
        ax.grid(True, which="major", axis="both")
        ax.legend(ncol=1, loc="lower right", frameon=False, fontsize=15,
                  prop={"weight": "medium"})

    yticks = np.linspace(0, 1, 6)
    ax_left.set_ylabel("CDF (%)", fontweight="medium")
    ax_left.set_yticks(yticks)
    ax_left.set_yticklabels([f"{int(t * 100)}" for t in yticks])

    fig.subplots_adjust(wspace=0.15)
    save_figure(fig, OUTDIR, out_base)
    plt.close(fig)
    print(f"Saved: {OUTDIR / out_base}.png  +  .pdf")

# ----------- main --------------------------------------------------------
set_paper_style()

datasets = {}
for label, csv_path in CSV_PATHS.items():
    if not csv_path.exists():
        print(f"SKIP {label}: {csv_path} not found")
        continue
    df = pd.read_csv(csv_path)
    lat = df["latency_ns"].astype(float).to_numpy()
    lat = lat[np.isfinite(lat)]
    enable_min, enable_max = THRESHOLDS.get(label, (True, True))
    mask = np.ones(lat.shape, dtype=bool)
    if enable_min:
        mask &= lat >= min_threshold_ns
    if enable_max:
        mask &= lat <= max_threshold_ns
    lat = lat[mask]
    if lat.size == 0:
        print(f"SKIP {label}: no samples after threshold")
        continue
    xlo = float(np.percentile(lat, pmin, method="linear"))
    xhi = float(np.percentile(lat, pmax, method="linear"))
    lat_w = lat[(lat >= xlo) & (lat <= xhi)]
    median_lat = float(np.median(lat_w))
    mean_lat = float(np.mean(lat_w))
    datasets[label] = dict(lat_window=lat_w, xlo=xlo, xhi=xhi, median=median_lat, mean=mean_lat)
    print(f"[{label}]  samples={lat_w.size}  range={xlo:.1f}..{xhi:.1f}  median={median_lat:.1f}  mean={mean_lat:.1f}")

if datasets:
    _plot_two_panel(
        ["buddy_4k", "revelator_4k", "spot_4k"],
        ["buddy_thp", "revelator_thp", "spot_thp"],
        f"{BASENAME}_two_panel",
    )
    print(f"\nDone. Plots saved under {OUTDIR}/.")
else:
    print("No datasets – nothing to plot.", file=sys.stderr)
    sys.exit(1)
