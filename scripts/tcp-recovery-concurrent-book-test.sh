#!/usr/bin/env bash
# Verify a nonempty snapshot plus a live event buffered during recovery.
set -Eeuo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
exec bash "${SCRIPT_DIR}/tcp-recovery-replay-test.sh" concurrent-book

