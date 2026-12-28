#!/bin/bash
# Make one Feed and Ideas edition from the sources you allowed.
#   COCO_HOST=~/coco-host host-extension/run_feed.sh
# COCO_HOST is the Hermes checkout with coco-host.patch applied.
set -euo pipefail
host="${COCO_HOST:?set COCO_HOST to the patched Hermes checkout}"
root="${HERMES_HOME:-$HOME/.hermes}/coco-personalization"
[[ -x "$root/bin/coco-foundation-model" ]] || {
  echo "Local inference runtime is missing; rerun install_feed.sh without --skip-writer and register the runtime." >&2
  exit 1
}
export PYTHONPATH="$root/code:$host" PYTHONNOUSERSITE=1
cd "$root/code"
exec "$host/scripts/hermes-python" -m host.personalization.connector_cli \
  --config "$root/collectors.json" scheduled \
  --slot "daily-$(date +%F)-h$(date +%H)" \
  --program "$root/bin/coco-foundation-model" "$@"
