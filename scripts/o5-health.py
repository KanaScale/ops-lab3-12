#!/usr/bin/env python3
"""Active /readyz probes for open-source Nginx; reload upstream on transitions."""
import argparse
import csv
import json
import os
import subprocess
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

PORTS = (8201, 8202, 8203)


def probe(port):
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/readyz", timeout=0.5) as response:
            return response.status == 200
    except (urllib.error.URLError, TimeoutError, OSError):
        return False


def render(root, states):
    path = root / "data/o5-upstreams.conf"
    content = "".join(
        f"server 127.0.0.1:{port} max_fails=3 fail_timeout=5s{' down' if not states[port]['up'] else ''};\n"
        for port in PORTS
    )
    previous = path.read_text() if path.exists() else None
    tmp = path.with_suffix(".tmp")
    tmp.write_text(content)
    os.replace(tmp, path)
    command = ["nginx", "-p", f"{root}/", "-c", "deploy/o5-nginx.conf"]
    checked = subprocess.run(command + ["-t"], capture_output=True, text=True)
    if checked.returncode:
        if previous is not None:
            path.write_text(previous)
        raise RuntimeError(f"nginx -t failed: {checked.stderr}")
    reloaded = subprocess.run(command + ["-s", "reload"], capture_output=True, text=True)
    if reloaded.returncode:
        raise RuntimeError(f"nginx reload failed: {reloaded.stderr}")


def main(root, events, stop):
    root = Path(root).resolve()
    states = {port: {"up": False, "pass": 0, "fail": 0} for port in PORTS}
    state_path = root / "data/o5-health-state.json"
    with Path(events).open("w", newline="", buffering=1) as stream, ThreadPoolExecutor(max_workers=3) as pool:
        writer = csv.writer(stream)
        writer.writerow(("unix_ms", "local", "port", "action", "reason"))
        next_tick = time.monotonic()
        while not Path(stop).exists():
            results = dict(zip(PORTS, pool.map(probe, PORTS)))
            changed = []
            for port, ok in results.items():
                state = states[port]
                if ok:
                    state["pass"] += 1
                    state["fail"] = 0
                    if not state["up"] and state["pass"] >= 2:
                        state["up"] = True
                        changed.append((port, "up", "2 consecutive readyz 200"))
                else:
                    state["fail"] += 1
                    state["pass"] = 0
                    if state["up"] and state["fail"] >= 3:
                        state["up"] = False
                        changed.append((port, "down", "3 consecutive failed readyz"))
            if changed:
                render(root, states)
                now = time.time()
                for port, action, reason in changed:
                    writer.writerow((round(now * 1000), time.strftime("%Y-%m-%dT%H:%M:%S%z"), port, action, reason))
            state_path.write_text(json.dumps({str(p): s["up"] for p, s in states.items()}))
            next_tick += 1.0
            time.sleep(max(0, next_tick - time.monotonic()))


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", required=True)
    parser.add_argument("--events", required=True)
    parser.add_argument("--stop", required=True)
    args = parser.parse_args()
    main(args.root, args.events, args.stop)
