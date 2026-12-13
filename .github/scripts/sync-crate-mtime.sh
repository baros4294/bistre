#!/usr/bin/env bash
# Restore cached Rust source timestamps across Linux and Windows runners.
set -euo pipefail

if command -v python3 >/dev/null 2>&1 && python3 --version >/dev/null 2>&1; then
  exec python3 .github/scripts/sync-crate-mtime.py
else
  exec python .github/scripts/sync-crate-mtime.py
fi
