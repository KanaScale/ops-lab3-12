#!/usr/bin/env bash
# O3 补充：固定到达率，只增加同盘独立日志的写入实例数。
# 用法：sudo bash scripts/o3-ceiling.sh <rps> <实例数> [实例数 ...]
set -euo pipefail
cd "$(dirname "$0")/.."

[ "$#" -ge 2 ] || { echo '用法：sudo bash scripts/o3-ceiling.sh <rps> <实例数> [实例数 ...]' >&2; exit 1; }
rate=$1
shift
[[ $rate =~ ^[1-9][0-9]*$ ]] || { echo 'rps 必须为正整数' >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || { echo '需要 root 启动 systemd 实例' >&2; exit 1; }
for n in "$@"; do
  [[ $n =~ ^[1-9][0-9]*$ ]] || { echo "无效实例数：$n" >&2; exit 1; }
  [ ! -e "runs/o3-ceiling-${rate}-n${n}" ] || { echo "结果已存在：runs/o3-ceiling-${rate}-n${n}" >&2; exit 1; }
done
for c in curl taskset iostat findmnt lsblk; do command -v "$c" >/dev/null || { echo "缺少 $c" >&2; exit 1; }; done
for c in lbd scaler loadgen lab3sum promsteps; do [ -x "bin/$c" ] || { echo "缺少 bin/$c" >&2; exit 1; }; done
for url in http://127.0.0.1:8092/config http://127.0.0.1:8093/config http://127.0.0.1:9091/-/ready; do
  ! curl -fsS -m 2 "$url" >/dev/null 2>&1 || { echo "实验端口已被占用：$url" >&2; exit 1; }
done
! pgrep -x scaler >/dev/null || { echo '已有 scaler 运行' >&2; exit 1; }
! pgrep -x loadgen >/dev/null || { echo '已有 loadgen 运行' >&2; exit 1; }
source=$(findmnt -no SOURCE -T "$PWD/data")
fstype=$(findmnt -no FSTYPE -T "$PWD/data")
[ "$fstype" != tmpfs ] || { echo 'data 不能在 tmpfs 上' >&2; exit 1; }
disk=$(lsblk -no PKNAME "$source" | head -n 1)
[ -n "$disk" ] || disk=$(lsblk -no KNAME "$source" | head -n 1)

lb_pid= prom_pid= scaler_pid= io_pid=
cleanup() {
  if [ -n "$io_pid" ]; then kill "$io_pid" 2>/dev/null || true; wait "$io_pid" 2>/dev/null || true; fi
  if [ -n "$scaler_pid" ]; then kill -INT "$scaler_pid" 2>/dev/null || true; wait "$scaler_pid" 2>/dev/null || true; fi
  if [ -n "$prom_pid" ]; then kill "$prom_pid" 2>/dev/null || true; wait "$prom_pid" 2>/dev/null || true; fi
  if [ -n "$lb_pid" ]; then kill "$lb_pid" 2>/dev/null || true; wait "$lb_pid" 2>/dev/null || true; fi
}
trap cleanup EXIT

bin/lbd -addr 127.0.0.1:8082 -admin 127.0.0.1:8092 >data/o3-ceiling-lbd.log 2>&1 &
lb_pid=$!
tools/prometheus --config.file=deploy/prometheus-o3.yml --storage.tsdb.path=/dev/shm/o3-ceiling-prom --web.listen-address=127.0.0.1:9091 >data/o3-ceiling-prometheus.log 2>&1 &
prom_pid=$!
for _ in $(seq 1 30); do
  if curl -fsS -m 2 http://127.0.0.1:8092/config >/dev/null 2>&1 && curl -fsS -m 2 http://127.0.0.1:9091/-/ready >/dev/null 2>&1; then break; fi
  sleep 1
done
curl -fsS http://127.0.0.1:8092/config >/dev/null
curl -fsS http://127.0.0.1:9091/-/ready >/dev/null

for n in "$@"; do
  name="o3-ceiling-${rate}-n${n}"
  echo "== $name：启动 $n 个实例"
  taskset -c 0 bin/scaler -mode fixed -replicas "$n" -pull 0s -quota 25 -memory 512M -cpus 1 \
    -args '-warmup 0s -sync each -enroll-max 128' \
    -lb http://127.0.0.1:8092 -prom http://127.0.0.1:9091 -admin 127.0.0.1:8093 \
    >"data/$name-scaler.log" 2>&1 &
  scaler_pid=$!
  ready=0
  for _ in $(seq 1 90); do
    kill -0 "$scaler_pid" 2>/dev/null || { echo 'scaler 提前退出' >&2; exit 1; }
    ready=$(curl -fsS -m 2 http://127.0.0.1:8093/instances 2>/dev/null | grep -c '"state": "ready"' || true)
    [ "$ready" -ge "$n" ] && break
    sleep 2
  done
  [ "$ready" -ge "$n" ] || { echo "实例未全部就绪：$ready/$n" >&2; exit 1; }
  LC_ALL=C S_TIME_FORMAT=ISO iostat -d -x -t "$disk" 1 >"data/$name-iostat.log" 2>&1 &
  io_pid=$!
  LB=http://127.0.0.1:8092 SCALER=http://127.0.0.1:8093 scripts/run3.sh "$name" \
    -url http://127.0.0.1:8082/api/enroll -body '{"student":"s{{seq}}","course":"c1"}' \
    -plan "${rate}@100s"
  kill "$io_pid" 2>/dev/null || true
  wait "$io_pid" 2>/dev/null || true
  io_pid=
  cp "data/$name-iostat.log" "runs/$name/iostat.log"
  cp "data/$name-scaler.log" "runs/$name/scaler.log"
  {
    echo "数据盘：$source ($fstype)，整块设备 $disk"
    echo "固定负载：${rate} 请求/秒，100 秒；统计时去掉最初 10 秒"
    echo "实例数：$n；每实例 CPUQuota=25%，MemoryMax=512M，AllowedCPUs=1"
    echo '每实例独立 enroll.log；-warmup 0s -sync each -enroll-max 128；lbd 轮询'
  } >"runs/$name/o3-setup.txt"
  bin/promsteps -steps "runs/$name/steps.csv" -prom http://127.0.0.1:9091 \
    -var "disk=$disk" -queries scripts/o3-queries.txt >"runs/$name/o3-metrics.csv"
  kill -INT "$scaler_pid"
  wait "$scaler_pid"
  scaler_pid=
  for _ in $(seq 1 30); do
    [ "$(curl -fsS -m 2 http://127.0.0.1:8092/backends)" = '[]' ] && break
    sleep 1
  done
  [ "$(curl -fsS -m 2 http://127.0.0.1:8092/backends)" = '[]' ] || { echo 'lbd 仍有后端' >&2; exit 1; }
done
