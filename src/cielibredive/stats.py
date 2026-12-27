"""Summary of the app's own timing records: python -m cielibredive.stats [file]. They hold no words, names or pictures."""
import json
import statistics
import sys
from collections import Counter
from pathlib import Path

FILE = Path.home() / "Library/Application Support/Cielibredive/metrics.jsonl"


def row(name: str, values: list) -> str:
    values = sorted(v for v in values if v is not None)
    if not values:
        return f"{name:<16} -"
    return f"{name:<16} n={len(values):<5} P50={statistics.median(values):<8g} P95={values[max(0, -(-len(values) * 95 // 100) - 1)]:g}"


def summary(lines: list[str]) -> str:
    records = [json.loads(line) for line in lines if line.strip()]
    requests, steps, tasks = ([r for r in records if r["kind"] == kind] for kind in ("request", "step", "task"))
    usage = [r["usage"] for r in requests if "usage" in r]
    sent, cached = sum(u["input_tokens"] for u in usage), sum(u["cached_tokens"] for u in usage)
    early, used = sum(r["early"] for r in requests), sum(r.get("early", False) for r in steps)
    count = lambda group, name: dict(Counter(r["result"] or name(r) for r in group))
    return "\n".join([
        "milliseconds",
        row("look at first", [r.get("look") for r in steps if "changed" not in r]),
        row("see a result", [r.get("look") for r in steps if "changed" in r]),
        row("first token", [u["first_ms"] for u in usage]), row("model", [u["model_ms"] for u in usage]),
        row("answer", [r["think"] for r in requests if "usage" in r]), row("act", [r.get("act") for r in steps]),
        row("first action", [r.get("first") for r in tasks]), row("whole task", [r.get("total") for r in tasks]),
        f"requests {count(requests, str)}, {early} of them before the end of a sentence, {used} of those used",
        f"input tokens {sent}, from cache {cached / sent if sent else 0:.0%}, output tokens {sum(u['output_tokens'] for u in usage)}, "
        f"unknown for {len(requests) - len(usage)} requests",
        f"steps {count(steps, lambda r: r.get('verb', 'cancelled'))}",
        f"tasks {count(tasks, str)}",
    ])


if __name__ == "__main__":
    file = Path(sys.argv[1]) if len(sys.argv) > 1 else FILE
    print(summary(file.read_text("utf-8").splitlines()) if file.exists() else "nothing recorded yet")
