#!/usr/bin/env bash
# scripts/preflight.test.sh — tests for scripts/preflight.sh, on scratch copies built with stub check scripts.
# Usage: bash scripts/preflight.test.sh
set -uo pipefail
export LC_ALL=C

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PREFLIGHT="${PREFLIGHT_UNDER_TEST:-$REPO_ROOT/scripts/preflight.sh}"
T=$(mktemp -d "${TMPDIR:-/tmp}/preflight-test.XXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT

PASS=0
FAIL=0
check() { # check <want> <got> <description>
  if [[ "$1" == "$2" ]]; then
    PASS=$((PASS + 1))
    echo "  pass: $3"
  else
    FAIL=$((FAIL + 1))
    echo "  FAIL: $3 — expected [$1], got [$2]"
  fi
}

PIN=$(sed -n 's/^version=//p' "$REPO_ROOT/scripts/shellcheck-version.txt")
AL_PIN=$(sed -n 's/^version=//p' "$REPO_ROOT/scripts/actionlint-version.txt")
STUBS="lint-skills.sh check-versions.sh validate-manifest.sh check-fences.py check-fences.test.sh workflow-job-ids.test.sh run-gates.sh check-tests-wired.sh check-template-comments.sh check-golden.sh changelog-check.sh"

# stub_sc <path> <the line `--version` prints>: a stub shellcheck that prints that line for --version and logs any other run.
# shellcheck disable=SC2016 # the stub's own $1 must stay literal in the file it writes
stub_sc() { printf '#!/usr/bin/env bash\nif [ "$1" = "--version" ]; then echo "%s"; exit 0; fi\necho shellcheck >> ran.log\nexit 0\n' "$2" > "$1" && chmod +x "$1"; }

# stub_al <path> <the line `--version` prints>: a stub actionlint, the same shape as stub_sc.
# shellcheck disable=SC2016 # the stub's own $1 must stay literal in the file it writes
stub_al() { printf '#!/usr/bin/env bash\nif [ "$1" = "--version" ]; then echo "%s"; exit 0; fi\necho actionlint >> ran.log\necho "$*" >> al.args\nexit 0\n' "$2" > "$1" && chmod +x "$1"; }

# mk_scratch <name>: a git repo with stub check scripts, a stub shellcheck, the script under test and the real
# process-rule-checks.sh, committed on main. Every stub logs its name to ran.log and exits 0.
mk_scratch() {
  local d="$T/$1" s
  mkdir -p "$d/scripts" "$d/bin"
  for s in $STUBS; do
    case "$s" in
      *.py) printf 'import sys\nopen("ran.log", "a").write("%s\\n")\nsys.exit(0)\n' "$s" > "$d/scripts/$s" ;;
      run-gates.sh)
        cat > "$d/scripts/$s" <<'STUB'
#!/usr/bin/env bash
echo run-gates >> ran.log
if [ "$1" = "--list" ]; then echo gate-one; fi
exit 0
STUB
        ;;
      *) printf '#!/usr/bin/env bash\necho %s >> ran.log\nexit 0\n' "$s" > "$d/scripts/$s" ;;
    esac
  done
  # the stub reports the pinned version (read from the real version file), as a correct local install does
  stub_sc "$d/bin/shellcheck" "version: $PIN"
  chmod +x "$d/bin/shellcheck"
  stub_al "$d/bin/actionlint" "$AL_PIN"
  printf '#!/usr/bin/env bash\necho claude >> ran.log\necho "$*" >> claude.args\nexit 0\n' > "$d/bin/claude"
  chmod +x "$d/bin/claude"
  # files the new shellcheck steps expect (the stub shellcheck accepts anything)
  for s in skills/scaffold/shared/tc-copy.sh skills/migrate/general/quality-baseline.sh skills/migrate/general/harness-live.sh skills/migrate/general/harness-refresh.sh skills/migrate/general/harness-merge.sh skills/review/review/review-scope.sh skills/cleanup/remove-example/remove-example.sh; do
    mkdir -p "$d/$(dirname "$s")"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$d/$s"
    chmod +x "$d/$s"
  done
  cp "$PREFLIGHT" "$d/scripts/preflight.sh"
  cp "$REPO_ROOT/scripts/install-shellcheck.sh" "$REPO_ROOT/scripts/shellcheck-version.txt" "$REPO_ROOT/scripts/install-actionlint.sh" "$REPO_ROOT/scripts/actionlint-version.txt" "$d/scripts/"
  cp "$REPO_ROOT/scripts/process-rule-checks.sh" "$d/scripts/process-rule-checks.sh"
  (
    cd "$d" || exit 1
    git init -q -b main . && git config user.email t@example.com && git config user.name t
    git add -A && git commit -q -m base
  ) > /dev/null 2>&1
  echo "$d"
}

