#!/usr/bin/env bash
set -euo pipefail

tag="$1"
if [[ ! "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Expected a release tag in vX.Y.Z format" >&2
  exit 1
fi

commit="$(git rev-parse --verify "refs/tags/${tag}^{commit}")"
if ! git merge-base --is-ancestor "$commit" HEAD; then
  echo "$tag is not part of the main branch history" >&2
  exit 1
fi

version="${tag#v}"
if [[ "$(git show "$commit:VERSION" | tr -d '[:space:]')" != "$version" ]]; then
  echo "VERSION at $tag does not match $version" >&2
  exit 1
fi
if lookup="$(gh api --silent "repos/$GITHUB_REPOSITORY/releases/tags/$tag" 2>&1)"; then
  echo "GitHub release for $tag already exists"
  exit 0
elif [[ "$lookup" != *"(HTTP 404)"* ]]; then
  echo "$lookup" >&2
  exit 1
fi

notes="$(git show "$commit:CHANGELOG.md" | awk -v version="$version" '
  /^##? / {
    if (found) finished = 1
    found = ($2 == version || $2 == "<small>" version || index($2, "[" version "](") == 1)
    next
  }
  found && !finished { print }
')"
if ! grep -q '[^[:space:]]' <<< "$notes"; then
  echo "No changelog notes found for $tag" >&2
  exit 1
fi

printf '%s\n' "$notes" | gh release create "$tag" --repo "$GITHUB_REPOSITORY" \
  --verify-tag --title "Release $version" --notes-file -
