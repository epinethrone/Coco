#!/bin/sh
# Standalone probe of the PersonalizationWireCore section of
# Hermes/FeedHostProjection.swift (extracted verbatim between its markers).
# Synthetic keys and the synthetic v1 golden fixtures only; no host, network
# or account access. Optional cross-check against the host ADR-072 code needs
# a Python with `cryptography`: PY=/path/to/python ./run.sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
# Static guard: the personalization client (from its section marker to the
# end of the file) must never forward an outer host credential, and leases
# must use the continuous clock, not systemUptime (which stops in sleep).
section=$(sed -n '/^\/\/ MARK: - Personalization v1 signed bootstrap/,$p' "$root/Hermes/FeedHostProjection.swift")
if printf '%s\n' "$section" | grep -n -E 'openToken|pageToken|X-Hermes-Session-Token|"Authorization"|"Cookie"|signedRequest\(|systemUptime' ; then
  echo "FAIL: outer credential or non-continuous clock in personalization client" >&2; exit 1
fi
if grep -n -E 'hostLeaseDeadline[^\n]*systemUptime|proposalLeaseDeadline[^\n]*systemUptime' \
     "$root/Hermes/Feed.swift" "$root/Hermes/IdeasTab.swift"; then
  echo "FAIL: lease measured with systemUptime" >&2; exit 1
fi
echo "static guard passed"
work=${TMPDIR:-/tmp}/coco-personalization-probe.$$
mkdir -p "$work"
trap 'rm -rf "$work"' EXIT
{ echo 'import Foundation'; echo 'import CryptoKit'
  sed -n '/^\/\/ MARK: - Personalization v1 signed bootstrap/,/^\/\/ END PersonalizationWireCore/p' \
    "$root/Hermes/FeedHostProjection.swift"; } > "$work/core.swift"
cp "$here/main.swift" "$work/main.swift"
swiftc -swift-version 5 "$work/core.swift" "$work/main.swift" -o "$work/probe"
if [ -n "${PY:-}" ]; then
  (cd "$root" && PYTHONDONTWRITEBYTECODE=1 "$PY" "$here/cross.py" sign "$root" "$work")
else
  echo '{}' > "$work/cross.json"
fi
"$work/probe" "$root/contracts/personalization/v1" "$work/cross.json" "$work/request.json"
if [ -n "${PY:-}" ]; then
  (cd "$root" && PYTHONDONTWRITEBYTECODE=1 "$PY" "$here/cross.py" verify "$root" "$work")
fi
