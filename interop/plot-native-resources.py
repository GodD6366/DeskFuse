#!/usr/bin/env python3
"""Plot an existing resource report; never launch the application or mutate data.

Run with: uv run --with matplotlib interop/plot-native-resources.py REPORT_JSON OUTPUT_PNG
"""
import argparse
import json
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("report", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--baseline", type=Path, help="compare a previous in-process resource report")
    args = parser.parse_args()
    report = json.loads(args.report.read_text())
    samples = report["samples"]
    elapsed = [sample["elapsedMilliseconds"] / 1000 for sample in samples]
    figure, axis = plt.subplots(figsize=(11, 5.4), layout="constrained")
    for key, label, color in [("residentBytes", "RSS (resident_size)", "#2764c4"),
                              ("physicalFootprintBytes", "Physical footprint", "#b94c19")]:
        axis.plot(elapsed, [sample[key] / 1048576 for sample in samples], label=label, color=color, marker="o", markersize=4)
    if args.baseline:
        previous = json.loads(args.baseline.read_text())["samples"]
        for key, label, color in [("residentBytes", "Previous in-process RSS", "#2764c4"),
                                  ("physicalFootprintBytes", "Previous in-process footprint", "#b94c19")]:
            axis.plot([sample["elapsedMilliseconds"] / 1000 for sample in previous], [sample[key] / 1048576 for sample in previous],
                      label=label, color=color, alpha=0.35, linestyle="--", linewidth=1.5)
    axis.axhline(report["candidateIdleRSSBytes"] / 1048576, color="#666666", linestyle="--", linewidth=1, label="Candidate idle RSS budget (30 MiB)")
    for phase, label in [("after-first-ocr", "20 window cycles + first OCR"), ("after-batch-ocr", "5-image OCR batch")]:
        sample = next(item for item in samples if item["phase"] == phase)
        time = sample["elapsedMilliseconds"] / 1000
        axis.axvline(time, color="#999999", linestyle=":", linewidth=1)
        axis.annotate(label, (time, 0.98), xycoords=("data", "axes fraction"),
                      xytext=(5, -5), textcoords="offset points", rotation=90, va="top", fontsize=9)
    axis.set(xlabel="Seconds since resource-check start", ylabel="MiB", ylim=(0, None),
             title="DeskFuse Native Dev — own-process memory baseline")
    axis.grid(alpha=0.18)
    axis.legend(loc="upper right", frameon=False)
    note = "AppKit + SwiftUI + SQLite + two loopback TCP mTLS endpoints. System service memory excluded; sampled, not peak usage."
    if args.baseline: note += " Helper costs recorded separately."
    figure.text(0.01, -0.035, note, fontsize=9)
    figure.savefig(args.output, dpi=160, bbox_inches="tight")
    plt.close(figure)


if __name__ == "__main__":
    main()
