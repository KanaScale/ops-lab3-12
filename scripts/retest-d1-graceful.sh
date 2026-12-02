#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/retest-timed-lib.sh"

do_injections() {
  wait_until 30
  curl -fsS -X POST 'http://127.0.0.1:8091/rollout?version=v3&mode=graceful' || return
}

timed_run "${1:-def-d1-graceful}" '168@420s' 'ok_rps error_rate p99_ms timeout codes'