# run_in <dir> <args...>: run the scratch copy; sets OUT and RC.
run_in() {
  local d="$1"
  shift
  OUT=$(cd "$d" && PATH="$d/bin:$PATH" bash scripts/preflight.sh "$@" 2>&1)
  RC=$?
}
count_lines() { printf '%s\n' "$OUT" | grep -c "$1"; }

echo "case 1: all stubs pass"
d=$(mk_scratch c1)
run_in "$d"
check 0 "$RC" "exit 0"
check 17 "$(count_lines '^ok ')" "seventeen ok lines"
check 0 "$(count_lines '^FAIL')" "no FAIL line"

echo "case 2: one failing stub, later checks still run"
d=$(mk_scratch c2)
cat > "$d/scripts/check-fences.test.sh" <<'STUB'
#!/usr/bin/env bash
echo check-fences.test.sh >> ran.log
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18; do echo "line $i"; done
exit 1
STUB
run_in "$d"
check 1 "$RC" "exit 1"
check 1 "$(count_lines '^FAIL.*check-fences.test.sh')" "FAIL line for the stub"
check 16 "$(count_lines '^ok ')" "other sixteen are ok"
check yes "$(grep -q '^check-golden.sh$' "$d/ran.log" && echo yes || echo no)" "the last check still ran"
check 15 "$(count_lines '^       | line')" "failed output cut to the last 15 lines"
check 0 "$(count_lines '| line 1$')" "oldest lines dropped"

echo "case 3: a missing check script is a FAIL"
d=$(mk_scratch c3)
rm "$d/scripts/check-golden.sh"
run_in "$d"
check 1 "$RC" "exit 1"
check 1 "$(count_lines '^FAIL.*check-golden.sh')" "FAIL line for the missing script"
check 16 "$(count_lines '^ok ')" "the other sixteen ran"

echo "case 3b: a missing program is a FAIL"
d=$(mk_scratch c3b)
mkdir -p "$d/tools"
for t in bash git sed tail env python3 grep awk cat dirname mktemp rm tr find xargs; do
  ln -s "$(command -v "$t")" "$d/tools/$t"
done
OUT=$(cd "$d" && PATH="$d/tools" "$d/tools/bash" scripts/preflight.sh 2>&1)
RC=$?
check 1 "$RC" "exit 1"
check 5 "$(count_lines '^FAIL.*shellcheck')" "FAIL line for the version check, each of the three shellcheck checks and the actionlint check when shellcheck is not installed"
check 11 "$(count_lines '^ok ')" "the other eleven ran"
check 1 "$(count_lines '^SKIP .*claude plugin validate . --strict (claude is not installed')" "claude not installed: a SKIP line says so"

echo "case 4: unknown argument is exit 2"
d=$(mk_scratch c4)
run_in "$d" --skip-all
check 2 "$RC" "exit 2"
check 0 "$(count_lines '^ok ')" "nothing ran"
run_in "$d" --body
check 2 "$RC" "--body without a file is exit 2"

echo "case 5: skip-style environment variables change nothing"
d=$(mk_scratch c5)
printf '#!/usr/bin/env bash\nexit 1\n' > "$d/scripts/check-golden.sh"
OUT=$(cd "$d" && PATH="$d/bin:$PATH" SKIP_PREFLIGHT=1 PREFLIGHT_SKIP=1 SKIP=check-golden.sh PREFLIGHT_CHECKS=lint-skills.sh CI=true bash scripts/preflight.sh 2>&1)
RC=$?
check 1 "$RC" "exit 1 with skip variables set"
check 1 "$(count_lines '^FAIL.*check-golden.sh')" "the failing check still fails"
check 16 "$(count_lines '^ok ')" "all other checks still ran"

