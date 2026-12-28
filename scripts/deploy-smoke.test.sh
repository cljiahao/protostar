#!/usr/bin/env bash
# scripts/deploy-smoke.test.sh — tests for the pass/fail logic of scripts/deploy-smoke.sh, for
# scripts/ci-image-changes.sh and for the image-smoke wiring of validate-skills.yml.
# The smoke runs use the real scaffold copy and stubbed docker, pnpm, npx, curl and sleep, so they need no
# daemon and no network. That the images really build and answer is what the image-smoke jobs prove.
# Usage: bash scripts/deploy-smoke.test.sh   (needs git, jq and python3 with PyYAML)
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SMOKE="$ROOT/scripts/deploy-smoke.sh"
CLS="$ROOT/scripts/ci-image-changes.sh"
WF="$ROOT/.github/workflows/validate-skills.yml"
IWF="$ROOT/.github/workflows/image-smoke.yml"
T=$(mktemp -d "${TMPDIR:-/tmp}/deploy-smoke-test.XXXXXX") || exit 1
trap 'rm -rf "${T:?}"' EXIT
PASS=0
FAIL=0
# shellcheck source=scripts/assert-lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/assert-lib.sh" || { echo "deploy-smoke.test.sh: scripts/assert-lib.sh missing or incomplete" >&2; exit 2; }
declare -F check >/dev/null || { echo "deploy-smoke.test.sh: scripts/assert-lib.sh missing or incomplete" >&2; exit 2; }

mkdir -p "$T/bin" "$T/state"
cat > "$T/bin/docker" <<'STUB'
#!/usr/bin/env bash
# The container id is the kind of image run: prod or dev.
echo "$*" >> "$STUB_LOG"
case "$1" in
  info) [[ -z "${STUB_NO_DOCKER:-}" ]] ;;
  build)
    if [[ "$*" == *"--target dev"* ]]; then kind=DEV; else kind=PROD; fi
    v="STUB_${kind}_BUILD_FAIL"
    [[ -z "${!v:-}" ]] || { echo "ERROR: failed to solve: stub $kind build"; exit 1; } ;;
  run)
    image="${*: -1}"
    if [[ "$image" == *smoke-dev-* ]]; then kind=dev; else kind=prod; fi
    echo "$kind"
    v="STUB_RUN_FAIL"
    [[ "${!v:-}" != "$kind" ]] || { echo "Error: stub cannot start $kind" >&2; exit 125; } ;;
  port) if [[ "$2" == dev ]]; then echo 127.0.0.1:2222; else echo 127.0.0.1:1111; fi ;;
  inspect) if [[ "${STUB_EXITED:-}" == "${*: -1}" ]]; then echo false; else echo true; fi ;;
  logs) if [[ "${STUB_EXITED:-}" == "$2" ]]; then echo "./docker-entrypoint.sh: line 9: stubtool: not found"; else echo "listening"; fi ;;
