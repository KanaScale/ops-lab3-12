#!/usr/bin/env python3
"""Summarize O5 Nginx C1/C3 loadgen, health events and upstream access log."""
import collections
import csv
import math
import sys
from pathlib import Path


def read_csv(path):
    with path.open(newline="") as file:
        return list(csv.DictReader(file))


def main(path):
    run = Path(path)
    start = float((run / "start-epoch.txt").read_text())
    end = float((run / "end-epoch.txt").read_text())
    timeline = read_csv(run / "timeline.csv")
    steps = read_csv(run / "steps.csv")
    marks = read_csv(run / "marks.csv")
    events = read_csv(run / "health-events.csv")
    all_step = next(row for row in steps if row["step"] == "all")
    bad = []
    spans = []
    for row in timeline:
        sec = int(row["sec"])
        if int(row["errors"]) or float(row["p99_ms"] or 0) > 200:
            bad.append(row)
            if not spans or sec != spans[-1][-1] + 1:
                spans.append([sec])
            else:
                spans[-1].append(sec)

    status_counts = collections.Counter()
    backend_attempts = collections.Counter()
    backend_ms = collections.defaultdict(list)
    slow_window_ms = collections.defaultdict(list)
    retried = 0
    with (run / "o5-nginx-access.log").open(newline="") as file:
        for epoch, status, duration, upstreams, upstream_statuses, upstream_durations in csv.reader(file):
            if not start <= float(epoch) <= end + 2:
                continue
            status_counts[status] += 1
            addresses = [x.strip() for x in upstreams.split(",") if x.strip() and x.strip() != "-"]
            durations = [x.strip() for x in upstream_durations.split(",")]
            for address, upstream_duration in zip(addresses, durations):
                backend_attempts[address] += 1
                if upstream_duration != "-":
                    milliseconds = float(upstream_duration) * 1000
                    backend_ms[address].append(milliseconds)
                    if 60 <= float(epoch) - start < 180:
                        slow_window_ms[address].append(milliseconds)
            retried += len(addresses) > 1

    def p99(values):
        return f"{sorted(values)[math.ceil(0.99 * len(values)) - 1]:.1f}" if values else "-"

    lines = [
        f"# {run.name}", "",
        f"负载 {len(timeline)} 秒；发送 {all_step['sent']}、成功 {all_step['ok']}、错误率 {all_step['error_rate']}、全程成功请求 p99 {all_step['p99_ms']} ms、缺口 {len(bad)} 秒。",
        "", "## 缺口", "",
        "| 起 | 止 | 秒数 | 发出 | 错误 | 慢成功 |", "|---:|---:|---:|---:|---:|---:|",
    ]
    for span in spans:
        rows = [row for row in bad if int(row["sec"]) in span]
        lines.append(f"| {span[0]} | {span[-1] + 1} | {len(span)} | {sum(int(r['sent']) for r in rows)} | {sum(int(r['errors']) for r in rows)} | {sum(int(r['slow']) for r in rows)} |")
    lines.extend(["", "## 注入与主动探测状态", "", "| 负载秒 | 端口 | 动作 | 来源/原因 |", "|---:|---:|---|---|"])
    changes = []
    for row in marks:
        changes.append((int(row["unix_ms"]) / 1000, row["target"], row["action"], "注入"))
    for row in events:
        changes.append((int(row["unix_ms"]) / 1000, row["port"], row["action"], row["reason"]))
    for epoch, target, action, reason in sorted(changes):
        if epoch >= start - 3:
            lines.append(f"| {epoch - start:.2f} | {target} | {action} | {reason} |")

    lines.extend(["", "## Nginx 请求记录（仅负载窗口）", "", f"最终响应码：{dict(sorted(status_counts.items()))}；有多次上游尝试的请求 {retried} 个。", "", "| 上游地址 | 尝试次数 | 全程上游 p99 / ms | 第 60～180 秒上游 p99 / ms |", "|---|---:|---:|---:|"])
    for address, count in sorted(backend_attempts.items()):
        lines.append(f"| {address} | {count} | {p99(backend_ms[address])} | {p99(slow_window_ms[address])} |")
    lines.extend(["", "## loadgen 阶段", "", "| 阶段 | 目标 RPS | 成功 RPS | 错误 | p99 ms |", "|---:|---:|---:|---:|---:|"])
    for row in steps:
        errors = sum(int(row[key]) for key in ("http_err", "timeout", "net_err"))
        lines.append(f"| {row['step']} | {row['target_rps']} | {row['ok_rps']} | {errors} | {row['p99_ms']} |")
    output = "\n".join(lines) + "\n"
    (run / "summary.md").write_text(output)
    print(output)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: o5-summarize.py runs/o5-nginx-c1")
    main(sys.argv[1])