echo "case 6: --body with a gate-path diff"
d=$(mk_scratch c6)
(
  cd "$d" || exit 1
  git checkout -q -b topic
  echo '# change' >> scripts/check-golden.sh
  git commit -qam change
) > /dev/null 2>&1
good="$T/good.md"
printf '## Summary\nx\n\n## Threat model\nAn agent shortens the list in its own change.\n\n## Allow-list design\nThe list is a literal in the script.\n\n## Probe list\nRemove one check and the test fails.\n' > "$good"
run_in "$d" --body "$good" --changed main
check 0 "$RC" "all three headings: exit 0"
check 1 "$(count_lines '^ok .*PR body')" "body line is ok"
bad="$T/bad.md"
printf '## Summary\nx\n\n## Threat model\nAn agent shortens the list in its own change.\n\n## Allow-list design\nThe list is a literal in the script.\n' > "$bad"
run_in "$d" --body "$bad" --changed main
check 1 "$RC" "missing Probe list: exit 1"
check 1 "$(count_lines '^FAIL.*PR body')" "FAIL line for the body"
check 1 "$(count_lines 'Probe list')" "the output names the missing heading"
check 17 "$(count_lines '^ok ')" "the seventeen checks still ran"
check 1 "$(count_lines '^  gate-one')" "--changed printed the affected gates"
check 1 "$(count_lines '^Affected gates (run those that finish in under 5 minutes; CI runs all)$')" "affected gates title"
run_in "$d" --body "$T/nope.md"
check 2 "$RC" "unreadable body file: exit 2"

echo "case 6b: the local shellcheck is not the pinned version"
d=$(mk_scratch c6b)
stub_sc "$d/bin/shellcheck" "version: 0.9.0"
run_in "$d"
check 1 "$RC" "a stub 0.9.0 shellcheck: exit 1"
check 2 "$(count_lines '^FAIL.*install-shellcheck.sh --check')" "FAIL line for the version check and for the actionlint check that repeats it"
check 2 "$(count_lines "local shellcheck is 0.9.0 but the repo pins $PIN")" "the message names both versions"
check 2 "$(count_lines 'install-shellcheck.sh --install')" "the message says how to install the pinned version"
check 15 "$(count_lines '^ok ')" "the other fifteen checks still ran"
stub_sc "$d/bin/shellcheck" "garbage"
run_in "$d"
check 1 "$RC" "a shellcheck that prints no version: exit 1"
check 2 "$(count_lines 'unknown version')" "the message says the version is unknown"

echo "case 6c: actionlint is missing, or is not the pinned version"
d=$(mk_scratch c6c)
rm "$d/bin/actionlint"
mkdir -p "$d/tools"
for t in bash git sed tail env python3 grep awk cat dirname mktemp rm tr find xargs uname; do
  ln -sf "$(command -v "$t")" "$d/tools/$t"
done
ln -sf "$d/bin/shellcheck" "$d/tools/shellcheck"
OUT=$(cd "$d" && PATH="$d/tools" "$d/tools/bash" scripts/preflight.sh 2>&1)
RC=$?
check 1 "$RC" "no actionlint: exit 1"
check 1 "$(count_lines '^FAIL.*install-actionlint.sh --check')" "FAIL line for the actionlint check"
check 1 "$(count_lines 'actionlint is not installed; the repo pins')" "the message says actionlint is not installed"
check 1 "$(count_lines 'install-actionlint.sh --install')" "the message says how to install the pinned version"
check 15 "$(count_lines '^ok ')" "the other fifteen ran"
check 1 "$(count_lines '^SKIP ')" "and the claude check skipped"
d=$(mk_scratch c6d)
stub_al "$d/bin/actionlint" "1.7.11"
run_in "$d"
check 1 "$RC" "actionlint 1.7.11 on PATH: exit 1"
check 1 "$(count_lines "local actionlint is 1.7.11 but the repo pins $AL_PIN")" "the message names both versions"
check 0 "$(grep -c '^actionlint$' "$d/ran.log" 2> /dev/null)" "the wrong-version actionlint was never asked to lint"

