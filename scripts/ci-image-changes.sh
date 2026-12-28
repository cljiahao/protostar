#!/usr/bin/env bash
# scripts/ci-image-changes.sh — decide whether validate-skills.yml must run the image smoke jobs.
# Usage: bash scripts/ci-image-changes.sh <event-name> <base-sha> <head-sha>
# Prints exactly one word on stdout: `true` (run them) or `false` (skip them). Always exits 0; every doubt prints `true`.
#
# Threat: a change that can leave a scaffolded project's image unable to build or start merges without the
# image jobs having run.
# Design: an allow-list for skipping. `false` needs a `pull_request` event and a readable, non-empty diff in which
# no path is one of
#   skills/scaffold/**   scripts/deploy-smoke.sh   scripts/ci-image-changes.sh
#   .github/workflows/image-smoke.yml   .github/workflows/validate-skills.yml
# Renames are read as a delete plus an add (--no-renames), so both ends are checked.
# Will not catch: a base image, package registry or CI runner that changes without a commit (the monthly
# schedule of image-smoke.yml does); a file outside the list that a future scaffold starts to copy.
set -uo pipefail

changes() {
  local event="${1-}" base="${2-}" head="${3-}"
  [[ "$event" == "pull_request" ]] || { echo true; return; }
  [[ "$base" =~ ^[0-9a-f]{40,64}$ && "$head" =~ ^[0-9a-f]{40,64}$ ]] || { echo true; return; }
  local tmp
  tmp="$(mktemp "${TMPDIR:-/tmp}/ci-image-changes.XXXXXX")" || { echo true; return; }
  if ! git diff --name-only -z --no-renames "$base" "$head" -- >"$tmp" 2>/dev/null; then
    rm -f "$tmp"; echo true; return
  fi
  local path n=0 verdict=false
  while IFS= read -r -d '' path; do
    n=$((n + 1))
    case "$path" in
      skills/scaffold/* | scripts/deploy-smoke.sh | scripts/ci-image-changes.sh | \
        .github/workflows/image-smoke.yml | .github/workflows/validate-skills.yml) verdict=true; break ;;
    esac
  done <"$tmp"
  rm -f "$tmp"
  [[ "$n" -gt 0 ]] || verdict=true
  echo "$verdict"
}

out="$(changes "$@" 2>/dev/null)" || out=true
[[ "$out" == false ]] || out=true
echo "$out"
