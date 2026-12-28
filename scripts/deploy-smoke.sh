#!/usr/bin/env bash
# scripts/deploy-smoke.sh — scaffold one stack into a scratch dir, then prove it builds and runs as deployed.
#
# Usage: bash scripts/deploy-smoke.sh <nextjs|vite-react|fastapi|nestjs> [--image-only] [--require-docker] [--no-docker] [--keep]
#   Scaffolds with the same tc-copy.sh parts the scaffold skills run, installs dependencies, runs the
#   stack's own build / lint / typecheck / test, builds the template Dockerfile, runs the container and
#   checks it answers HTTP 200 (/health for the APIs, /api/health for nextjs, / for vite-react). For the
#   three Node stacks it also builds the `dev` target and checks the dev server its entrypoint starts
#   answers the same path. Then runs .claude/verify-harness.sh.
#   Prints a PASS/FAIL/SKIP row per step with the first failing line; exit 1 on any FAIL.
#   --image-only      scaffold, install and the Docker steps only (the other CI jobs prove the rest)
#   --require-docker  no Docker daemon is a failure (exit 1) instead of SKIP rows; CI passes it
#   --no-docker       skip the Docker steps (also what happens when no Docker daemon answers)
#   DEPLOY_SMOKE_CA_FILE=<pem>  for a network that re-signs TLS: the CA is passed to the build as a BuildKit secret
#                and appended to the image trust store before each `RUN apk`, in the scratch Dockerfile only
#   --keep            leave the scratch dir (printed at the end) instead of removing it
# Needs network (package registries, shadcn registry, Docker base images), git, node, pnpm (TS stacks),
# python3.14 (fastapi), docker. Run it outside a sandbox.
# Will not catch: an image that fails only on an architecture other than the runner's; a build that fails only
# for a registry behind a TLS-inspecting proxy; any runtime behaviour beyond the one HTTP answer.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COPY="$REPO_ROOT/skills/scaffold/shared/tc-copy.sh"
STACK="" DOCKER=1 KEEP=0 IMAGE_ONLY=0 REQUIRE_DOCKER=0
for a in "$@"; do
  case "$a" in
    --no-docker) DOCKER=0 ;;
    --keep) KEEP=1 ;;
    --image-only) IMAGE_ONLY=1 ;;
    --require-docker) REQUIRE_DOCKER=1 ;;
    -h | --help) sed -n '2,/^set /p' "${BASH_SOURCE[0]}" | sed '$d'; exit 0 ;;
    nextjs | vite-react | fastapi | nestjs) STACK="$a" ;;
    *) echo "deploy-smoke: unknown argument $a" >&2; exit 2 ;;
  esac
done
[[ -n "$STACK" ]] || { echo "usage: deploy-smoke.sh <nextjs|vite-react|fastapi|nestjs> [--image-only] [--require-docker] [--no-docker] [--keep]" >&2; exit 2; }
[[ $REQUIRE_DOCKER -eq 1 && $DOCKER -eq 0 ]] && { echo "deploy-smoke: --require-docker and --no-docker contradict each other" >&2; exit 2; }
# Checked before the scaffold so that a missing daemon fails in seconds.
if [[ $DOCKER -eq 1 ]] && ! docker info > /dev/null 2>&1; then
  if [[ $REQUIRE_DOCKER -eq 1 ]]; then
    echo "deploy-smoke: FAIL: no Docker daemon answers and --require-docker is set" >&2
    exit 1
  fi
  echo "deploy-smoke: no Docker daemon answers; skipping the Docker steps" >&2
  DOCKER=0
fi

W=$(mktemp -d "${TMPDIR:-/tmp}/deploy-smoke.XXXXXX") || exit 2
P="$W/proj"
LOGS="$W/logs"
mkdir -p "$P" "$LOGS"
NAME="tcsmoke-$STACK"
# unique per run, so that two runs on one daemon do not replace or remove each other's image
IMG="$NAME:smoke-$$"
DEV_IMG="$NAME:smoke-dev-$$"
CID=""
# shellcheck disable=SC2317,SC2329
cleanup() {
  [[ -n "$CID" ]] && docker rm -f "$CID" > /dev/null 2>&1
  [[ $DOCKER -eq 1 ]] && docker image rm -f "$IMG" "$DEV_IMG" > /dev/null 2>&1
  if [[ $KEEP -eq 1 ]]; then echo "kept: $W"; else rm -rf "$W"; fi
}
trap cleanup EXIT