echo "case 6e: an actionlint finding fails preflight and shows the finding"
d=$(mk_scratch c6e)
# shellcheck disable=SC2016 # the stub's own $1 must stay literal in the file it writes
printf '#!/usr/bin/env bash\nif [ "$1" = "--version" ]; then echo "%s"; exit 0; fi\necho actionlint >> ran.log\necho ".github/workflows/x.yml:3:1: STUB-FINDING [syntax-check]"\nexit 1\n' "$AL_PIN" > "$d/bin/actionlint"
chmod +x "$d/bin/actionlint"
run_in "$d"
check 1 "$RC" "actionlint exits 1: preflight exits 1"
check 1 "$(count_lines '^FAIL.*actionlint')" "FAIL line for the actionlint check"
check 1 "$(count_lines 'STUB-FINDING')" "the finding is shown"

echo "case 6f: actionlint gets both .yml and .yaml workflows, and one kind alone is enough"
d=$(mk_scratch c6f)
mkdir -p "$d/.github/workflows"
: > "$d/.github/workflows/a.yml"
: > "$d/.github/workflows/b.yaml"
run_in "$d"
check 0 "$RC" "exit 0"
check 1 "$(grep -c 'workflows/a.yml' "$d/al.args")" "the .yml workflow is passed"
check 1 "$(grep -c 'workflows/b.yaml' "$d/al.args")" "the .yaml workflow is passed"
d=$(mk_scratch c6g)
mkdir -p "$d/.github/workflows"
: > "$d/.github/workflows/only.yaml"
run_in "$d"
check 0 "$RC" "only a .yaml workflow: exit 0"
check 1 "$(grep -c 'workflows/only.yaml' "$d/al.args")" "the .yaml workflow is passed"
check 0 "$(grep -c '\*' "$d/al.args")" "no unexpanded glob is passed"

# mk_real <name>: a scratch copy where the two checks below are the real scripts, over a minimal clean tree.
mk_real() {
  local d
  d=$(mk_scratch "$1")
  cp "$REPO_ROOT/scripts/check-versions.sh" "$REPO_ROOT/scripts/check-versions.py" "$REPO_ROOT/scripts/validate-manifest.sh" "$d/scripts/"
  mkdir -p "$d/skills/scaffold/shared" "$d/skills/demo" "$d/.claude-plugin"
  printf 'node major 24\nnode min 24.0\npython minor 3.14\npnpm 10.0.0\nnpm next ^16.0.0\n' > "$d/skills/scaffold/shared/versions.txt"
  printf 'Built on Next.js 16.\n' > "$d/README.md"
  printf -- '---\nname: demo\ndescription: demo\n---\n' > "$d/skills/demo/SKILL.md"
  printf '{"name":"demo","version":"1.0.0","description":"d","author":{"name":"a"},"skills":"./skills/","homepage":"h","repository":"r","license":"MIT","keywords":["k"],"displayName":"Demo"}\n' > "$d/.claude-plugin/plugin.json"
  printf '{"name":"demo","description":"d","owner":{"name":"a"},"plugins":[{"name":"demo","description":"d","source":"./","category":"c"}]}\n' > "$d/.claude-plugin/marketplace.json"
  echo "$d"
}

echo "case 8: a clean tree passes the real version and manifest checks"
d=$(mk_real c8)
run_in "$d"
check 0 "$RC" "exit 0"
check 17 "$(count_lines '^ok ')" "seventeen ok lines"

echo "case 8b: a version in prose newer than its pin"
d=$(mk_real c8b)
printf 'Built on Next.js 99.\n' > "$d/README.md"
run_in "$d"
check 1 "$RC" "exit 1"
check 1 "$(count_lines '^FAIL.*check-versions.sh$')" "FAIL line names the version check"
check 1 "$(count_lines 'prose says Next.js 99')" "the finding is shown"
check 16 "$(count_lines '^ok ')" "the other sixteen ran"

