#!/usr/bin/env bash
# O3 补充：并行运行 enrolld 的同盘持久化写入校准，测量写者数与总 TPS。
# 用法：bash scripts/o3-fsync-scale.sh [每写者写入次数] [写者数 ...]
set -euo pipefail
cd "$(dirname "$0")/.."

per_writer=${1:-20000}
shift || true
[[ $per_writer =~ ^[1-9][0-9]*$ ]] || { echo '写入次数必须为正整数' >&2; exit 1; }
writers=("${@:-4 8 16 32}")
if [ "$#" -eq 0 ]; then writers=(4 8 16 32); fi
for n in "${writers[@]}"; do
  [[ $n =~ ^[1-9][0-9]*$ ]] || { echo "无效写者数：$n" >&2; exit 1; }
done
[ -x bin/enrolld ] || { echo '缺少 bin/enrolld' >&2; exit 1; }
result_dir=${O3_FSYNC_RESULT_DIR:-runs/o3-fsync-scale}
[ ! -e "$result_dir" ] || { echo "$result_dir 已存在" >&2; exit 1; }
fstype=$(findmnt -no FSTYPE -T "$PWD/data")
source=$(findmnt -no SOURCE -T "$PWD/data")
[ "$fstype" != tmpfs ] || { echo 'data 不能在 tmpfs 上' >&2; exit 1; }
disk=$(lsblk -no PKNAME "$source" | head -n 1)
[ -n "$disk" ] || disk=$(lsblk -no KNAME "$source" | head -n 1)

mkdir -p "$result_dir"
printf 'writers,per_writer,total_writes,wall_s,tps\n' >"$result_dir/summary.csv"
{
  echo "仓库提交：$(git rev-parse --short HEAD)"
  echo "数据盘：$source ($fstype)，整块设备 $disk"
  echo "每个写者在独立目录运行 bin/enrolld -bench-fsync $per_writer；记录约 100 字节，逐条 fsync"
  echo "写者数：${writers[*]}"
} >"$result_dir/setup.txt"

for n in "${writers[@]}"; do
  echo "== $n 个并行写者，每个 $per_writer 次写入"
  mkdir -p "$result_dir/n$n" "data/o3-fsync-scale/n$n"
  LC_ALL=C S_TIME_FORMAT=ISO iostat -d -x -t "$disk" 1 >"$result_dir/n$n/iostat.log" 2>&1 &
  io_pid=$!
  mpstat -P ALL 1 >"$result_dir/n$n/mpstat.log" 2>&1 &
  cpu_pid=$!
  pids=()
  start=$(date +%s%N)
  for i in $(seq 1 "$n"); do
    mkdir -p "data/o3-fsync-scale/n$n/w$i"
    bin/enrolld -data "data/o3-fsync-scale/n$n/w$i" -bench-fsync "$per_writer" \
      >"$result_dir/n$n/w$i.txt" 2>&1 &
    pids+=("$!")
  done
  status=0
  for pid in "${pids[@]}"; do wait "$pid" || status=1; done
  end=$(date +%s%N)
  kill "$io_pid" "$cpu_pid" 2>/dev/null || true
  wait "$io_pid" "$cpu_pid" 2>/dev/null || true
  [ "$status" -eq 0 ] || { echo "写者退出异常：n$n" >&2; exit 1; }
  total=$((n * per_writer))
  awk -v n="$n" -v per="$per_writer" -v total="$total" -v ns="$((end - start))" \
    'BEGIN { seconds=ns/1000000000; printf "%d,%d,%d,%.3f,%.1f\n", n, per, total, seconds, total/seconds }' \
    | tee -a "$result_dir/summary.csv"
done
