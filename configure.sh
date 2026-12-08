#!/usr/bin/env bash
set -euo pipefail

input="${1:-system}"
fallback="${2:-128}"
case "$input" in
  system|microphone|auto) ;;
  *) printf 'Input must be system, microphone, or auto.\n' >&2; exit 2 ;;
esac
if ! [[ "$fallback" =~ ^[0-9]+([.][0-9]+)?$ ]] || ! awk -v n="$fallback" 'BEGIN { exit !(n >= 40 && n <= 220) }'; then
  printf 'Fallback BPM must be between 40 and 220.\n' >&2
  exit 2
fi
config_dir="${XDG_CONFIG_HOME:-$HOME/.config}/omarchy"
mkdir -p "$config_dir"
tmp="$config_dir/.beat-saver.json.tmp"
printf '{\n  "input": "%s",\n  "fallbackBpm": %s\n}\n' "$input" "$fallback" > "$tmp"
mv "$tmp" "$config_dir/beat-saver.json"
printf 'Saved %s input with %s BPM fallback.\n' "$input" "$fallback"
