#!/usr/bin/env bash
# Every record a writer can leave, with one copy missing, damaged, stale, cut or
# unwritable, through the real boot.scr.cmd and the real ceralive-boot-state.sh.
# The invariants and the bounds are stated in tests/lib/boot_record_pair.py.
set -euo pipefail
exec python3 -I "$(dirname "${BASH_SOURCE[0]}")/lib/boot_record_pair.py"
