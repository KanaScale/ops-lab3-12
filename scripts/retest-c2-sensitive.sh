#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/retest-timed-lib.sh"

do_injections() {
  wait_until 40
  sudo scripts/inject.sh pause all 2 || return
}

timed_run "${1:-def-c2-sensitive}" '168@120s' 'ok_rps error_rate p99_ms timeout codes'
