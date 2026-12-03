#!/bin/sh
# Print the Debian version for a release tag: release-version.sh v1.2.3 -> 1.2.3, v1.2.3-beta1 -> 1.2.3~beta1.
# A beta tag maps to a Debian "~" version so the beta sorts before the final release of the same upstream version.
# Usage: packaging/release-version.sh <tag>
set -eu

tag=${1-}
case "$tag" in
  v[0-9]*.[0-9]*.[0-9]*-beta*) re='^v([0-9]+\.[0-9]+\.[0-9]+)-beta([1-9][0-9]*)$' ;;
  v[0-9]*.[0-9]*.[0-9]*)       re='^v([0-9]+\.[0-9]+\.[0-9]+)$' ;;
  *)                           re='' ;;
esac

version=''
[ -n "$re" ] && version=$(printf '%s\n' "$tag" | sed -nE "s/$re/\\1/p" | head -1)
if [ -z "$version" ]; then
  printf 'release-version.sh: expected a tag like v1.2.3 or v1.2.3-beta1, got %s\n' "${1-<none>}" >&2
  exit 64
fi

case "$tag" in
  *-beta*) printf '%s~beta%s\n' "$version" "${tag##*-beta}" ;;
  *)       printf '%s\n' "$version" ;;
esac
