#!/usr/bin/env bash
# C、D 定时复测共用：以 run3.sh 写出的 data/run-start 为计时起点。

wait_until() {
  local delay=$((t0 + $1 - $(date +%s)))
  if ((delay > 0)); then sleep "$delay"; fi
}

timed_run() {
  cd "$(dirname "${BASH_SOURCE[0]}")/.."
  local name=$1 plan=$2 columns=$3
  local old_mtime runpid up_count backends
  local -a table_columns

  if [ -e "runs/$name" ]; then
    echo "runs/$name 已存在，请给脚本传入新结果名。" >&2
    return 1
  fi
  backends=$(curl -fsS -m 5 http://127.0.0.1:8090/backends)
  up_count=$(grep -c '"up": true' <<<"$backends" || true)
  if [ "$up_count" -ne 3 ]; then
    echo "需要三台已就绪的后端，目前 up=true 的数量为 $up_count：" >&2
    echo "$backends" >&2
    return 1
  fi
  curl -fsS -m 5 http://127.0.0.1:8091/config >/dev/null
  sudo -v

  old_mtime=$(stat -c %y data/run-start 2>/dev/null || true)
  scripts/run3.sh "$name" \
    -url http://127.0.0.1:8080/api/courses/1 \
    -plan "$plan" &
  runpid=$!
  until [ -s data/run-start ] && [ "$(stat -c %y data/run-start)" != "$old_mtime" ]; do
    if ! kill -0 "$runpid" 2>/dev/null; then
      wait "$runpid" || true
      echo "压测未能开始，请检查 runs/$name/meta.txt 和终端输出。" >&2
      return 1
    fi
    sleep 0.2
  done

  t0=$(cat data/run-start)
  if ! do_injections; then
    echo "故障注入失败，正在停止本轮压测；runs/$name 不能用于结果比较。" >&2
    pkill -TERM -P "$runpid" 2>/dev/null || true
    kill -TERM "$runpid" 2>/dev/null || true
    wait "$runpid" 2>/dev/null || true
    return 1
  fi
  wait "$runpid"
  read -r -a table_columns <<<"$columns"
  scripts/table.sh "runs/$name" "${table_columns[@]}"
  cat "runs/$name/summary.md"
}
