#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/retest-timed-lib.sh"

do_injections() {
  wait_until 60
  sudo scripts/inject.sh slow 8102 14 || return
  wait_until 180
  sudo scripts/inject.sh restore 8102 25 || return
}

timed_run "${1:-def-c3-outlier}" '168@240s' 'ok_rps error_rate p99_ms'
