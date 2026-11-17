#!/usr/bin/env bash
# Static checks for a single module version in this registry:
#  * the version directory contains MODULE.bazel and source.json
#  * MODULE.bazel declares the matching module name and version
#  * the version is listed in the module's metadata.json
#  * source.json is well-formed for its type
#  * for git_repository sources: the ref exists in the remote and the MODULE.bazel found there
#    (under strip_prefix) is identical to the one in the registry
#
# Run from the registry root.
# usage: verify-module-version.sh <module> <version>
set -euo pipefail

module="${1:?usage: $0 <module> <version>}"
version="${2:?usage: $0 <module> <version>}"
dir="modules/$module/$version"

errors=0
error() {
  echo "::error file=$dir::$module@$version: $*" >&2
  errors=$((errors + 1))
}
finish() {
  if [ "$errors" -gt 0 ]; then
    echo "$module@$version: $errors error(s)" >&2
    exit 1
  fi
  echo "$module@$version: OK"
  exit 0
}

if [ ! -d "$dir" ]; then
  error "$dir does not exist"
  finish
fi
for f in MODULE.bazel source.json; do
  [ -f "$dir/$f" ] || error "$dir/$f is missing"
done
[ "$errors" -eq 0 ] || finish

# --- MODULE.bazel -----------------------------------------------------------------------------------------------------
# the module(...) call, from its first line up to the closing parenthesis at the start of a line
module_call=$(awk '/^module\(/ { inside = 1 } inside { print } inside && /^\)/ { exit }' "$dir/MODULE.bazel")
if [ -z "$module_call" ]; then
  error "MODULE.bazel has no module(...) declaration"
else
  declared_name=$(sed -nE 's/^[[:space:]]*name[[:space:]]*=[[:space:]]*"([^"]*)".*/\1/p' <<<"$module_call" | head -n1)
  declared_version=$(sed -nE 's/^[[:space:]]*version[[:space:]]*=[[:space:]]*"([^"]*)".*/\1/p' <<<"$module_call" | head -n1)
  [ "$declared_name" = "$module" ] || error "MODULE.bazel declares name \"$declared_name\", expected \"$module\""
  [ "$declared_version" = "$version" ] || error "MODULE.bazel declares version \"$declared_version\", expected \"$version\""
fi

# --- metadata.json ----------------------------------------------------------------------------------------------------
metadata="modules/$module/metadata.json"
if [ ! -f "$metadata" ]; then
  error "$metadata is missing"
elif ! jq -e --arg v "$version" '.versions | index($v)' "$metadata" >/dev/null; then
  error "version is not listed in $metadata"
fi

# --- source.json ------------------------------------------------------------------------------------------------------
if ! jq -e 'type == "object"' "$dir/source.json" >/dev/null 2>&1; then
  error "source.json is not a valid JSON object"
  finish
fi

source_type=$(jq -r '.type // "archive"' "$dir/source.json")
case "$source_type" in
  archive)
    jq -e '.url | type == "string" and length > 0' "$dir/source.json" >/dev/null || error "source.json: archive source requires \"url\""
    jq -e '.integrity | type == "string" and test("^sha(256|384|512)-")' "$dir/source.json" >/dev/null \
      || error "source.json: archive source requires an SRI \"integrity\" (sha256-/sha384-/sha512-...)"
    # the integrity itself is verified by Bazel when fetching the module
    ;;

  git_repository)
    remote=$(jq -r '.remote // empty' "$dir/source.json")
    commit=$(jq -r '.commit // empty' "$dir/source.json")
    tag=$(jq -r '.tag // empty' "$dir/source.json")
    strip_prefix=$(jq -r '.strip_prefix // empty' "$dir/source.json")

    [ -n "$remote" ] || error "source.json: git_repository source requires \"remote\""
    if [ -n "$commit" ] && [ -n "$tag" ]; then
      error "source.json: specify exactly one of \"commit\" and \"tag\""
    elif [ -z "$commit" ] && [ -z "$tag" ]; then
      error "source.json: git_repository source requires \"commit\" or \"tag\""
    fi
    [ "$errors" -eq 0 ] || finish

    clone=$(mktemp -d)
    trap 'rm -rf "$clone"' EXIT
    git -C "$clone" init --quiet
    if [ -n "$tag" ]; then
      ref="refs/tags/$tag"
    else
      ref="$commit"
    fi
    if ! git -C "$clone" fetch --quiet --depth 1 "$remote" "$ref"; then
      error "could not fetch $ref from $remote"
      finish
    fi
    resolved=$(git -C "$clone" rev-parse 'FETCH_HEAD^{commit}')
    echo "::notice file=$dir/source.json::$module@$version: ${tag:-$commit} resolves to commit $resolved"

    upstream_path="${strip_prefix:+$strip_prefix/}MODULE.bazel"
    if ! git -C "$clone" cat-file -e "FETCH_HEAD:$upstream_path" 2>/dev/null; then
      if [ -n "$strip_prefix" ] && ! git -C "$clone" cat-file -e "FETCH_HEAD:$strip_prefix" 2>/dev/null; then
        error "strip_prefix \"$strip_prefix\" does not exist at ${tag:-$commit} in $remote"
      else
        error "$upstream_path does not exist at ${tag:-$commit} in $remote"
      fi
    elif ! diff -u --label "$remote@${tag:-$commit}:$upstream_path" --label "$dir/MODULE.bazel" \
        <(git -C "$clone" show "FETCH_HEAD:$upstream_path") "$dir/MODULE.bazel"; then
      error "MODULE.bazel differs from $upstream_path at ${tag:-$commit} in $remote (see diff above)"
    fi
    ;;

  *)
    error "source.json: unsupported source type \"$source_type\""
    ;;
esac

finish
