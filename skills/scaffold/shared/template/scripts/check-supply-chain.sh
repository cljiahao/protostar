#!/usr/bin/env bash
# Supply-chain gate. Runs in CI only (bash .claude/ci-gates.sh supplychain); no lefthook stage runs it.
# Reads config and lockfiles only: no network, no .env. Usage: bash scripts/check-supply-chain.sh
# Standard: lockfile packages come from the public registry (or a host in .claude/registry-hosts.txt); pnpm minimumReleaseAge is set to at least a day;
# minimumReleaseAgeExclude is an allow-list: plain package names that .claude/release-age-exclude.txt lists, or one exact version with a dated security line in .claude/security-fast-lane.txt; install scripts stay off unless allowBuilds lists the package;
# no trustLockfile or minimumReleaseAgeStrict: false, and no pnpm_config_ variable, --config or other flag, `pnpm config` write, --env-file or pnpmfile setting in this run, a CI file, a Dockerfile, package.json, a lefthook file, .claude/settings.json or a pnpmfile weakens that wait;
# CI installs are frozen; requirements.txt is pinned and hashed; a uv.lock lists what pyproject.toml declares; every Dependabot entry has a cooldown of at least 7 days.
# Install commands checked: pnpm install, pip/uv pip install -r requirements.txt, uv sync. npm and yarn installs are not checked; the project uses pnpm.
# Fails closed with one line on a CRLF pnpm-workspace.yaml, an exclude list or deprecated: value it cannot read, and any lockfile line naming another host. It reads the forms pnpm writes and a formatter keeps: plain or quoted top-level keys, no YAML escapes, complex keys or merge keys.
# Will not catch: an install in a script file, Makefile or shell wrapper that a CI file only calls; npm and yarn installs (the project uses pnpm).
# Will not catch: a setting made only in a developer's shell or global pnpm config, on a CI settings page or in a file the gate does not read (a script file, Makefile, Compose, devcontainer or env file, XDG_CONFIG_HOME pointing at a committed config.yaml); a step that rewrites pnpm-workspace.yaml at run time; a name put together at run time, written with escapes or a command split over lines without a backslash; a backtick substitution on a heredoc or multi-line string line that starts with `#`; `up` or `rm` with `--env-file` through a variable (`$PM --env-file x up`, which is also how docker compose is called); a pnpmfile from configDependencies.
# Will not catch in the fast lane (the check is offline and looks no advisory up): an advisory id that is real but unrelated or does not affect the project; a malicious release that looks like a fix; a project whose CI does not run ci-gates.sh, where the pull request review is the only control.
set -uo pipefail

bad_count=0
bad() {
  printf 'check-supply-chain: %s\n' "$1" >&2
  bad_count=$((bad_count + 1))
}

cooldown_floor=7
cr=$(printf '\r')
tab=$(printf '\t')
NL='
'
q="[\"']?"

# File lines with quotes around a top-level key removed, so a quoted key (which pnpm honours) reads like a plain one.
ws_lines() {
  sed -E "s/^[\"']([A-Za-z]+)[\"'][[:space:]]*:/\1:/" "$1"
}

# Top-level scalar of a flat YAML file: prints the value, nothing when the key is absent. The awk reads to the end, so the writer is never cut off by a reader that quits early.
yaml_value() {
  ws_lines "$1" | awk -v key="$2" -v sq="'" '
    !done && index($0, key ":") == 1 {
      sub(/^[^:]*:[[:space:]]*/, "")
      sub(/[[:space:]]+#.*$/, "")
      sub("^[\"" sq "]", "")
      sub("[\"" sq "]$", "")
      print
      done = 1
    }'
}

ci_files=""
for f in .github/workflows/*.yml .github/workflows/*.yaml azure-pipelines.yml azure-pipelines/*.yml Dockerfile; do
  if [ -f "$f" ]; then ci_files="$ci_files $f"; fi
done

subdir_note() {
  local found
  if [ -f package.json ]; then return 0; fi
  found=$(find . -mindepth 2 -maxdepth 3 -name node_modules -prune -o -name package.json -print 2> /dev/null | sed 's|^\./||' | sort | awk 'NR <= 3 { printf "%s ", $0 }')
  if [ -n "$found" ]; then
    echo "check-supply-chain: NOTE no package.json at the project root, so the pnpm checks did not run. Found: ${found}Run this script from that directory too."
  fi
}

# The one exact-name shape an exclude entry or an allow-list line may have: a name, a scoped name, or either with @MAJOR.MINOR.PATCH. No wildcard, range or tag.
exact_name_re='^(@[A-Za-z0-9][A-Za-z0-9._~-]*/)?[A-Za-z0-9][A-Za-z0-9._~-]*(@[0-9]+[.][0-9]+[.][0-9]+([-+][A-Za-z0-9.+-]+)?)?$'

