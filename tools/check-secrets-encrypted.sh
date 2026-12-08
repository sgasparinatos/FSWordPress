#!/usr/bin/env bash
# Fails if any services/*.secrets.env is not SOPS-encrypted (pre-commit and CI, PLAN.md §11.3).
set -euo pipefail
cd "${1:-$(cd "$(dirname "$0")/.." && pwd)}"
rc=0
for f in services/*.secrets.env; do
  [[ -e "$f" ]] || continue
  if ! grep -q '^sops_mac=' "$f"; then echo "NOT ENCRYPTED: $f (run: sops --encrypt --in-place $f)" >&2; rc=1; fi
done
exit $rc