declare -a ROWS=()
FAILED=0
row() { ROWS+=("$(printf '%-18s %-5s %s' "$1" "$2" "${3:-}")"); [[ "$2" == FAIL ]] && FAILED=1; }
# first line of a log that looks like an error, else its last non-empty line
failing_line() {
  local l
  l=$(grep -m1 -iE 'error|fail|not found|cannot|denied|refus' "$1" 2> /dev/null | cut -c1-200)
  [[ -n "$l" ]] || l=$(grep -v '^[[:space:]]*$' "$1" 2> /dev/null | tail -n 1 | cut -c1-200)
  printf '%s' "$l"
}
# The logs go with the scratch dir, so a failure prints its end here: a CI job has nothing else to diagnose from.
show_log() { echo "---- $1: end of log ----" >&2; tail -n 30 "$2" >&2; }
# step <label> <command...> — run in the project; true when it passes
step() {
  local label="$1"; shift
  local log="$LOGS/${label// /_}.log"
  echo ">> $label: $*" >&2
  if (cd "$P" && "$@") > "$log" 2>&1; then row "$label" PASS; return 0; fi
  row "$label" FAIL "$(failing_line "$log")"
  show_log "$label" "$log"
  return 1
}
skip() { row "$1" SKIP "$2"; }
part() { TC_STACK="$STACK" TC_PART="$1" TC_CI="${2:-}" bash "$COPY" "$P" > "$LOGS/part-$1.log" 2>&1 || { echo "scaffold part $1 failed:" >&2; cat "$LOGS/part-$1.log" >&2; exit 1; }; }

# ── scaffold (the tc-copy.sh parts the scaffold skills run, in their order) ──
TITLE="Smoke $STACK"
part stack
part base
(cd "$P" && git init -q && git config user.email smoke@example.com && git config user.name smoke)
case "$STACK" in
  nextjs | vite-react | nestjs) PKG="$P/package.json"; sed -i.bak "s/__TC_PROJECT_NAME__/$NAME/g" "$PKG" && rm -f "$PKG.bak" ;;
esac
[[ -f "$P/src/.env.default" ]] && cp "$P/src/.env.default" "$P/src/.env"
[[ -f "$P/.env.example" && "$STACK" == nextjs ]] && cp "$P/.env.example" "$P/.env.local"

# ── install ──
case "$STACK" in
  fastapi)
    step install bash -c '
      set -e
      python3.14 -m venv .venv && . .venv/bin/activate
      printf "%s\n" "fastapi>=0.162.5" "uvicorn[standard]" "pydantic>=2.14.3" pydantic-settings python-dotenv "python-multipart>=0.0.33" "structlog>=26.1.0" "starlette>=1.10.0" "certifi>=2026.10.23" > requirements.in
      pip install uv==0.13.7
      uv pip compile requirements.in --universal --generate-hashes -o requirements.txt
      pip install --require-hashes -r requirements.txt
      pip install -r requirements-dev.txt
      pip check' ;;
  *)
    step install pnpm install || true ;;
esac
INSTALLED=$([[ "${ROWS[0]}" == *PASS* ]] && echo 1 || echo 0)
if [[ "$STACK" == nextjs || "$STACK" == vite-react ]] && [[ $INSTALLED -eq 1 ]]; then
  if [[ "$STACK" == nextjs ]]; then UI="button card dialog field form input label select separator sonner tabs textarea"
  else UI="accordion avatar button button-group card checkbox dialog dropdown-menu field form input input-group label select separator skeleton sonner tabs textarea"; fi
  # shellcheck disable=SC2086
  step "shadcn add" npx --yes shadcn@latest add $UI || INSTALLED=0
fi

# ── build / lint / typecheck / test ──
if [[ $IMAGE_ONLY -eq 1 ]]; then
  # The image build formats nothing and lints nothing, so only what changes the files it copies runs here.
  case "$STACK" in
    fastapi) ;;
    *) [[ $INSTALLED -eq 1 ]] && (cd "$P" && pnpm format) > "$LOGS/format.log" 2>&1 ;;
  esac
  for s in build lint typecheck test; do skip "$s" "--image-only"; done
elif [[ $INSTALLED -eq 1 ]]; then
  case "$STACK" in
    fastapi)
      V=". .venv/bin/activate"
      bash -c "cd '$P' && $V && ruff format src/" > "$LOGS/format.log" 2>&1
      step build bash -c "$V && python -c 'import sys; sys.path.insert(0, \"src\"); import app'" || true
      step lint bash -c "$V && ruff check src/ && ruff format --check src/" || true
      step typecheck bash -c "$V && python -m pyright src/" || true
      step test bash -c "$V && python -m pytest test/ -v" || true ;;
    *)
      (cd "$P" && pnpm format) > "$LOGS/format.log" 2>&1
      step build pnpm build || true
      if [[ "$STACK" == nestjs ]]; then step lint pnpm exec eslint "{src,test}/**/*.ts" || true; else step lint pnpm exec eslint . || true; fi
      step typecheck pnpm exec tsc --noEmit || true
      step test pnpm test || true
      [[ "$STACK" == nestjs ]] && { step "test e2e" pnpm test:e2e || true; } ;;
  esac
else
  for s in build lint typecheck test; do skip "$s" "install failed"; done
fi