# Entries of the top-level minimumReleaseAgeExclude list of pnpm-workspace.yaml, on stdin. Prints "E<TAB>entry" for an entry that is one exact name and "X<TAB>reason" for anything else: a wildcard, a version range, or a value or list line it cannot read. The awk reads to the end.
exclude_scan() {
  awk -v re="$exact_name_re" '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    function unq(s,   a, b) {
      a = substr(s, 1, 1); b = substr(s, length(s), 1)
      if (length(s) >= 2 && (a == "\"" || a == "\047") && a == b && index(substr(s, 2, length(s) - 2), a) == 0) return substr(s, 2, length(s) - 2)
      return s
    }
    function entry(e) {
      e = unq(trim(e))
      if (e ~ /[*?]/) { print "X\tthe entry \"" e "\" is a wildcard or pattern, which switches the cooldown off broadly"; return }
      if (e !~ re) { print "X\tthe entry \"" e "\" is not one exact package name (a scoped name or name@<exact version>, no range)"; return }
      print "E\t" e "\t" NR
    }
    { sub(/\r$/, "") }
    /^[ \t]*(#.*)?$/ { next }
    {
      line = $0; sub(/[ \t]+#.*$/, "", line)
      if (line ~ /^minimumReleaseAgeExclude:/) {
        inlist = 0
        v = line; sub(/^[^:]*:[ \t]*/, "", v); v = trim(v)
        if (v == "") { inlist = 1; pending = 1; next }
        if (v ~ /^\[.*\]$/) {
          v = trim(substr(v, 2, length(v) - 2))
          if (v == "") next
          m = split(v, parts, ",")
          for (i = 1; i <= m; i++) entry(parts[i])
          next
        }
        print "X\tthe value of minimumReleaseAgeExclude is not a list the check can read (use a block list or one-line [a, b])"; next
      }
      if (inlist) {
        if (line ~ /^[ \t]*-[ \t]+/) { sub(/^[ \t]*-[ \t]+/, "", line); pending = 0; entry(line); next }
        if (line ~ /^[^ \t]/) { inlist = 0; if (pending) { pending = 0; print "X\tminimumReleaseAgeExclude has no entries (write [] or remove the key)" } }
        else { print "X\tthe line \"" trim(line) "\" inside minimumReleaseAgeExclude is not a plain list entry"; next }
      }
    }
    END { if (pending) print "X\tminimumReleaseAgeExclude has no entries (write [] or remove the key)" }
  '
}

# The names .claude/release-age-exclude.txt lists, one per line. When a line is not one exact name (so a wildcard or range listed there is refused too) it prints "BAD<TAB>line number" and nothing else.
release_age_list() {
  local f=.claude/release-age-exclude.txt
  if [ ! -f "$f" ]; then return 0; fi
  awk -v re="$exact_name_re" -v tab="$tab" '
    { sub(/\r$/, ""); l = $0; sub(/^[ \t]+/, "", l); sub(/[ \t]+$/, "", l) }
    l == "" || l ~ /^#/ { next }
    l !~ re { badline = NR; next }
    { names = names l "\n" }
    END { if (badline) print "BAD" tab badline; else printf "%s", names }
  ' "$f"
}

# Prints "package.json" or ".npmrc" for each of the two other files pnpm reads the exclude key from, when one sets it. The key there cannot be held to the allow-list.
exclude_elsewhere() {
  if [ -f package.json ] && grep -qiE 'minimum-?release-?age-?exclude' package.json; then echo package.json; fi
  if [ -f .npmrc ] && awk '$0 !~ /^[ \t]*[#;]/ && tolower($0) ~ /minimum[-_]?release[-_]?age[-_]?exclude/ { hit = 1 } END { exit !hit }' .npmrc; then echo .npmrc; fi
}

# The security fast lane: one line per exact version that may skip the wait until its expiry date.
fast_lane=.claude/security-fast-lane.txt
fast_lane_days=14
fast_lane_form="<name>@<MAJOR.MINOR.PATCH> <GHSA-...|CVE-YYYY-N> <YYYY-MM-DD expiry> <reason>"
fast_lane_spec_re='^(@[^@]+/)?[^@]+@[0-9]+[.][0-9]+[.][0-9]+$'
fast_lane_re='^((@[A-Za-z0-9][A-Za-z0-9._~-]*/)?[A-Za-z0-9][A-Za-z0-9._~-]*@[0-9]+[.][0-9]+[.][0-9]+)[[:blank:]]+(GHSA(-[0-9a-z]{4}){3}|CVE-[0-9]{4}-[0-9]{4,})[[:blank:]]+([0-9]{4}-[0-9]{2}-[0-9]{2})[[:blank:]]+[^[:blank:]]'

# real_date <YYYY-MM-DD>: true for a day the calendar has.
real_date() {
  local y md m d dim
  y=${1%%-*} md=${1#*-}
  m=$((10#${md%%-*})) d=$((10#${md#*-}))
  case $m in
    1 | 3 | 5 | 7 | 8 | 10 | 12) dim=31 ;;
    4 | 6 | 9 | 11) dim=30 ;;
    2) dim=28
      if [ $((10#$y % 4)) -eq 0 ] && { [ $((10#$y % 100)) -ne 0 ] || [ $((10#$y % 400)) -eq 0 ]; }; then dim=29; fi ;;
    *) dim=0 ;;
  esac
  [ "$d" -ge 1 ] && [ "$d" -le "$dim" ]
}

# fast_lane_read <file> <name in messages>: refuses every line that is not the one accepted form, and leaves in fl_entries one "line<TAB>name@version" row per good line.
fast_lane_read() {
  local f=$1 name=$2 n=0 line spec expiry today latest crline other
  local LC_ALL=C
  fl_entries=""
  if [ ! -e "$f" ] && [ ! -L "$f" ]; then return 0; fi
  if [ -L "$f" ]; then bad "$name is a symlink, which the check does not follow. Replace it with a regular file."; return 0; fi
  if [ ! -f "$f" ] || [ ! -r "$f" ]; then bad "$name is not a readable file. Restore it from the scaffold as a regular file."; return 0; fi
  if ! tr -d '\000' < "$f" | cmp -s - "$f"; then bad "$name holds a NUL byte or cannot be read. Rewrite it as plain text."; return 0; fi
  crline=$(awk '/\r/ { print NR; exit }' "$f")
  if [ -n "$crline" ]; then bad "$name line $crline has a CRLF line ending, which the check cannot read. Convert the file to LF (dos2unix $name)."; return 0; fi
  other=$(LC_ALL=C awk '/[^\t -~]/ { print NR; exit }' "$f")
  if [ -n "$other" ]; then bad "$name line $other holds a byte that is not printable ASCII or tab. Write the file as plain ASCII."; return 0; fi
  today=$(date -u +%Y-%m-%d)
  latest=$(date -u -d "+$fast_lane_days days" +%Y-%m-%d 2> /dev/null || date -u -v"+${fast_lane_days}d" +%Y-%m-%d) || { bad "$name: cannot compute the latest expiry date. Run the check where date can add days."; return 0; }
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line=${line#"${line%%[![:space:]]*}"}
    case "$line" in '' | '#'*) continue ;; esac
    if ! [[ $line =~ $fast_lane_re ]]; then bad "$name line $n is not '$fast_lane_form'. Fix the line or remove it."; continue; fi
    spec=${BASH_REMATCH[1]} expiry=${BASH_REMATCH[5]}
    if ! real_date "$expiry"; then bad "$name line $n: $expiry is not a calendar date. Fix the date."; continue; fi
    if [[ ! "$today" < "$expiry" ]]; then bad "$name line $n: $spec expired on $expiry. Remove the line and its minimumReleaseAgeExclude entry, or have a person review it again with a new date."; continue; fi
    if [[ "$expiry" > "$latest" ]]; then bad "$name line $n: $expiry is more than $fast_lane_days days ahead. Use $latest or earlier."; continue; fi
    case "$NL$fl_entries" in *"$tab$spec$NL"*) bad "$name line $n: $spec already has a line. Keep one line per version."; continue ;; esac
    fl_entries="$fl_entries$n$tab$spec$NL"
  done < "$f"
}

# fast_lane_names <file>: the first word of each line that is not a comment, whether or not the line is valid.
fast_lane_names() {
  [ -f "$1" ] || return 0
  tr -d '\r\000' < "$1" | awk '$1 != "" && $1 !~ /^#/ { print $1 }'
}

# minimumReleaseAgeExclude skips the cooldown for the listed packages. Every entry in pnpm-workspace.yaml must be one exact name that .claude/release-age-exclude.txt lists (what a project had at adoption) or one name@version with a valid line in .claude/security-fast-lane.txt. A fresh scaffold lists none, so any entry is refused there.
release_age_exclude() {
  local ws=$1 list=.claude/release-age-exclude.txt scan allowed kind val where
  for where in $(exclude_elsewhere); do
    bad "$where sets minimumReleaseAgeExclude, which the check cannot hold to $list. Move the entries to $ws and run the adopt step again, or remove them."
  done
  scan=$(ws_lines "$ws" | exclude_scan)
  allowed=$(release_age_list)
  case "$allowed" in
    "BAD$tab"*)
      bad "$list line ${allowed#BAD"$tab"} is not one exact package name (a scoped name or name@<exact version>); no wildcard, pattern or version range is allowed there. Remove the line."
      allowed=""
      ;;
  esac
  local entries="" n spec other base fix
  fast_lane_read "$fast_lane" "$fast_lane"
  while IFS="$tab" read -r kind val nr; do
    case "$kind" in
      X) bad "$ws: $val. Use one exact package name per entry, or remove the setting and wait out the release age." ;;
      E)
        entries="$entries$val$NL"
        case "$NL$fl_entries" in *"$tab$val$NL"*) continue ;; esac
        if [ -f "$list" ] && [ "$(printf '%s\n' "$allowed" | grep -cxF -- "$val")" -ne 0 ]; then continue; fi
        base=${val%@*} other=""
        while IFS="$tab" read -r n spec; do
          if [ -n "$base" ] && [ "${spec%@*}" = "$base" ]; then other=" $fast_lane line $n names $spec, which is another version."; fi
        done <<FL_OTHER
