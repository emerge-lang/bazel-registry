#!/usr/bin/env bash
# Compares the registry between BASE_REF and HEAD.
#  * fails if any already-published module version was modified or deleted (published versions are immutable)
#  * fails if a version was removed from a module's metadata.json
#  * prints the newly added module versions as a JSON array of {"module": ..., "version": ...} to stdout
#
# usage: changed-module-versions.sh <base-ref>
set -euo pipefail

base="${1:?usage: $0 <base-ref>}"
errors=0
error() {
  echo "::error::$*" >&2
  errors=$((errors + 1))
}

new_versions=()

# --no-renames: a rename shows up as a deletion plus an addition, both of which we want to see
while IFS=$'\t' read -r status path; do
  # modules/<module>/<version>/<file...>
  IFS=/ read -r top module version rest <<<"$path"
  [ "$top" = "modules" ] || continue

  if [ "$version" = "metadata.json" ] && [ -z "$rest" ]; then
    continue # validated below
  fi
  if [ -z "$rest" ]; then
    error "$path: unexpected file directly in the module directory"
    continue
  fi

  if git cat-file -e "$base:modules/$module/$version" 2>/dev/null; then
    error "$path: $module@$version is already published and must not be changed ($status). Add a new version (e.g. with a .bcr.N suffix) instead."
  else
    new_versions+=("$module@$version")
  fi
done < <(git diff --no-renames --name-status "$base" HEAD -- modules/)

# versions must never be removed from metadata.json
for metadata in $(git diff --name-only "$base" HEAD -- 'modules/*/metadata.json'); do
  git cat-file -e "$base:$metadata" 2>/dev/null || continue
  if [ ! -f "$metadata" ]; then
    error "$metadata was deleted"
    continue
  fi
  removed=$(jq -n -r \
    --argjson old "$(git show "$base:$metadata" | jq '.versions')" \
    --argjson new "$(jq '.versions' "$metadata")" \
    '$old - $new | join(", ")')
  if [ -n "$removed" ]; then
    error "$metadata: published versions must not be removed: $removed"
  fi
done

if [ "$errors" -gt 0 ]; then
  exit 1
fi

if [ "${#new_versions[@]}" -eq 0 ]; then
  echo '[]'
else
  printf '%s\n' "${new_versions[@]}" | sort -u \
    | jq -R -s -c 'split("\n") | map(select(length > 0) | split("@") | {module: .[0], version: .[1]})'
fi