echo "case 8c: a doc-sync fault that fails only under strict mode"
d=$(mk_real c8c)
printf 'New in v2.0 of this tool.\n' > "$d/CONTRIBUTING.md"
OUT=$(cd "$d" && PATH="$d/bin:$PATH" STRICT_DOC_SYNC=0 bash scripts/preflight.sh 2>&1)
RC=$?
check 1 "$RC" "exit 1, even with STRICT_DOC_SYNC=0 in the environment"
check 1 "$(count_lines '^FAIL.*validate-manifest.sh')" "FAIL line names the manifest check"
check 16 "$(count_lines '^ok ')" "the other sixteen ran"

echo "case 8d: the strict plugin validation refuses any non-zero exit"
d=$(mk_scratch c8d)
for rc in 1 2 137; do
  printf '#!/usr/bin/env bash\necho STUB-WARNING\nexit %s\n' "$rc" > "$d/bin/claude"
  run_in "$d"
  check 1 "$RC" "claude exits $rc: preflight exits 1"
  check 1 "$(count_lines '^FAIL.*claude plugin validate . --strict$')" "claude exits $rc: FAIL line names the command"
done
check 1 "$(count_lines 'STUB-WARNING')" "the output is shown"
d=$(mk_scratch c8e)
run_in "$d"
check "plugin validate . --strict" "$(cat "$d/claude.args")" "claude gets exactly: plugin validate . --strict"
d=$(mk_scratch c8f)
rm "$d/bin/claude" && mkdir -p "$d/tools"
for t in bash git sed tail env python3 grep awk cat dirname mktemp rm tr find xargs uname; do
  ln -s "$(command -v "$t")" "$d/tools/$t"
done
ln -s "$d/bin/shellcheck" "$d/tools/shellcheck"
ln -s "$d/bin/actionlint" "$d/tools/actionlint"
OUT=$(cd "$d" && PATH="$d/tools" "$d/tools/bash" scripts/preflight.sh 2>&1)
RC=$?
check 0 "$RC" "no claude and all else ok: exit 0"
check 1 "$(count_lines '^preflight: 16 of 17 checks ok, 1 SKIPPED (not a full pass)$')" "the last line counts the skip"