$fl_entries
FL_OTHER
        other="$other The entry is at $ws line $nr."
        [ -f "$list" ] || other="$other $list is missing: restore it from the scaffold."
        if [[ $val =~ $fast_lane_spec_re ]]; then
          fix=", or, for a security fix only, have a person add '$val <advisory id> <expiry> <reason>' to $fast_lane."
        else
          fix=". The fast lane takes MAJOR.MINOR.PATCH only (no prerelease or build suffix), so it cannot take this entry."
        fi
        bad "$ws lists '$val' in minimumReleaseAgeExclude, which skips the release-age wait for it, and neither $list nor a valid line in $fast_lane names it.$other Remove the entry and wait out the release age$fix"
        ;;
    esac
  done <<EOF
$scan
EOF
  while IFS="$tab" read -r n spec; do
    [ -n "$spec" ] || continue
    if [ "$(printf '%s' "$entries" | grep -cxF -- "$spec")" -eq 0 ]; then
      echo "check-supply-chain: NOTE $fast_lane line $n: $spec has no minimumReleaseAgeExclude entry; remove the line."
    fi
  done <<FL_LEFT
$fl_entries
FL_LEFT
}

# Settings that override or switch off the wait can reach pnpm without a change to pnpm-workspace.yaml: PNPM_CONFIG_<KEY> or pnpm_config_<key> variables, --config.<key> and other flags, `pnpm config set` and `delete`, a pnpmfile, --env-file and a redirected or ignored workspace file. One rule covers them: a name is compared with its case, "-" and "_" removed, and every place it is set must hold a value that cannot shorten the wait. npm_config_ settings are ignored by pnpm, the workspace folder apart.
# env_setting_ok <name> <value> <minutes the wait must keep>: true only for a value that cannot shorten the wait. An empty value is unset to pnpm.
env_setting_ok() {
  local v=$2
  v=${v#"${v%%[![:space:]]*}"}
  v=${v%"${v##*[![:space:]]}"}
  [ -n "$v" ] || return 0
  case "$1" in
    minimumreleaseage)
      case "$v" in *[!0-9]*) return 1 ;; esac
      [ "$v" -ge "$3" ] 2> /dev/null ;;
    minimumreleaseageexclude) [ "$v" = '[]' ] ;;
    minimumreleaseagestrict) [ "$v" = true ] ;;
    trustlockfile) [ "$v" = false ] ;;
    *) return 1 ;;
  esac
}