esac
STUB
cat > "$T/bin/curl" <<'STUB'
#!/usr/bin/env bash
url="${*: -1}"
echo "curl $url" >> "$STUB_LOG"
case "$url" in
  *:2222/*) kind=dev code="${STUB_DEV_CODE:-200}" ;;
  *) kind=prod code="${STUB_PROD_CODE:-200}" ;;
esac
[[ "${STUB_EXITED:-}" != "$kind" ]] || code=000
printf '%s' "$code"
STUB
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/pnpm"
cp "$T/bin/pnpm" "$T/bin/npx"
cp "$T/bin/pnpm" "$T/bin/sleep"
chmod +x "$T/bin/"*

# smoke <env assignments...> -- <deploy-smoke args...> — sets OUT and RC.
smoke() {
  local -a envs=()
  while [[ "$1" != -- ]]; do envs+=("$1"); shift; done
  shift
  : > "$T/state/docker.log"
  OUT=$(env ${envs[@]+"${envs[@]}"} STUB_LOG="$T/state/docker.log" PATH="$T/bin:$PATH" DEPLOY_SMOKE_CA_FILE= TMPDIR="$T" bash "$SMOKE" "$@" 2>&1)
  RC=$?
}
# verdict <row label> — PASS, FAIL or SKIP of that row, empty when there is no such row.
verdict() { printf '%s\n' "$OUT" | awk -v l="$1" 'index($0, l "  ") == 1 { print substr($0, 20, 4); exit }' | tr -d ' '; }
logged() { grep -c -- "$1" "$T/state/docker.log"; }

# ── control: everything healthy ──
for stack in nestjs vite-react; do
  smoke -- "$stack" --image-only --require-docker
  check 0 "$RC" "control $stack: exit 0"
  check "PASS PASS PASS PASS" "$(verdict 'docker build') $(verdict 'container http') $(verdict 'docker build dev') $(verdict 'dev http')" "control $stack: both images build and answer"
  check "SKIP SKIP" "$(verdict test) $(verdict verify-harness)" "control $stack: --image-only skips what other jobs prove"
  check 1 "$(logged '^build .*--target dev ')" "control $stack: the dev target is built"
  check 2 "$(logged '^rm -f ')" "control $stack: both containers are removed"
  check 1 "$(logged '^image rm -f ')" "control $stack: the images are removed"
done
smoke -- vite-react --image-only
check 1 "$(logged 'curl http://127.0.0.1:2222/$')" "vite-react: the dev server is asked for /"

# ── no Docker daemon ──
smoke STUB_NO_DOCKER=1 -- nestjs --image-only --require-docker
check 1 "$RC" "no daemon with --require-docker: exit 1"
check 1 "$(printf '%s\n' "$OUT" | grep -c 'FAIL: no Docker daemon answers')" "no daemon with --require-docker: says why"
check 0 "$(logged '^build ')" "no daemon with --require-docker: nothing is built"
smoke STUB_NO_DOCKER=1 -- nestjs --image-only
check 0 "$RC" "no daemon without the flag: exit 0"
check "SKIP SKIP SKIP SKIP" "$(verdict 'docker build') $(verdict 'container http') $(verdict 'docker build dev') $(verdict 'dev http')" "no daemon without the flag: SKIP rows"
smoke -- nestjs --require-docker --no-docker
check 2 "$RC" "--require-docker with --no-docker is refused"

# ── a container that exits or answers badly ──
smoke STUB_EXITED=prod -- nestjs --image-only --require-docker
check 1 "$RC" "production container exits: exit 1"
check "FAIL PASS" "$(verdict 'container http') $(verdict 'dev http')" "production container exits: only its row fails"
smoke STUB_PROD_CODE=500 -- nestjs --image-only --require-docker
check 1 "$RC" "production answers 500: exit 1"
check FAIL "$(verdict 'container http')" "production answers 500: red"
smoke STUB_DEV_CODE=404 -- nestjs --image-only --require-docker
check 1 "$RC" "dev answers 404: exit 1"
check "PASS FAIL" "$(verdict 'container http') $(verdict 'dev http')" "dev answers 404: only its row fails"
smoke STUB_RUN_FAIL=prod -- nestjs --image-only --require-docker
check 1 "$RC" "docker run fails after printing an id: exit 1"
check FAIL "$(verdict 'container http')" "docker run fails after printing an id: red"

# ── a dev entrypoint that calls a missing binary ──
smoke STUB_EXITED=dev -- nestjs --image-only --require-docker
check 1 "$RC" "dev entrypoint misses a binary: exit 1"
check "PASS FAIL" "$(verdict 'container http') $(verdict 'dev http')" "dev entrypoint misses a binary: only the dev row fails"
check 1 "$(printf '%s\n' "$OUT" | grep -c '^dev http .*stubtool: not found')" "dev entrypoint misses a binary: the row names it"
check 1 "$(printf '%s\n' "$OUT" | grep -c '^---- dev http: end of log ----$')" "dev entrypoint misses a binary: the container log is printed"

# ── a build that fails ──
smoke STUB_PROD_BUILD_FAIL=1 -- nestjs --image-only --require-docker
check 1 "$RC" "production build fails: exit 1"
check "FAIL SKIP PASS" "$(verdict 'docker build') $(verdict 'container http') $(verdict 'docker build dev')" "production build fails: red at docker build, dev still tried"
check 1 "$(printf '%s\n' "$OUT" | grep -c '^ERROR: failed to solve: stub PROD build$')" "production build fails: the build log is printed"
smoke STUB_DEV_BUILD_FAIL=1 -- nestjs --image-only --require-docker
check 1 "$RC" "dev build fails: exit 1"
check "FAIL SKIP" "$(verdict 'docker build dev') $(verdict 'dev http')" "dev build fails: red at docker build dev"

# ── which changes run the image jobs ──
G() { git -C "$R" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false "$@" > /dev/null 2>&1; }
# images <name> <path> — the verdict for a pull request whose one commit adds <path>.
images() {
  R="$T/$1"; mkdir -p "$R"; git -C "$R" init -q . 2> /dev/null
  echo a > "$R/README.md"; G add -A; G commit -q -m base
  BASE=$(git -C "$R" rev-parse HEAD)
  mkdir -p "$R/$(dirname "$2")"; echo b >> "$R/$2"; G add -A; G commit -q -m head
  HEAD_SHA=$(git -C "$R" rev-parse HEAD)
  (cd "$R" && bash "$CLS" pull_request "$BASE" "$HEAD_SHA")
}
check false "$(images d1 README.md)" "documentation only: image jobs skipped"
check false "$(images d2 docs/a.md)" "docs/ only: image jobs skipped"
check false "$(images d3 scripts/other.sh)" "another script: image jobs skipped"
n=0
for p in skills/scaffold/nestjs/template/Dockerfile skills/scaffold/shared/versions.txt scripts/deploy-smoke.sh scripts/ci-image-changes.sh .github/workflows/image-smoke.yml .github/workflows/validate-skills.yml; do
  n=$((n + 1))
  check true "$(images "r$n" "$p")" "$p runs the image jobs"
done
check true "$(cd "$T/d1" && bash "$CLS" push "$(git rev-parse HEAD~1)" "$(git rev-parse HEAD)")" "a push runs them"
check true "$(cd "$T/d1" && bash "$CLS" pull_request '' '')" "missing SHAs run them"
check true "$(cd "$T/d1" && bash "$CLS" pull_request "$(git rev-parse HEAD)" "$(git rev-parse HEAD)")" "an empty diff runs them"
check true "$(cd "$T/d1" && bash "$CLS" pull_request 0000000000000000000000000000000000000000 "$(git rev-parse HEAD)")" "an unreadable diff runs them"

# ── all-checks: run its real script against crafted job results ──
# yq_ <workflow> <python expression over doc>
yq_() { python3 -c 'import sys, yaml; doc = yaml.safe_load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$1" "$2"; }
yq_ "$WF" '"\n".join(s["run"] for s in doc["jobs"]["all-checks"]["steps"] if "run" in s)' > "$T/allchecks.sh"
mkdir -p "$T/ac/scripts" "$T/ac/.github/workflows"
cp "$ROOT/scripts/workflow-job-ids.sh" "$T/ac/scripts/"
cp "$WF" "$T/ac/.github/workflows/"
# ac <event> <mode> <images> <image-smoke result> — every other job succeeds; prints the exit status.
ac() {
  local needs
  needs=$(bash "$ROOT/scripts/workflow-job-ids.sh" "$WF" | grep -vx all-checks | jq -R . | jq -s --arg m "$2" --arg i "$3" --arg r "$4" --arg ev "$1" '
    map({key: ., value: {result: "success", outputs: {}}}) | from_entries
    | .changes.outputs = {mode: $m, images: $i}
    | .["image-smoke"].result = $r
    | if $ev == "push" then .["frozen-gates"].result = "skipped" else . end')
  (cd "$T/ac" && NEEDS="$needs" EVENT="$1" bash "$T/allchecks.sh" > /dev/null 2>&1)
  echo $?
}
check 0 "$(ac pull_request full true success)" "all-checks: image jobs green passes"
check 1 "$(ac pull_request full true failure)" "all-checks: a red image job fails"
check 1 "$(ac pull_request full true skipped)" "all-checks: image jobs skipped although an image can be affected fails"
check 0 "$(ac pull_request docs-only false skipped)" "all-checks: documentation only, image jobs skipped, passes"
check 0 "$(ac pull_request full false skipped)" "all-checks: a change that affects no image passes"
check 1 "$(ac pull_request full '' skipped)" "all-checks: no images verdict fails a skip"
check 1 "$(ac pull_request full false failure)" "all-checks: a failed image job fails even when not required"
check 1 "$(ac pull_request full false cancelled)" "all-checks: a cancelled image job fails"
check 1 "$(ac push full false skipped)" "all-checks: a push may not skip the image jobs"

# ── workflow shape ──
check "needs.changes.outputs.images != 'false'" "$(yq_ "$WF" 'doc["jobs"]["image-smoke"]["if"]')" "the call job skips only on an explicit false"
check ./.github/workflows/image-smoke.yml "$(yq_ "$WF" 'doc["jobs"]["image-smoke"]["uses"]')" "the call job calls image-smoke.yml"
check "['nextjs', 'vite-react', 'nestjs', 'fastapi']" "$(yq_ "$IWF" 'doc["jobs"]["image"]["strategy"]["matrix"]["stack"]')" "one job per stack"
check True "$(yq_ "$IWF" '"schedule" in doc[True] and "workflow_call" in doc[True]')" "runs when called and on a schedule"
# shellcheck disable=SC2016 # reason: the literal $STACK is what the workflow must hold
check 1 "$(yq_ "$IWF" 'sum(s.get("run") == "bash scripts/deploy-smoke.sh \"$STACK\" --image-only --require-docker" for s in doc["jobs"]["image"]["steps"])')" "CI requires Docker"

echo "deploy-smoke.test.sh: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