echo "case 8g: every SKILL.md needs a closed frontmatter block; utilities have exactly three keys"
util='---\ndescription: u\ndisable-model-invocation: true\nuser-invocable: false\n---\nbody\n'
skill_case() { # skill_case <name> <want rc> <finding> <SKILL.md printf format> [skill dir, default the utility review]
  d=$(mk_real "$1")
  mkdir -p "$d/skills/${5:-review}"
  # shellcheck disable=SC2059 # the argument is the format
  printf -- "$4" > "$d/skills/${5:-review}/SKILL.md"
  run_in "$d"
  check "$2" "$RC" "$1: exit $2"
  if [[ -n "$3" ]]; then
    # preflight shows only the last 15 lines of a failure, so the finding is read from the check itself
    OUT=$(cd "$d" && bash scripts/validate-manifest.sh .claude-plugin 2>&1)
    check 1 "$(count_lines "$3")" "$1: the finding is named"
  fi
}
for u in test review cleanup; do skill_case "fm-utility-$u" 0 "" "$util" "$u"; done
skill_case fm-none 1 "review/SKILL.md — no frontmatter" 'body\n'
skill_case fm-unclosed 1 "review/SKILL.md — no frontmatter" '---\ndescription: u\nbody\n'
skill_case fm-no-description 1 "review/SKILL.md — missing 'description:'" '---\ndisable-model-invocation: true\nuser-invocable: false\n---\ndescription: in the body\n'
skill_case fm-utility-visible-to-model 1 "utility missing 'disable-model-invocation: true'" '---\ndescription: u\nuser-invocable: false\n---\n'
skill_case fm-utility-model-true-is-false 1 "utility missing 'disable-model-invocation: true'" '---\ndescription: u\ndisable-model-invocation: false\nuser-invocable: false\n---\n'
skill_case fm-utility-in-menu 1 "utility missing 'user-invocable: false'" '---\nname: review\ndescription: u\ndisable-model-invocation: true\n---\n'
skill_case fm-utility-named 1 "review/SKILL.md — utility line not allowed: name: review" '---\nname: review\ndescription: u\ndisable-model-invocation: true\nuser-invocable: false\n---\n'
skill_case fm-utility-extra-key 1 "utility line not allowed: paths: x" '---\ndescription: u\npaths: x\ndisable-model-invocation: true\nuser-invocable: false\n---\n'
skill_case fm-utility-repeated-key 1 "utility repeats a key" '---\ndescription: u\ndescription: v\ndisable-model-invocation: true\nuser-invocable: false\n---\n'
skill_case fm-registered-no-name 1 "demo/SKILL.md — missing 'name:'" '---\ndescription: u\n---\nname: in the body\n' demo
skill_case fm-body-says-not-invocable 1 "demo/SKILL.md — missing 'name:'" '---\ndescription: u\n---\nuser-invocable: false\n' demo
skill_case fm-unlisted-utility 1 "other/SKILL.md — missing 'name:'" "$util" other
skill_case fm-nested-utility-name 1 "review/SKILL.md — missing 'name:'" "$util" demo/review
n=0
for empty in '' ' ' '""' "''" '"  "' 'null' 'Null' 'NULL' 'nUlL' '~' '"" # c' "'' # c" 'null # c' '~ # c' '# c' '>' '|-'; do
  n=$((n + 1))
  esc=${empty//\'/\\047}
  skill_case "fm-utility-empty-$n" 1 "review/SKILL.md — missing 'description:'" "---\ndescription: $esc\ndisable-model-invocation: true\nuser-invocable: false\n---\n"
  skill_case "fm-registered-empty-$n" 1 "demo/SKILL.md — missing 'description:'" "---\nname: demo\ndescription: $esc\n---\n" demo
done
for full in '"null"' 'nullable values' 'a # c' '"# c"'; do
  n=$((n + 1))
  skill_case "fm-full-$n" 0 "" "---\nname: demo\ndescription: $full\n---\n" demo
done

echo "case 8i: the real SKILL.md files pass"
d=$(mk_real c8i)
rm -rf "$d/skills/demo"
for f in "$REPO_ROOT"/skills/*/SKILL.md; do
  s=$(basename "$(dirname "$f")")
  mkdir -p "$d/skills/$s" && cp "$f" "$d/skills/$s/SKILL.md"
done
OUT=$(cd "$d" && bash scripts/validate-manifest.sh .claude-plugin 2>&1)
check 0 "$?" "exit 0"
check 1 "$(count_lines '4 registered skill(s) — all frontmatter valid (3 agent utilities)')" "four registered, three utilities"

echo "case 8j: the workflow steps read user-invocable from the frontmatter block only"
# step_script <workflow file> <step name>: the step's `run: |` block, as the runner would get it.
step_script() {
  awk -v want="- name: $2" '
    { t = $0; sub(/^ +/, "", t) }
    t == want { found = 1; next }
    found && !inrun && t == "run: |" { match($0, /^ */); ind = RLENGTH; inrun = 1; next }
    inrun { match($0, /^ */); if ($0 != "" && RLENGTH <= ind) exit; print substr($0, ind + 3) }
  ' "$REPO_ROOT/.github/workflows/$1"
}
step_case() { # step_case <label> <workflow> <step> <want rc> <SKILL.md printf format> [reason in the output]
  d="$T/step-$1"
  mkdir -p "$d/skills/demo"
  # shellcheck disable=SC2059 # the argument is the format
  printf -- "$5" > "$d/skills/demo/SKILL.md"
  step_script "$2" "$3" > "$d/step.sh"
  check 1 "$([[ -s "$d/step.sh" ]] && echo 1)" "$1: the step is found"
  OUT=$(cd "$d" && OUT_DIR="$d/skills" bash -e step.sh 2>&1)
  check "$4" "$?" "$1: exit $4"
  [[ -z "${6:-}" ]] || check 1 "$(count_lines "$6")" "$1: the reason is named"
}
for w in "validate|validate-skills.yml|Validate SKILL.md frontmatter|missing 'name' in frontmatter" "dist|dist-build.yml|Sanity-check generated SKILL.md name/folder match|no 'name' in frontmatter after dist build"; do
  IFS='|' read -r label file step reason <<< "$w"
  step_case "$label-body-text" "$file" "$step" 1 '---\ndescription: u\n---\nuser-invocable: false\n' "$reason"
  step_case "$label-utility" "$file" "$step" 0 "$util"