# env_mentions <file> <any>: "line<TAB>name<TAB>value" for each place that sets one of those names, outside comments and step titles. A value that cannot be read in place (none follows, it is on the next line, or text is glued to it) is "?", which env_setting_ok refuses. A bare name counts where a value is assigned to it, so prose passes; each pnpm command is also read as a whole, so options may stand anywhere in it. With <any> = 1 every mention of a wait setting is "?".
env_mentions() {
  awk -v sq="'" -v any="$2" '
    function out(name, v) { print start "\t" name "\t" v }
    function norm(s) { s = tolower(s); gsub(/[-_]/, "", s); return s }
    function value(t, spaced,   c, j, v, rest) {
      if (t ~ /^[ \t]*[=:]/) {
        c = t; sub(/^[ \t]*/, "", c); c = substr(c, 1, 1)
        sub(/^[ \t]*[=:][ \t]*/, "", t)
        if (t == "") return c == "=" ? "" : "?"
      } else if (spaced && t ~ /^[ \t]+/) {
        sub(/^[ \t]+/, "", t); sub(/[ \t]+$/, "", t)
      } else return "?"
      c = substr(t, 1, 1)
      if (c == "\"" || c == sq) {
        j = index(substr(t, 2), c)
        if (!j) return "?"
        v = substr(t, 2, j - 1); rest = substr(t, j + 2)
      } else {
        match(t, "^[^ \t,;&|}\"" sq "]*")
        v = substr(t, 1, RLENGTH); rest = substr(t, RLENGTH + 1)
      }
      if (rest == "" || rest ~ /^[ \t,;&|}]/ || rest ~ ("^[\"" sq "]([] \t,;&|}]|$)")) return v
      return "?"
    }
    # A trailing comment is cut only when nothing after "#" could close a quote, substitution or expansion opened before it, so a "#" that the shell reads as text never hides what follows.
    function uncomment(s,   i, c, q, rest, escaped, apostrophe) {
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c == "\\") { i++; escaped = i; continue }
        if (q != "") { if (c == q) q = ""; continue }
        if (c == sq && substr(s, i - 1, 3) ~ ("^[A-Za-z]" sq "[A-Za-z]")) { apostrophe = 1; continue }
        if (c == "\"" || c == sq) { q = c; continue }
        if (c == "#" && i > 1 && escaped != i - 1 && substr(s, i - 1, 1) ~ /[ \t]/) {
          rest = substr(s, i)
          if (rest ~ /[`}]|[$][(]/ || (apostrophe && index(rest, sq))) return s
          gsub("[A-Za-z]" sq "[A-Za-z]", "", rest)
          return (index(rest, "\"") || index(rest, sq)) ? s : substr(s, 1, i - 1)
        }
      }
      return s
    }
    function mentions(line, title,   low, from, at, len, name, head, word, t, v) {
      low = tolower(line); from = 1
      while (match(substr(low, from), /minimum[-_]?release[-_]?age([-_]?(exclude|strict))?|trust[-_]?lockfile|workspace[-_]?dir|(global[-_]?)?pnpmfile|ignore[-_]?workspace/)) {
        at = from + RSTART - 1; len = RLENGTH; from = at + len
        if (substr(low, from, 1) ~ /[a-z0-9_-]/) continue
        name = norm(substr(low, at, len))
        head = substr(low, 1, at - 1); word = ""
        if (match(head, /[a-z0-9_.-]+$/)) { word = substr(head, RSTART); head = substr(head, 1, RSTART - 1) }
        if (name == "workspacedir" && word != "pnpm_config_" && word != "npm_config_") continue
        if (any) { if (name !~ /pnpmfile|ignore/) out(name, "?"); continue }
        if (name == "ignoreworkspace" && word != "--") continue
        t = substr(line, from); sub("^[\"" sq "]", "", t)
        if (word == "pnpm_config_" || name == "workspacedir") v = value(t, head ~ /^[ \t]*env[ \t]+$/)
        else if (title) continue
        else if (name ~ /pnpmfile/ && (word == "--" || word == "--config.")) v = "?"
        else if (name == "ignoreworkspace") v = (t ~ /^=false/) ? "" : "?"
        else if (word == "--config." || word == "--") v = value(t, 0)
        else if (word != "") continue
        else if (head ~ ("(^|[ \t])set[ \t]+(--[a-z=.-]+[ \t]+)*[\"" sq "]?$")) v = value(t, 1)
        else if (t ~ /^[ \t]*[=:]/) v = value(t, 0)
        else continue
        if (name == "ignoreworkspace" && v == "") continue
        out(name, v)
      }
    }
    # One pnpm command, read token by token with quotes removed: config writes, and the flags that only mean something to pnpm.
    # A separator inside quotes belongs to one argument.
    function mask(s,   i, c, q, out_) {
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (q == "") { if (c == "\"" || c == sq) q = c }
        else if (c == q) q = ""
        else if (c ~ /[;&|]/) c = " "
        out_ = out_ c
      }
      return out_
    }
    function commands(line,   n, seg, i) {
      gsub("\"\"|" sq sq, "<empty>", line)
      gsub("[\\\\\"" sq "]", "", line)
      n = split(line, seg, /[;&|]/)
      for (i = 1; i <= n; i++) command(seg[i])
    }
    # A shell variable standing where the command goes may hold pnpm. Only the words a shell or a file format puts before a command leave that place open.
    function expands(w) {
      sub(/^([[({]|[A-Za-z0-9_.-]+:)+/, "", w)
      return w ~ /^([$][A-Za-z_][A-Za-z0-9_]*|[$][{][A-Za-z_][A-Za-z0-9_]*([:=?+-][^}]*)?[}])$/
    }
    function before_command(w) {
      return w == "" || w ~ /^(-.*|.*:|[({!]+|[A-Za-z_][A-Za-z0-9_]*=.*|[0-9]+[smhd]?|RUN|CMD|ENTRYPOINT|then|do|else|elif|if|while|until|sudo|exec|time|timeout|env|command|nohup)$/
    }
    function command(seg,   n, tok, i, j, t, k, v, verb, installs, decided, skip, envfile, running, open, variable, loose) {
      n = split(seg, tok, /[ \t,]+/)
      open = 1
      for (i = 1; i <= n; i++) {
        t = tolower(tok[i])
        sub(/[])}`]+$/, "", t)
        sub(/^.*:-/, "", t)
        sub(/^.*[\/:{=(`[]/, "", t)
        if (t ~ /^(pnpm|pn)([.](cmd|exe)|@[^ ]*)?$/) { running = 1; decided = 0; skip = 0; variable = 0; continue }
        if (!running) {
          if (open && expands(tok[i])) { running = 1; variable = 1 }
          else if (open) open = before_command(tok[i])
          continue
        }
        t = tok[i]; gsub(/^[[({]+|[])}`]+$/, "", t)
        if (t == "set" || t == "delete") verb = t
        if (t ~ /^--env-file(=|$)/) envfile = 1
        # Only the subcommand says whether this installs. An unknown word may be the value of an option, so reading goes on past it.
        if (!decided) {
          if (skip) skip = 0
          else if (t ~ /^(--env-file|--dir|--filter|--filter-prod|--reporter|--loglevel|--store-dir|--state-dir|--location|-C|-F)$/) skip = 1
          # Through a variable, "up" and "rm" are as likely docker compose, and the first plain word is the subcommand unless an option may have taken it.
          else if (variable && t ~ /^(up|rm)$/) decided = 1
          else if (t ~ /^(i|install|add|up|update|upgrade|it|install-test|ci|fetch|dedupe|prune|remove|rm|un|uni|uninstall|import|rebuild|link|dlx)$/) { installs = 1; decided = 1 }
          else if (t ~ /^(exec|run|run-script|test|t|tst|start|restart|node|config|c|set|get|delete|audit|list|ls|ll|why|store|outdated|publish|pack|env|setup|help|root|bin|licenses|approve-builds|--)$/) decided = 1
          else if (variable) {
            if (t ~ /^-/) loose = !index(t, "=")
            else if (loose) loose = 0
            else decided = 1
          }
        }
        if (verb == "") continue
        k = t; sub(/=.*/, "", k); sub(/^[.[]+/, "", k); sub(/[].[].*$/, "", k); k = norm(k)
        if (k !~ /^(minimumreleaseage(exclude|strict)?|trustlockfile|(global)?pnpmfile)$/) continue
        v = ""
        if (index(t, "=")) { v = t; sub(/^[^=]*=/, "", v) }
        else for (j = i + 1; j <= n; j++) {
          if (tok[j] ~ /^--(location|dir|reporter|loglevel|store-dir|state-dir|env-file)$/ || tok[j] == "-C") { j++; continue }
          if (tok[j] ~ /^-/) continue
          v = tok[j]; if (index(v, "[") == 0) sub(/[])}]+$/, "", v)
          break
        }
        if (verb == "delete" || v == "" || v == "undefined" || v == "<empty>" || k ~ /pnpmfile/) v = "?"
        out(k, v)
      }
      if (envfile && installs) out("envfile", "?")
    }
    function judge(line,   title) {
      if (!any) line = uncomment(line)
      title = line ~ /^[ \t]*(-[ \t]+)?(name|displayName|description):[ \t]/
      mentions(line, title)
      if (title || any) return
      # ">&" and "&>" redirect, they do not end a command.
      gsub(/[0-9]*>&[0-9-]*|&>+/, " ", line)
      # Read both ways, so that neither a quoted separator nor a stray quote hides a command.
      commands(line)
      commands(mask(line))
      # In JSON on one line, each value that follows a key starts a command of its own.
      if (gsub(/[{,][ \t]*"[^"]*"[ \t]*:/, ";", line)) commands(line)
    }
    { sub(/\r$/, "") }
    /^[ \t]*(\/\/|\*)/ || (!any && /^[ \t]*#/ && !/[$][(]/) { next }
    {
      if (held == "") start = NR
      line = held (any ? $0 : uncomment($0)); held = ""
      if (line ~ /\\[ \t]*$/) { sub(/\\[ \t]*$/, " ", line); held = line; next }
      judge(line)
    }
    END { if (held != "") judge(held) }
  ' "$1"
}

env_refusal() {
  bad "$1 sets $2, which overrides pnpm-workspace.yaml and can end the release-age wait. Remove it; only $fast_lane may let a version skip the wait."
}

# settings_in <file> <any> <minutes the wait must keep>
settings_in() {
  local f=$1 found n key val
  found=$(env_mentions "$f" "$2") || { bad "$f cannot be read, so its pnpm settings cannot be checked. Restore it as a readable text file."; return; }
  while IFS="$tab" read -r n key val; do
    [ -n "$n" ] || continue
    env_setting_ok "$key" "$val" "$3" || env_refusal "$f:$n" "$key"
  done <<ENV_FOUND
$found
ENV_FOUND
}

# release_age_env <minutes the wait must keep>
release_age_env() {
  local need=$1 name key f any val here
  here=$(pwd -P)
  for name in $(compgen -e | grep -iE '^(pnpm_config_(minimum_release_age(_exclude|_strict)?|trust_lockfile|(global_)?pnpmfile|workspace_dir)|npm_config_workspace_dir)$'); do
    val=${!name}
    key=$(printf '%s' "${name#*_*_}" | tr '[:upper:]' '[:lower:]' | tr -d '_')
    # A workspace folder that is this one changes nothing.
    if [ "$key" = workspacedir ] && [ -n "$val" ] && [ "$(cd "$val" 2> /dev/null && pwd -P)" = "$here" ]; then continue; fi
    env_setting_ok "$key" "$val" "$need" || env_refusal "the environment of this run" "$name"
  done
  for f in .github/workflows/*.yml .github/workflows/*.yaml .github/actions/*/action.yml .github/actions/*/action.yaml azure-pipelines*.yml azure-pipelines/*.yml Dockerfile Dockerfile.* *.Dockerfile package.json lefthook.yml lefthook.yaml .lefthook.yml .lefthook.yaml .lefthook/* .lefthook/*/* .claude/settings.json .pnpmfile.cjs .pnpmfile.mjs; do
    [ -f "$f" ] || continue
    any=0
    case "$f" in .pnpmfile.*) any=1 ;; esac
    settings_in "$f" "$any" "$need"
  done
  # A pnpmfile the workspace file names is a hook like .pnpmfile.cjs.
  for key in pnpmfile globalPnpmfile; do
    ws_lines pnpm-workspace.yaml | grep -E "^$key:" >/dev/null || continue
    f=$(yaml_value pnpm-workspace.yaml "$key")
    if [ -f "$f" ]; then settings_in "$f" 1 "$need"; else bad "pnpm-workspace.yaml sets $key to something other than one file in this project, which the check cannot read. Name one file, or remove the setting."; fi
  done
}

pnpm_settings() {
  local ws=pnpm-workspace.yaml v wsl
  if [ ! -f package.json ]; then
    subdir_note
    return 0
  fi
  if [ ! -f "$ws" ]; then
    bad "$ws is missing. Restore it from the scaffold: it holds the install-script allow-list and the release-age cooldown."
    return 0
  fi
  if grep -q "$cr" "$ws"; then
    bad "$ws has CRLF line endings, which the checks cannot read. Convert it to LF (dos2unix $ws) and commit the converted file."
    return 0
  fi
  wsl=$(ws_lines "$ws")
  v=$(yaml_value "$ws" minimumReleaseAge)
  case "$v" in
    '' | *[!0-9]*) bad "$ws needs 'minimumReleaseAge: <minutes>' (a number). Add 'minimumReleaseAge: 10080' to wait 7 days before installing a new release." ;;
    *) if [ "$v" -lt 1440 ]; then bad "$ws sets minimumReleaseAge to $v minutes; the floor is 1440 (1 day). Restore 'minimumReleaseAge: 10080'."; fi ;;
  esac
  release_age_exclude "$ws"
  case "$v" in '' | *[!0-9]*) v=1440 ;; esac
  release_age_env "$v"
  if ! printf '%s\n' "$wsl" | grep -E '^allowBuilds:' >/dev/null; then
    bad "$ws has no 'allowBuilds:' map. Dependency install scripts stay off unless a package is listed there with true; add 'allowBuilds:' and list only the packages that need a build."
  fi
  if printf '%s\n' "$wsl" | grep -E "^dangerouslyAllowAllBuilds:[[:space:]]*${q}[Tt][Rr][Uu][Ee]" >/dev/null; then
    bad "$ws sets dangerouslyAllowAllBuilds: true, which runs every dependency's install script. Remove it and list only the needed packages under allowBuilds."
  fi
  if printf '%s\n' "$wsl" | grep -E "^strictDepBuilds:[[:space:]]*${q}[Ff][Aa][Ll][Ss][Ee]" >/dev/null; then
    bad "$ws sets strictDepBuilds: false, which hides unreviewed install scripts. Remove it so an unlisted build script fails the install."
  fi
  if printf '%s\n' "$wsl" | grep -E '^trustLockfile:' | grep -vE "^trustLockfile:[[:space:]]*${q}false${q}[[:space:]]*(#.*)?$" >/dev/null; then
    bad "$ws sets trustLockfile, which skips the release-age check of a frozen install. Remove it."
  fi
  if printf '%s\n' "$wsl" | grep -E '^minimumReleaseAgeStrict:' | grep -vE "^minimumReleaseAgeStrict:[[:space:]]*${q}true${q}[[:space:]]*(#.*)?$" >/dev/null; then
    bad "$ws sets minimumReleaseAgeStrict to something other than true, which lets pnpm install a version that is too new when no older one matches. Remove it."
  fi
  if printf '%s\n' "$wsl" | grep -E "^ignoreScripts:[[:space:]]*${q}[Ff][Aa][Ll][Ss][Ee]" >/dev/null; then
    bad "$ws sets ignoreScripts: false. Remove it; the allowBuilds map is the only place to allow a build."
  fi
  if [ -f .npmrc ] && grep -qiE '^[[:space:]]*(ignore-scripts[[:space:]]*=[[:space:]]*false|dangerously-allow-all-builds[[:space:]]*=[[:space:]]*true)' .npmrc; then
    bad ".npmrc re-enables dependency install scripts. Remove the line and use allowBuilds in $ws."
  fi
}

