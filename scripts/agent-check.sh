#!/usr/bin/env sh
# Portable deterministic verification gate for all coding harnesses, git hooks, and CI.
# Usage:
#   ./scripts/agent-check.sh           # full configured gate (just check-all, includes dead-code --strict)
#   ./scripts/agent-check.sh --fast    # fast static/lint/guard/i18n/dead-code gate (for PostToolUse hooks)
#
# Set AGENT_ALLOW_GATE_EDIT=1 only when an approved task intentionally edits lint/guard configuration.

set -eu

MODE="${1:-full}"

# Git for Windows prepends /usr/bin and /mingw64/bin, shadowing MSVC link.exe with GNU link.
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    front=""
    back=""
    old_ifs="$IFS"
    IFS=":"
    for entry in $PATH; do
      case "$entry" in
        /usr/bin|/bin|/mingw64/bin|/usr/local/bin) back="${back:+$back:}$entry" ;;
        *) front="${front:+$front:}$entry" ;;
      esac
    done
    IFS="$old_ifs"
    PATH="${front}${back:+:$back}"
    export PATH
    ;;
esac

# Guardrail: fail on unapproved weakening of lint/guard/test-harness configuration in working diff.
if [ "${AGENT_ALLOW_GATE_EDIT:-0}" != "1" ] && command -v git >/dev/null 2>&1 && git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  changed_gates="$(git status --porcelain -- clippy.toml analysis_options.yaml Cargo.toml deny.toml .github/workflows/ci.yml tools/bistre_guard tools/bistre_lints tools/bistre_i18n 2>/dev/null || true)"
  if [ -n "$changed_gates" ]; then
    diff_out="$(git diff HEAD -- clippy.toml analysis_options.yaml Cargo.toml deny.toml .github/workflows/ci.yml tools/bistre_guard tools/bistre_lints tools/bistre_i18n 2>/dev/null || true)"
    if printf '%s\n' "$diff_out" | grep -Eq '^\+.*(=[[:space:]]*"allow"|=[[:space:]]*"warn"|:[[:space:]]*false|allow-unwrap-in-tests[[:space:]]*=[[:space:]]*true|allow-expect-in-tests[[:space:]]*=[[:space:]]*true)'; then
      echo "[agent-check] FAIL: detected potential lint/guard/deny weakening in diff. Set AGENT_ALLOW_GATE_EDIT=1 only when explicitly scoped." >&2
      exit 1
    fi
    echo "[agent-check] NOTICE: gate/lint config modified; verify change is in task scope."
  fi
fi

run_step() {
  label="$1"
  shift
  echo "[agent-check] RUN ($label): $*"
  "$@"
}

if [ "$MODE" = "--fast" ]; then
  run_step "fmt-check" just fmt-check
  run_step "guard" just guard
  run_step "i18n-check" just i18n-check
  run_step "lint-dart" just lint-dart
  run_step "dead-code" just dead-code --strict
  echo "[agent-check] PASS (fast mode)"
  exit 0
fi

run_step "check-all" just check-all
echo "[agent-check] PASS (full mode)"