done

echo "case 8h: no CLAUDE.md at the plugin root; .claude/CLAUDE.md is fine"
d=$(mk_real c8h)
mkdir -p "$d/.claude" && echo '@../AGENTS.md' > "$d/.claude/CLAUDE.md"
run_in "$d"
check 0 "$RC" ".claude/CLAUDE.md only: exit 0"
for kind in file dangling-link; do
  d=$(mk_real "c8h-$kind")
  if [[ "$kind" == file ]]; then echo x > "$d/CLAUDE.md"; else ln -s nowhere "$d/CLAUDE.md"; fi
  run_in "$d"
  check 1 "$RC" "root CLAUDE.md ($kind): exit 1"
  OUT=$(cd "$d" && bash scripts/validate-manifest.sh .claude-plugin 2>&1)
  check 1 "$(count_lines 'CLAUDE.md at the plugin root — move it')" "root CLAUDE.md ($kind): the finding is named"
done
for kind in file dangling-link; do
  d=$(mk_real "c8h-local-$kind")
  if [[ "$kind" == file ]]; then echo x > "$d/CLAUDE.local.md"; else ln -s nowhere "$d/CLAUDE.local.md"; fi
  run_in "$d"
  check 1 "$RC" "root CLAUDE.local.md ($kind): exit 1"
  OUT=$(cd "$d" && bash scripts/validate-manifest.sh .claude-plugin 2>&1)
  check 1 "$(count_lines 'CLAUDE.local.md at the plugin root — move it')" "root CLAUDE.local.md ($kind): the finding is named"
done

echo "case 7: the literal list in the real script"
want=$(cat <<'WANT'
bash scripts/lint-skills.sh skills/
bash scripts/check-versions.sh
STRICT_DOC_SYNC=1 bash scripts/validate-manifest.sh .claude-plugin
bash scripts/install-shellcheck.sh --check
shellcheck scripts/*.sh
find skills/scaffold -path "skills/scaffold/*/template*" \( -name "*.sh" -o -name "*.envsh" \) -print0 | xargs -0 -r shellcheck --severity=warning || { echo "CI job validate-skills.yml: Scaffold template scripts parse and pass shellcheck"; exit 1; }
for f in skills/scaffold/shared/tc-copy.sh skills/migrate/general/quality-baseline.sh skills/migrate/general/harness-live.sh skills/migrate/general/harness-refresh.sh skills/migrate/general/harness-merge.sh skills/review/review/review-scope.sh skills/cleanup/remove-example/remove-example.sh; do [ -x "$f" ] || { echo "CI job validate-skills.yml, migrate/copy/review-scope/remove-example shellcheck steps: $f is missing or not executable"; exit 1; }; bash -n "$f" && shellcheck "$f" || { echo "CI job validate-skills.yml, migrate/copy/review-scope/remove-example shellcheck steps: $f"; exit 1; }; done
bash scripts/install-shellcheck.sh --check && bash scripts/install-actionlint.sh --check && (shopt -s nullglob; actionlint -color .github/workflows/*.yml .github/workflows/*.yaml)
python3 scripts/check-fences.py --root .
bash scripts/check-fences.test.sh
bash scripts/workflow-job-ids.test.sh
bash scripts/run-gates.sh --check
bash scripts/check-tests-wired.sh
bash scripts/check-template-comments.sh
bash scripts/check-golden.sh
bash scripts/changelog-check.sh origin/main || { echo "CI job changelog-fragment.yml: Require a changelog fragment"; exit 1; }
claude plugin validate . --strict
WANT
)
got=$(sed -nE "s/^run_(check|optional) [^ ]* '(.*)'\$/\2/p" "$PREFLIGHT")
check "$want" "$got" "seventeen commands, in order"

echo
echo "preflight.test.sh: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
