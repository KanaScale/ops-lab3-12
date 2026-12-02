#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/retest-timed-lib.sh"

do_injections() {
  wait_until 60
  sudo scripts/inject.sh kill 8102
  wait_until 160
  sudo scripts/inject.sh pause 8103 20
}

timed_run "${1:-def-c1-stop}" '168@240s' 'ok_rps error_rate p99_ms timeout codes'
