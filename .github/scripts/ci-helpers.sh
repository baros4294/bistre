#!/usr/bin/env bash
# Shared CI runner helper commands for Linux jobs.
# Usage:
#   ci-helpers.sh apt-cached <cache-dir> <pkg> [pkg...]
#   ci-helpers.sh arabic-font
set -euo pipefail

cmd="${1:-}"
shift || true

apt_cached() {
  local cache_dir="${1:?cache dir required}"
  shift
  if [ "$#" -eq 0 ]; then
    echo "ERROR: at least one apt package name is required" >&2
    exit 2
  fi
  if [ "${APT_CACHE_HIT:-}" = "true" ] && compgen -G "${cache_dir}/*.deb" >/dev/null; then
    echo "::group::Install $* from cached .deb packages"
    if sudo dpkg -i "${cache_dir}/"*.deb; then
      echo "::endgroup::"
      return 0
    fi
    echo "::warning::Cached .deb install failed for $*; falling back to apt-get." >&2
    echo "::endgroup::"
  fi
  echo "::group::Install $* via apt-get"
  sudo apt-get update -qq
  rm -rf "$cache_dir"
  mkdir -p "$cache_dir"
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -f --no-install-recommends \
    -o "Dir::Cache::archives=${cache_dir}" "$@"
  sudo rm -rf "${cache_dir}/partial" "${cache_dir}/lock"
  sudo chown -R "$(id -u):$(id -g)" "$cache_dir"
  echo "::endgroup::"
}

provision_arabic_font() {
  local font_dir="${HOME}/.local/share/bistre-ci-fonts"
  local dest="${font_dir}/NotoSansArabic-Regular.ttf"
  if [ -f "$dest" ]; then
    return 0
  fi
  echo "::group::Install fonts-noto-core via apt-get"
  sudo apt-get update -qq
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends fonts-noto-core
  mkdir -p "$font_dir"
  cp /usr/share/fonts/truetype/noto/NotoSansArabic-Regular.ttf "$dest"
  echo "::endgroup::"
}

case "$cmd" in
  apt-cached) apt_cached "$@" ;;
  arabic-font) provision_arabic_font ;;
  *)
    echo "Usage: $0 <apt-cached <cache-dir> <pkg...> | arabic-font>" >&2
    exit 2
    ;;
esac
