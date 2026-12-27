#!/usr/bin/env bash
# Retry a command only when it failed on a transient download/transport error.
#
# Compile, test, verification, and checksum failures are never retried. Up to 3 retries with
# 10 s / 20 s / 40 s exponential backoff plus 0..9 s random jitter; only the last 2 MB of each attempt's output is kept for classification.
set -euo pipefail

if [ "$#" -eq 0 ]; then
  echo "usage: with-download-retry.sh <command> [args...]" >&2
  exit 64
fi

out_file="$(mktemp)"
err_file="$(mktemp)"
trap 'rm -f "$out_file" "$err_file"' EXIT

transient='(Too Many Requests|status code 429|HTTP(/[0-9.]+)? (429|5[0-9][0-9])|Connection (reset|refused|timed out)|Could not resolve host|Temporary failure in name resolution|TLS handshake timeout|i/o timeout|SocketException|HandshakeException|Failed to download|Read timed out|50[0234] (Bad Gateway|Service Unavailable|Gateway Time-?out|Internal Server Error)|unexpected EOF)'
fatal='(error\[E[0-9]+\]|error: could not compile|test result: FAILED|Some tests failed|checksum|sha256sum: WARNING|signature verification|FAILED:)'

base_unit="${WITH_DOWNLOAD_RETRY_BASE_DELAY_SECONDS:-10}"
if ! [[ "$base_unit" =~ ^[0-9]+$ ]] || [ "$base_unit" -gt 60 ]; then
  echo "with-download-retry: WITH_DOWNLOAD_RETRY_BASE_DELAY_SECONDS must be an integer in 0..60." >&2
  exit 64
fi

for attempt in 1 2 3 4; do
  set +e
  "$@" >"$out_file" 2>"$err_file"
  status=$?
  set -e
  if [ "$status" -eq 0 ]; then
    cat "$out_file"
    if [ -s "$err_file" ]; then
      cat "$err_file" >&2
    fi
    exit 0
  fi
  if [ -s "$out_file" ]; then
    cat "$out_file" >&2
  fi
  if [ -s "$err_file" ]; then
    cat "$err_file" >&2
  fi
  tail_text="$(cat "$err_file" "$out_file" | tail -c 2000000)"
  if printf '%s' "$tail_text" | grep -Eq "$fatal"; then
    echo "with-download-retry: non-transient failure (exit ${status}); not retrying." >&2
    exit "$status"
  fi
  if [ "$attempt" -eq 4 ] || ! printf '%s' "$tail_text" | grep -Eiq "$transient"; then
    exit "$status"
  fi
  base_delay=$((base_unit << (attempt - 1)))
  if [ -n "${WITH_DOWNLOAD_RETRY_JITTER_SECONDS:-}" ]; then
    jitter="$WITH_DOWNLOAD_RETRY_JITTER_SECONDS"
    if ! [[ "$jitter" =~ ^[0-9]+$ ]] || [ "$jitter" -gt 9 ]; then
      echo "with-download-retry: WITH_DOWNLOAD_RETRY_JITTER_SECONDS must be an integer in 0..9." >&2
      exit 64
    fi
  else
    jitter=$((RANDOM % 10))
  fi
  delay=$((base_delay + jitter))
  echo "with-download-retry: transient download error (attempt ${attempt}); retrying in ${delay}s." >&2
  sleep "$delay"
done
