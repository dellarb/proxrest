#!/bin/sh
# Check that a tag's release is documented in CHANGELOG.md and print the release notes for it.
#
#  release-notes.sh --check v1.2.3-beta1   exit 0 when "## 1.2.3~beta1" has at least one bullet, else exit 1
#  release-notes.sh --notes v1.2.3-beta1   print that section's bullets (no heading) as Markdown release notes
#
# The section runs from its "## <version>" heading to the next "## " heading. "## Unreleased" is not a release.
# Usage: packaging/release-notes.sh --check|--notes <tag>
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
CHANGELOG=${CHANGELOG:-$HERE/../CHANGELOG.md}

mode=${1-}
tag=${2-}
case "$mode" in
  --check|--notes) ;;
  *) echo 'usage: packaging/release-notes.sh --check|--notes <tag>' >&2; exit 64 ;;
esac
version=$("$HERE/release-version.sh" "$tag") || exit 64

section=$(awk -v want="## $version" '
  $0 == want { inside = 1; next }
  inside && /^## / { inside = 0 }
  inside { print }
' "$CHANGELOG")

bullets=$(printf '%s\n' "$section" | grep -c '^[*-][[:space:]]' || true)

if [ "$mode" = --check ]; then
  if [ "$bullets" -eq 0 ]; then
    printf 'CHANGELOG.md has no release notes for %s (expected a "## %s" section with at least one bullet).\n' \
      "$version" "$version" >&2
    exit 1
  fi
  printf 'CHANGELOG.md documents %s (%s bullet(s))\n' "$version" "$bullets"
  exit 0
fi

[ "$bullets" -gt 0 ] || exit 0
printf '## %s\n\n' "$version"
printf '%s\n' "$section" | sed -e '/./,$!d' -e :a -e '/^\n*$/{$d;N;ba' -e '}'
