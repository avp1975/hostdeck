#!/usr/bin/env bash
# Fails if a tracked file (docs/ excluded, binaries included) contains personal data, or if a
# Cyrillic letter appears outside the Ukrainian string catalogs. Usage: scripts/privacy-check.sh
set -euo pipefail
cd "$(dirname "$0")/.."

# Patterns are split so this file itself stays clean.
FORBIDDEN="4837ZP""4577|JXN7T4""LFHY|next""door|users-Mac""Book|MacBook""Pro16|/Users""/user"

status=0
files=()
while IFS= read -r -d '' f; do
    [ -f "$f" ] && files+=("$f")
done < <(git ls-files -z -- . ':!docs')
[ ${#files[@]} -gt 0 ] || { echo "privacy-check: no files" >&2; exit 1; }

if hits=$(grep -I -a -nE "$FORBIDDEN" -- "${files[@]}" 2>/dev/null; grep -l -a -E "$FORBIDDEN" -- "${files[@]}" 2>/dev/null); [ -n "$hits" ]; then
    echo "privacy-check: personal data found:" >&2
    echo "$hits" >&2
    status=1
fi

# Cyrillic (UTF-8 lead bytes D0-D3) outside catalogs and uk.lproj.
allowed='\.xcstrings$|/uk\.lproj/'
cyr=()
for f in "${files[@]}"; do
    printf '%s\n' "$f" | grep -qE "$allowed" && continue
    # Only text files count; images and other binaries are skipped.
    grep -qI . "$f" 2>/dev/null || continue
    perl -ne 'BEGIN { binmode STDIN } exit 1 if /[\xD0-\xD3][\x80-\xBF]/' "$f" || cyr+=("$f")
done
if [ ${#cyr[@]} -gt 0 ]; then
    echo "privacy-check: Cyrillic outside catalogs:" >&2
    printf '  %s\n' "${cyr[@]}" >&2
    status=1
fi

[ $status -eq 0 ] && echo "privacy-check: clean (${#files[@]} files)"
exit $status
