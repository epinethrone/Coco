#!/bin/bash
# Install the Feed and Ideas code for Hermes on this Mac.
#   host-extension/install_feed.sh --user <dashboard username> [--profile default] [--skip-writer]
# Keeps an existing store, pairing and collectors.json. Never edits config.yaml.
set -euo pipefail
profile=default user="" writer=1
while [[ $# -gt 0 ]]; do
  case "$1" in
    --user) [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || { echo "--user needs a name" >&2; exit 2; }; user="$2"; shift 2 ;;
    --profile) [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || { echo "--profile needs a name" >&2; exit 2; }; profile="$2"; shift 2 ;;
    --skip-writer) writer=0; shift ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done
[[ -n "$user" ]] || { echo "usage: $0 --user <dashboard username>" >&2; exit 2; }
repo="$(cd "$(dirname "$0")/.." && pwd)"
root="${HERMES_HOME:-$HOME/.hermes}/coco-personalization"
umask 077
mkdir -p "$root/store" "$root/bin"
chmod 700 "$root" "$root/store" "$root/bin"

new="$(mktemp -d "$root/code.new.XXXXXX")"
trap 'rm -rf "$new"' EXIT
mkdir -p "$new/host" "$new/contracts"
cp -R "$repo/host/personalization" "$new/host/"
cp -R "$repo/personalization" "$new/"
cp -R "$repo/contracts/personalization" "$new/contracts/"
find "$new" -name __pycache__ -type d -prune -exec rm -rf {} +
if [[ $writer == 1 ]]; then
  xcrun swiftc -parse-as-library "$repo/host/personalization/apple/LocalModel.swift" \
    -o "$new/coco-foundation-model"
  mv "$new/coco-foundation-model" "$root/bin/coco-foundation-model"
fi
if [[ -e "$root/code" ]]; then
  rm -rf "$root/code.previous"
  mv "$root/code" "$root/code.previous"
fi
mv "$new" "$root/code"
trap - EXIT
[[ -e "$root/collectors.json" ]] || echo '{"collectors": []}' > "$root/collectors.json"

cat <<EOF
Installed in $root

Add this to ${HERMES_HOME:-$HOME/.hermes}/config.yaml, then restart the dashboard:

coco_personalization:
  enabled: true
  code_root: $root/code
  store_root: $root/store
  subject: {provider: basic, issuer: "", org_id: "", user_id: "$user"}
  profile: $profile
EOF
[[ $writer == 0 ]] || echo "
The writer changed, so register it again with coco_admin register-runtime."
