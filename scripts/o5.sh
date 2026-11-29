#!/usr/bin/env bash
# 在开源 Nginx 上重做 C1 或 C3；需 root、Ubuntu/systemd、已安装 nginx。
# 用法：bash scripts/o5.sh c1|c3
set -euo pipefail

case_name=${1:-}
[[ $case_name = c1 || $case_name = c3 ]] || { echo "用法：bash scripts/o5.sh c1|c3" >&2; exit 2; }
[ "$(id -u)" -eq 0 ] || { echo "需要 root" >&2; exit 2; }
root=$(pwd -P)
dir="runs/o5-nginx-$case_name"
[ ! -e "$dir" ] || { echo "$dir 已存在" >&2; exit 2; }
[ -x bin/enrolld ] && [ -x bin/loadgen ] || { echo "请先构建 bin/enrolld 和 bin/loadgen" >&2; exit 2; }
mkdir -p "$dir" data
nginx_args=(-p "$root/" -c deploy/o5-nginx.conf)
units=()
health_pid=
load_pid=
nginx_started=0

cleanup() {
  local status=$?
  trap - EXIT
  touch "$dir/health-stop"
  if [ -n "$health_pid" ]; then wait "$health_pid" || true; fi
  if [ "$nginx_started" -eq 1 ]; then
    nginx "${nginx_args[@]}" -s quit >/dev/null 2>&1 || true
    sleep 1
  fi
  for file in o5-nginx-access.log o5-nginx-error.log o5-upstreams.conf o5-health-state.json; do
    [ ! -e "data/$file" ] || cp "data/$file" "$dir/$file"
  done
  for unit in "${units[@]}"; do
    journalctl -u "$unit" --no-pager -n 80 >"$dir/$unit.journal.txt" 2>&1 || true
    systemctl stop "$unit" >/dev/null 2>&1 || true
  done
  exit "$status"
}
trap cleanup EXIT

mark() {
  echo "$(date +%s%3N),$(date -Iseconds),$1,$2" >>"$dir/marks.csv"
}

echo 'unix_ms,local,action,target' >"$dir/marks.csv"
for port in 8201 8202 8203; do
  unit="lab3-o5-$case_name-$port.service"
  units+=("$unit")
  systemd-run --unit="${unit%.service}" --collect \
    -p CPUQuota=25% -p AllowedCPUs=1 -p MemoryMax=128M \
    -p Restart=always -p RestartSec=20s -p Environment=GOMAXPROCS=1 \
    "$root/bin/enrolld" -addr "127.0.0.1:$port" \
    -data "$root/data/o5-$case_name-$port" -warmup 60s -work 1000000 \
    >>"$dir/setup.log" 2>&1
done

printf 'server 127.0.0.1:%s max_fails=3 fail_timeout=5s down;\n' 8201 8202 8203 >data/o5-upstreams.conf
rm -f data/o5-health-state.json
: >data/o5-nginx-access.log
: >data/o5-nginx-error.log
nginx "${nginx_args[@]}" -t >"$dir/nginx-test.txt" 2>&1
taskset -c 0 nginx "${nginx_args[@]}"
nginx_started=1
taskset -c 0 python3 scripts/o5-health.py \
  --root "$root" --events "$dir/health-events.csv" --stop "$dir/health-stop" \
  >"$dir/health.log" 2>&1 &
health_pid=$!

ready=0
for i in $(seq 1 180); do
  if python3 -c 'import json; s=json.load(open("data/o5-health-state.json")); assert len(s)==3 and all(s.values())' 2>/dev/null \
    && curl -fsS --max-time 2 http://127.0.0.1:8085/readyz >/dev/null 2>&1; then
    ready=1
    break
  fi
  kill -0 "$health_pid" 2>/dev/null || { echo "主动探测器退出，见 $dir/health.log" >&2; exit 1; }
  sleep 1
done
[ "$ready" -eq 1 ] || { echo "180 秒内未全部就绪" >&2; exit 1; }
curl -fsS --max-time 3 http://127.0.0.1:8085/readyz >"$dir/preflight-readyz.txt"
nginx "${nginx_args[@]}" -T >"$dir/nginx-expanded.conf" 2>"$dir/nginx-expanded-check.txt"

{
  echo "case: $case_name"
  echo "commit: $(git rev-parse HEAD)"
  echo "host: $(uname -srm)"
  echo "nginx: $(nginx -v 2>&1)"
  echo "CPU: $(nproc) logical; backend AllowedCPUs=1 CPUQuota=25%; loadgen and Nginx CPU0"
  echo "backend: 8201,8202,8203; -warmup 60s -work 1000000; MemoryMax=128M"
  echo "health: /readyz every 1s, timeout 500ms, fall 3, rise 2; external helper plus Nginx passive max_fails=3 fail_timeout=5s"
  echo "loadgen: 168@240s; poisson; seed 1; timeout 2s; slo 0.2s; stop-below 0"
  echo "start: $(date -Iseconds)"
} >"$dir/meta.txt"

date +%s.%N >"$dir/start-epoch.txt"
taskset -c 0 bin/loadgen -url http://127.0.0.1:8085/api/courses/1 \
  -plan 168@240s -seed 1 -slo 0.2s -stop-below 0 \
  -out "$dir/steps.csv" -timeline "$dir/timeline.csv" \
  >"$dir/loadgen.log" 2>&1 &
load_pid=$!
sleep 60

if [ "$case_name" = c1 ]; then
  mark kill 8202
  systemctl kill --kill-whom=main --signal=SIGKILL lab3-o5-c1-8202.service
  sleep 100
  mark pause 8203
  systemctl kill --kill-whom=main --signal=SIGSTOP lab3-o5-c1-8203.service
  sleep 20
  systemctl kill --kill-whom=main --signal=SIGCONT lab3-o5-c1-8203.service
  mark resume 8203
else
  mark slow 8202
  systemctl set-property --runtime lab3-o5-c3-8202.service CPUQuota=14% >"$dir/slow-set-property.txt" 2>&1
  sleep 120
  systemctl set-property --runtime lab3-o5-c3-8202.service CPUQuota=25% >"$dir/restore-set-property.txt" 2>&1
  mark restore 8202
fi

wait "$load_pid"
load_pid=
date +%s.%N >"$dir/end-epoch.txt"
sleep 2
echo "end: $(date -Iseconds)" >>"$dir/meta.txt"
echo "完成 $dir"
