"""Write the release measurement and evaluate every budget for the scenarios run."""

import datetime
import json
import os
from pathlib import Path
import sys


def main():
    work = Path(sys.argv[1])
    scenarios = sys.argv[2:]
    budgets = json.loads(Path("Benchmarks/budgets.json").read_text())
    now = datetime.datetime.now().astimezone()
    context = {key: os.getenv(f"KINEMA_BENCH_{key.upper()}", "")
               for key in ("swift", "os", "load", "power", "other", "sha", "branch")}
    context["other_build_or_test_processes"] = context.pop("other")
    context["dirty"] = bool(os.getenv("KINEMA_BENCH_DIRTY"))
    context["notes"] = os.getenv("KINEMA_BENCH_NOTES", "")
    results = {name: json.loads((work / f"{name}.json").read_text())
               for name in scenarios if (work / f"{name}.json").exists()}
    test_status = {name: int((work / f"{name}.status").read_text()) for name in scenarios}
    machine = next((result["gpu"] for result in results.values()), "GPU unavailable")
    report = [f"# Kinema release benchmark · {now.isoformat(timespec='seconds')}", "",
              f"{context['swift']} · macOS {context['os']} · {machine}", "",
              f"Source `{context['sha']}` ({context['branch']}) · load {context['load']} · "
              f"{context['other_build_or_test_processes']} Swift build or test processes at start · {context['power']}", "",
              context["notes"], ""]
    failures = []
    for name in scenarios:
        report.extend([f"## {name}", ""])
        if test_status[name] != 0 or name not in results:
            failures.append(f"{name} benchmark test (exit {test_status[name]})")
            report.extend([f"Benchmark test exited with status {test_status[name]}.", ""])
        if name not in results:
            continue
        result = results[name]
        report.extend(["| Metric | Value | Goal | Result |", "|---|---:|---:|---|"])
        unseen = set(budgets[name])
        for group, metrics in result.items():
            if not isinstance(metrics, dict):
                continue
            if group == "sources":
                for source, metadata in metrics.items():
                    report.append(f"| Source {source} | {metadata['duration_s']:.2f} s · {metadata['file_Mbps']:.2f} Mb/s | | |")
                continue
            for metric, value in metrics.items():
                path = f"{group}.{metric}"
                limit = budgets[name].get(path, {})
                unseen.discard(path)
                mark = goal = ""
                if limit:
                    direction, threshold = next(iter(limit.items()))
                    passes = value <= threshold if direction == "max" else value >= threshold
                    mark = "PASS" if passes else "MISS"
                    goal = f"{'≤' if direction == 'max' else '≥'} {threshold:g}"
                    if not passes:
                        failures.append(f"{name} {path}")
                report.append(f"| {path} | {value:.4g} | {goal} | {mark} |")
        for metric in sorted(unseen):
            failures.append(f"{name} {metric} (missing)")
            report.append(f"| {metric} | | | MISSING |")
        report.append("")
    stamp = now.strftime("%Y-%m-%d-%H%M%S")
    stem = Path("Benchmarks/results") / f"{stamp}-{context['sha'][:10]}"
    stem.with_suffix(".json").write_text(json.dumps({
        "date": now.isoformat(), "conditions": context, "results": results,
        "test_status": test_status, "missed_budgets": failures,
    }, indent=2, sort_keys=True) + "\n")
    stem.with_suffix(".md").write_text("\n".join(report).rstrip() + "\n")
    print(f"Results: {stem}.json and {stem}.md")
    if failures:
        print("Missed budgets: " + ", ".join(failures), file=sys.stderr)
    return int(bool(failures))


if __name__ == "__main__":
    sys.exit(main())
