#!/usr/bin/env bash
set -euo pipefail

tag=${1:?Pass one upstream stable release tag}
if ! [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  printf 'Expected a stable upstream tag, got %s\n' "$tag" >&2
  exit 64
fi
git fetch --no-tags https://github.com/vorssaint/vorssaint-utils.git "refs/tags/$tag"
git -c user.name='Notch Desk build' -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
  merge --no-edit --no-ff FETCH_HEAD
