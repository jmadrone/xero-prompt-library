#!/usr/bin/env bash
# Copy the canonical files in shared/references/ into every skill's references/ folder.
# Each skill folder must be self-contained (it is installed on its own), so the copies are
# intentional. Edit the files in shared/references/, then run this script.
#
#   scripts/sync-shared-references.sh          # write the copies
#   scripts/sync-shared-references.sh --check  # exit 1 if any copy is out of date (for CI)
set -euo pipefail
cd "$(dirname "$0")/.."

SKILLS=(
  javascript
  python/xero-integration-multi-tenant-python
  lovable/xero-integration-single-account
  lovable/xero-integration-multi-account
)

check=false
[[ "${1:-}" == "--check" ]] && check=true
stale=0

for src in shared/references/*.md; do
  name=$(basename "$src")
  for skill in "${SKILLS[@]}"; do
    dest="$skill/references/$name"
    expected=$(printf '<!-- Generated from shared/references/%s. Edit that file, then run scripts/sync-shared-references.sh. -->\n\n' "$name"; cat "$src")
    if $check; then
      if [[ ! -f "$dest" ]] || [[ "$(cat "$dest")" != "$expected" ]]; then
        echo "out of date: $dest"
        stale=1
      fi
    else
      mkdir -p "$skill/references"
      printf '%s\n' "$expected" > "$dest"
      echo "wrote $dest"
    fi
  done
done

exit $stale