# ── harness: the rest of the scaffold parts, then verify-harness ──
part agents
if [[ -f "$P/AGENTS.md" ]]; then sed -i.bak "s/__TC_PROJECT_TITLE__/$TITLE/g" "$P/AGENTS.md" && rm -f "$P/AGENTS.md.bak"; fi
part settings
part late
if [[ -f "$P/docs/CONSTITUTION.md" ]]; then sed -i.bak "s/__TC_PROJECT_TITLE__/$TITLE/g" "$P/docs/CONSTITUTION.md" && rm -f "$P/docs/CONSTITUTION.md.bak"; fi
part ci github
part manifest

# ── docker ──
# serve <row label> <image> <port in the container> <path> <seconds> — run the image as a user would and pass
# only on HTTP 200 from the host. The daemon picks a free loopback port, so no other service can answer for it.
serve() {
  local label="$1" image="$2" port_in="$3" path="$4" tries="$5" log="$LOGS/${1// /_}.log" addr="" code=000
  if ! CID=$(docker run -d -p "127.0.0.1::$port_in" "$image" 2> "$log") || [[ -z "$CID" ]]; then
    row "$label" FAIL "$(failing_line "$log")"
    show_log "$label" "$log"
  else
    addr=$(docker port "$CID" "$port_in/tcp" 2> "$log" | head -n 1)
    if [[ -z "$addr" ]]; then
      docker logs "$CID" >> "$log" 2>&1
      row "$label" FAIL "no published port; $(failing_line "$log")"
      show_log "$label" "$log"
    else
      for _ in $(seq 1 "$tries"); do
        code=$(curl -s --noproxy '*' --max-time 10 -o "$LOGS/http.body" -w '%{http_code}' "http://$addr$path" 2> /dev/null)
        [[ "$code" == 200 ]] && break
        [[ "$(docker inspect -f '{{.State.Running}}' "$CID" 2> /dev/null)" == true ]] || break
        sleep 1
      done
      if [[ "$code" == 200 ]]; then
        row "$label" PASS "GET $path -> 200"
      else
        docker logs "$CID" > "$log" 2>&1
        row "$label" FAIL "GET $path -> ${code:-000}; $(failing_line "$log")"
        show_log "$label" "$log"
      fi
    fi
  fi
  [[ -n "$CID" ]] && docker rm -f "$CID" > /dev/null 2>&1
  CID=""
}

if [[ $DOCKER -eq 1 ]]; then
  PORT_IN=3000 PATH_OK=/
  case "$STACK" in
    fastapi) PORT_IN=8000 PATH_OK=/health ;;
    nestjs) PATH_OK=/health ;;
    nextjs) PATH_OK=/api/health ;;
  esac
  BUILD_ARGS=()
  if [[ -n "${DEPLOY_SMOKE_CA_FILE:-}" ]]; then
    # Every `RUN apk` gets the CA first: appended to the bundle (needed before ca-certificates is installed) and
    # copied where update-ca-certificates re-reads it (so the trigger from `apk add ca-certificates` keeps it).
    # A later `&& apk upgrade` continuation line in the same RUN re-appends it as a fallback.
    ca=/run/secrets/ca
    setup="mkdir -p /usr/local/share/ca-certificates \&\& cp $ca /usr/local/share/ca-certificates/smoke-ca.crt \&\& cat $ca >> /etc/ssl/certs/ca-certificates.crt \&\& "
    sed -i.bak -E \
      -e "s#^RUN apk#RUN --mount=type=secret,id=ca ${setup}apk#" \
      -e "/^RUN /!s#&& apk upgrade#\&\& cat $ca >> /etc/ssl/certs/ca-certificates.crt \&\& apk upgrade#" \
      "$P/Dockerfile" && rm -f "$P/Dockerfile.bak"
    BUILD_ARGS=(--secret "id=ca,src=$DEPLOY_SMOKE_CA_FILE")
  fi
  if step "docker build" docker build ${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"} -t "$IMG" .; then
    serve "container http" "$IMG" "$PORT_IN" "$PATH_OK" 30
  else
    skip "container http" "docker build failed"
  fi
  if [[ "$STACK" != fastapi ]]; then
    if step "docker build dev" docker build ${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"} --target dev -t "$DEV_IMG" .; then
      # a first request compiles the app on demand, which is slower than serving a built one
      serve "dev http" "$DEV_IMG" "$PORT_IN" "$PATH_OK" 90
    else
      skip "dev http" "docker build dev failed"
    fi
  fi
else
  skip "docker build" "docker unavailable or --no-docker"
  skip "container http" "docker unavailable or --no-docker"
  if [[ "$STACK" != fastapi ]]; then
    skip "docker build dev" "docker unavailable or --no-docker"
    skip "dev http" "docker unavailable or --no-docker"
  fi
fi

if [[ $IMAGE_ONLY -eq 1 ]]; then
  skip verify-harness "--image-only"
else
  step verify-harness bash .claude/verify-harness.sh || true
fi

echo
echo "== $STACK =="
printf '%s\n' "${ROWS[@]}"
if [[ $FAILED -ne 0 ]]; then
  echo "logs: $W/logs (rerun with --keep to retain)"
  exit 1
fi
exit 0