# pnpm lockfile lines that can name a host. Skipped: blank and comment lines, and the message of a deprecated: key at exactly 4 spaces (a plain or quoted line, or a | or > block scalar), which is prose and may hold links. Mode "bad" instead prints "LINE: reason" for a deprecated: value the scan cannot read as a message (an anchor, alias, tag, flow collection or nested mapping): mode "lines" scans such a line, so a host on it is named too. A document break (---) is ordinary text, so the two-document file pnpm writes is scanned whole.
lock_scan() {
  awk -v mode="$1" '
    function indent(s,   n) { n = match(s, /[^ ]/); return n ? n - 1 : length(s) }
    NR == 1 { sub(/^\357\273\277/, "") }
    { sub(/\r$/, "") }
    inblock { if ($0 ~ /^[ \t]*$/ || indent($0) > 4) next; inblock = 0 }
    /^[ \t]*#/ { next }
    /^    deprecated:/ {
      v = $0; sub(/^    deprecated:[ \t]*/, "", v)
      if (v == "" || v ~ /^[&*!%@`{}\[\]?,#]/) {
        if (mode == "bad") print NR ": a deprecated: value that is an anchor, alias, tag, flow collection or nested mapping"
        else print
        next
      }
      if (v ~ /^[|>][-+0-9]*[ \t]*(#.*)?$/) inblock = 1
      next
    }
    mode == "lines" { print }
  ' "$2"
}

# Lines of a lockfile or requirements file that can name a host: no comments, and no deprecated: message text in a pnpm lockfile.
resolution_lines() {
  if [ "$1" = pnpm-lock.yaml ]; then lock_scan lines "$1"; else grep -vE '^[[:space:]]*#' "$1"; fi
}

# Lockfile and requirements lines that pull from a host other than the public default or .claude/registry-hosts.txt.
registry_hosts() {
  local allow=.claude/registry-hosts.txt f host hosts line unreadable allow_hosts=""
  if [ -f "$allow" ]; then allow_hosts=$(grep -vE '^[[:space:]]*(#|$)' "$allow" | tr '[:upper:]' '[:lower:]'); fi
  for f in pnpm-lock.yaml uv.lock requirements*.txt; do
    if [ ! -f "$f" ]; then continue; fi
    if [ "$f" = pnpm-lock.yaml ]; then
      unreadable=$(lock_scan bad "$f")
      while IFS= read -r line; do
        if [ -z "$line" ]; then continue; fi
        bad "$f:${line%%:*} has ${line#*: }, which the check cannot read as a deprecation message, so a registry host could hide in it and the lockfile is refused. A plain, quoted or block-scalar deprecated: message is fine."
      done <<EOF
$unreadable
EOF
    fi
    hosts=$(
      {
        resolution_lines "$f" | grep -oE '[A-Za-z][A-Za-z0-9+.-]*://[^/"'"'"' ,)>]+' | sed -E 's|^[^:]*://||; s|^[^@]*@||; s|:[0-9]+$||'
        resolution_lines "$f" | grep -oE 'git@[A-Za-z0-9.-]+:[A-Za-z~._-]' | sed -E 's|^git@||; s|:.$||'
      } | tr '[:upper:]' '[:lower:]' | sort -u
    )
    for host in $hosts; do
      case "$host" in registry.npmjs.org | pypi.org | files.pythonhosted.org) continue ;; esac
      if [ -n "$allow_hosts" ] && printf '%s\n' "$allow_hosts" | grep -xF -- "$host" >/dev/null; then continue; fi
      line=$(awk -v h="$host" 'index(tolower($0), tolower(h)) { print NR; exit }' "$f")
      bad "$f:${line:-1} resolves a package from $host, which is not the default public registry. Remove the dependency, or add '$host' to $allow after review."
    done
  done
}

# requirements.txt is the install lockfile: every entry pinned with == and carrying --hash=sha256 values.
python_hashes() {
  local f=requirements.txt out
  if [ ! -f "$f" ]; then
    if [ -f package.json ]; then return 0; fi
    echo "check-supply-chain: NOTE no $f at the project root, so the hashed-install check did not run. A Python project keeps one: list direct dependencies in requirements.in, then run uv pip compile requirements.in --universal --generate-hashes -o requirements.txt"
    return 0
  fi
  out=$(awk '
    function flush() { if (req != "" && (req !~ /==/ || req !~ /--hash=sha256:/)) print first ": " req; req = "" }
    /^[[:space:]]*(#|$)/ { next }
    req == "" && /^[[:space:]]*-/ { next }
    {
      line = $0
      sub(/\r$/, "", line)
      sub(/[[:space:]]+#.*$/, "", line)
      cont = (line ~ /\\[[:space:]]*$/)
      sub(/\\[[:space:]]*$/, "", line)
      if (req == "") first = NR
      req = req " " line
      if (!cont) flush()
    }
    END { flush() }
  ' "$f" | cut -c1-100)
  if [ -n "$out" ]; then
    printf '%s\n' "$out" | while IFS= read -r l; do printf 'check-supply-chain: %s line %s\n' "$f" "$l" >&2; done
    bad "$f has entries without == or --hash=sha256 values. List the direct dependencies in requirements.in (create it if missing), then regenerate: uv pip compile requirements.in --universal --generate-hashes -o requirements.txt"
  fi
}

# CI and Docker installs must be frozen: pnpm --frozen-lockfile, pip --require-hashes, uv --locked or --frozen.
# Each command is judged on its own, so 'A && B' with only B frozen still fails A.
frozen_installs() {
  local f out
  for f in $ci_files; do
    out=$(awk '
      function words(s,   n, i, r) { gsub(/["'"'"']/, "", s); return split(s, tok, /[[:space:]]+/) }
      function has(flag,   i) { for (i = 1; i <= nt; i++) if (tok[i] == flag || tok[i] == flag "=true") return 1; return 0 }
      function pnpm_install(   i) {
        for (i = 1; i <= nt; i++) if (tok[i] == "pnpm") break
        if (i > nt) return 0
        i++
        while (i <= nt && tok[i] ~ /^-/) {
          if (tok[i] == "--dir" || tok[i] == "-C" || tok[i] == "--filter" || tok[i] == "-F" || tok[i] == "--reporter") i++
          i++
        }
        return (tok[i] == "install" || tok[i] == "i")
      }
      function req_file(   i, v) {
        for (i = 1; i <= nt; i++) {
          v = ""
          if (tok[i] == "-r" || tok[i] == "--requirement") v = tok[i + 1]
          else if (tok[i] ~ /^--requirement=/) { v = tok[i]; sub(/^--requirement=/, "", v) }
          else if (tok[i] ~ /^-r./ && tok[i] !~ /^--/) { v = tok[i]; sub(/^-r/, "", v) }
          if (v != "") { sub(/^.*\//, "", v); if (v == "requirements.txt") return 1 }
        }
        return 0
      }
      function check(seg, ln) {
        nt = words(seg)
        if (nt == 0) return
        if (pnpm_install() && !has("--frozen-lockfile")) print ln ": pnpm install without --frozen-lockfile. Add --frozen-lockfile so CI fails when pnpm-lock.yaml is out of date."
        if (seg ~ /(^|[[:space:]\/])(pip[0-9.]*|uv[[:space:]]+pip)[[:space:]]+install/ && req_file() && !has("--require-hashes")) print ln ": installs requirements.txt without --require-hashes. Use pip install --require-hashes -r requirements.txt and install dev requirements in a second command."
        if (seg ~ /(^|[[:space:]\/])uv[[:space:]]+sync/ && !has("--frozen") && !has("--locked")) print ln ": uv sync without --frozen or --locked. Add --locked so CI fails when uv.lock is out of date."
      }
      {
        line = $0
        sub(/\r$/, "", line)
        if (joined == "") start = NR
        if (line ~ /^[[:space:]]*#/ && joined == "") next
        if (line ~ /\\[[:space:]]*$/) { sub(/\\[[:space:]]*$/, " ", line); joined = joined line; next }
        line = joined line; joined = ""
        n = split(line, segs, /&&|\|\||;|\|/)
        for (s = 1; s <= n; s++) check(segs[s], start)
      }
    ' "$f")
    if [ -n "$out" ]; then
      printf '%s\n' "$out" | while IFS= read -r l; do printf 'check-supply-chain: %s:%s\n' "$f" "$l" >&2; done
      bad_count=$((bad_count + $(printf '%s\n' "$out" | wc -l | tr -d ' ')))
    fi
  done
}

# Dependabot: every ecosystem entry carries a cooldown of at least the seeded 7 days, so a fresh release waits before it is proposed.
dependabot_cooldown() {
  local f=.github/dependabot.yml out
  if [ ! -f "$f" ]; then return 0; fi
  out=$(awk -v floor="$cooldown_floor" '
    function close_entry() {
      if (!inentry) return
      if (days < 0) print ent ": ecosystem entry has no cooldown default-days. Add cooldown: { default-days: " floor " }."
      else if (days + 0 < floor) print ent ": cooldown default-days is " days ", below the floor of " floor ". Set default-days: " floor " or higher."
      inentry = 0
    }
    { sub(/\r$/, "") }
    /^[[:space:]]*#/ { next }
    /^[[:space:]]*-[[:space:]]+package-ecosystem:/ { close_entry(); inentry = 1; ent = NR; days = -1 }
    inentry && match($0, /default-days:[[:space:]]*["'\'']?[0-9]+/) {
      v = substr($0, RSTART, RLENGTH); sub(/^[^:]*:[[:space:]]*["'\'']?/, "", v); days = v
    }
    END { close_entry() }
  ' "$f")
  if [ -n "$out" ]; then
    printf '%s\n' "$out" | while IFS= read -r l; do printf 'check-supply-chain: %s:%s\n' "$f" "$l" >&2; done
    bad_count=$((bad_count + $(printf '%s\n' "$out" | wc -l | tr -d ' ')))
  fi
}

# A uv.lock cut short, or written before a dependency was added, would audit only what is left. Accepted: a 0-byte lock (the deps gate reads requirements.txt), else every name a package entry depends on has its own entry (uv writes entries by name, so a cut keeps only the early ones) and, when pyproject.toml declares dependencies, the lock lists another package, with the project's own entry and its [package.metadata] when pyproject.toml has [project]. Root uv.lock only.
pyproject_declares_deps() {
  awk '
    { sub(/\r$/, ""); line = $0; sub(/^[ \t]+/, "", line) }
    line ~ /^#/ { next }
    open {
      if (line ~ /["\047]/) { found = 1; exit }
      if (line ~ /\]/) open = 0
      next
    }
    line ~ /^\[[^=]*\][ \t]*(#.*)?$/ { section = line; sub(/#.*$/, "", section); gsub(/[ \t]/, "", section); next }
    line == "" { next }
    {
      eq = index(line, "="); if (!eq) next
      key = substr(line, 1, eq - 1); gsub(/[ \t]/, "", key)
      val = substr(line, eq + 1); sub(/#[^"\047]*$/, "", val)
      wanted = (section == "[project]" && key ~ /^(dependencies|optional-dependencies)$/) ||
               (section == "" && key ~ /^project\.(dependencies|optional-dependencies)/) ||
               section ~ /^\[(project\.optional-dependencies|dependency-groups)\]$/ ||
               (section == "[tool.uv]" && key == "dev-dependencies")
      if (section == "[project]" && key == "dynamic" && val ~ /dependencies/) { found = 1; exit }
      if (!wanted) next
      if (val ~ /["\047]/) { found = 1; exit }
      if (val !~ /\]/) open = 1
    }
    END { exit found ? 0 : 1 }
  ' "$1"
}
uv_lock_complete() {
  local state others root rootmeta missing
  [ -s uv.lock ] || return 0
  state=$(awk '
    function close_pkg() { if (inpkg) { if (own) { root = 1; if (meta) rootmeta = 1 } else others++ } inpkg = 0; own = 0; meta = 0; inmeta = 0 }
    { sub(/\r$/, "") }
    /^\[\[package\]\]$/ { close_pkg(); inpkg = 1; next }
    /^\[\[?[a-z]/ && !/^\[package\./ { close_pkg(); next }
    !inpkg { next }
    /^\[package\./ { inmeta = /^\[package\.metadata[].]/; if (inmeta) meta = 1; next }
    inmeta { next }
    /^name = "[^"]*"$/ { split($0, part, "\""); listed[part[2]] = 1; next }
    /^source = \{ (virtual|editable) = "\." \}$/ { own = 1 }
    {
      rest = $0
      while (match(rest, /\{ name = "[^"]*"/)) {
        split(substr(rest, RSTART, RLENGTH), part, "\""); wanted[part[2]] = 1
        rest = substr(rest, RSTART + RLENGTH)
      }
    }
    END {
      close_pkg()
      first = ""
      for (n in wanted) if (!(n in listed) && (first == "" || n < first)) first = n
      print others + 0, root + 0, rootmeta + 0, first
    }
  ' uv.lock) || { bad "uv.lock: cannot be read. Run uv lock and commit it"; return 0; }
  # shellcheck disable=SC2086 # three numbers and at most one package name from the awk above
  set -- $state
  others=$1 root=$2 rootmeta=$3 missing=${4:-}
  if [ -n "$missing" ]; then
    bad "uv.lock: a package depends on \"$missing\" but the lock has no entry for it (cut short or edited). Run uv lock and commit it"
    return 0
  fi
  if [ ! -f pyproject.toml ]; then
    [ "$others" -gt 0 ] || bad "uv.lock: it lists no package and there is no pyproject.toml. Run uv lock in the project folder, or delete the stray uv.lock"
    return 0
  fi
  pyproject_declares_deps pyproject.toml || return 0
  # uv always writes the entry of a [project], so a lock without it, or without its metadata, was cut before it.
  if [ "$others" -gt 0 ] && { [ "$rootmeta" -eq 1 ] || { [ "$root" -eq 0 ] && ! grep -q '^[[:space:]]*\[[[:space:]]*project[[:space:]]*\]' pyproject.toml; }; }; then return 0; fi
  bad "uv.lock: pyproject.toml declares dependencies but the lock does not list them (cut short or out of date). Run uv lock and commit it"
}

# --list-excludes: prints each minimumReleaseAgeExclude entry of pnpm-workspace.yaml, one per line, for the adopt step to record. Exits 1 and prints nothing to record when an entry or a placement cannot be held to the allow-list.
list_excludes() {
  local ws=pnpm-workspace.yaml scan kind val where rc=0 out=""
  for where in $(exclude_elsewhere); do
    echo "check-supply-chain: $where sets minimumReleaseAgeExclude; move the entries to $ws first" >&2
    rc=1
  done
  if [ -f "$ws" ] && grep -q "$cr" "$ws"; then
    echo "check-supply-chain: $ws has CRLF line endings, which the checks cannot read. Convert it to LF (dos2unix $ws) first" >&2
    rc=1
  elif [ -f "$ws" ]; then
    scan=$(ws_lines "$ws" | exclude_scan)
    # A dated entry must never be recorded: the recorded list has no expiry.
    local dated=""
    if [ -L "$fast_lane" ] || { [ -e "$fast_lane" ] && { [ ! -f "$fast_lane" ] || [ ! -r "$fast_lane" ]; }; }; then
      echo "check-supply-chain: $fast_lane is not a readable regular file; fix it first" >&2
      rc=1
    else
      dated=$(fast_lane_names "$fast_lane")
    fi
    while IFS="$tab" read -r kind val nr; do
      case "$kind" in
        E) [ "$(printf '%s\n' "$dated" | grep -cxF -- "$val")" -ne 0 ] || out="$out$val$NL" ;;
        X) echo "check-supply-chain: $ws: $val" >&2; rc=1 ;;
      esac
    done <<EOF
$scan
EOF
  fi
  if [ "$rc" -eq 0 ]; then printf '%s' "$out"; fi
  return "$rc"
}

if [ "${1-}" = --list-excludes ]; then
  list_excludes
  exit $?
fi

# --check-fast-lane <file> <name in messages>: judges the lines alone, for the ratchet's run before a push.
if [ "${1-}" = --check-fast-lane ]; then
  fast_lane_read "${2:?}" "${3:?}"
  [ "$bad_count" -eq 0 ] || exit 1
  echo "check-supply-chain: fast-lane lines ok"
  exit 0
fi

pnpm_settings
registry_hosts
uv_lock_complete
python_hashes
frozen_installs
dependabot_cooldown

if [ "$bad_count" -ne 0 ]; then exit 1; fi
echo "check-supply-chain: ok"
