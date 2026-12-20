#!/usr/bin/env bats
# Self-tests for utils/monkey.sh, using a stub in place of git-secret.
# Run: vendor/bats-core/bin/bats utils/monkey/selftest.bats

setup() {
  # shellcheck source=utils/monkey.sh
  source "$BATS_TEST_DIRNAME/../monkey.sh"
  monkey_setup_root
}

teardown() {
  MONKEY_KEEP=0 monkey_cleanup > /dev/null
}

# stub <bash code>: makes the stub that stands in for git-secret
stub() {
  local path="$MONKEY_ROOT/state/stub"
  printf '#!/usr/bin/env bash\n%s\n' "$1" > "$path"
  chmod +x "$path"
  MONKEY_GIT_SECRET="$path"
}

# run_stub <label> [args...]: runs the stub as one case
run_stub() {
  local label="$1"
  shift
  monkey_case_begin
  monkey_run "$label" "$MONKEY_GIT_SECRET" "$@"
}

fail_count() {
  wc -l < "$MONKEY_FAILS" | tr -d ' '
}

@test "harmless command passes" {
  stub 'exit 0'
  run_stub ok
  [ "$(fail_count)" -eq 0 ]
}

@test "ordinary error exit is not a failure" {
  stub 'echo "git-secret: abort: no such file" >&2; exit 1'
  run_stub ordinary
  [ "$(fail_count)" -eq 0 ]
}

@test "detects bash error" {
  stub 'echo "line 3: x: unbound variable" >&2; exit 1'
  run_stub unbound
  [ "$(fail_count)" -eq 1 ]
  grep -q '^monkey: FAIL: bash_errors: unbound: ' "$MONKEY_FAILS"
}

@test "detects crash exit" {
  stub 'exit 127'
  run_stub crash
  grep -q '^monkey: FAIL: exit_code: crash: ' "$MONKEY_FAILS"
}

@test "detects hang" {
  MONKEY_TIMEOUT=1
  stub 'sleep 5'
  run_stub hang
  grep -q '^monkey: FAIL: timeout: hang: ' "$MONKEY_FAILS"
  ! grep -q 'exit_code' "$MONKEY_FAILS"
}

@test "detects write outside repo" {
  stub 'touch ../../outside/x'
  run_stub escape
  grep -q '^monkey: FAIL: outside: escape: ' "$MONKEY_FAILS"
}

@test "detects change to a file outside repo" {
  printf 'before\n' > "$MONKEY_ROOT/home/existing"
  sleep 1
  stub 'printf after > ../../home/existing'
  run_stub modify
  grep -q '^monkey: FAIL: outside: modify: ' "$MONKEY_FAILS"
}

@test "writes inside the repo are fine" {
  stub 'touch inside; mkdir -p sub; touch sub/file'
  run_stub inside
  [ "$(fail_count)" -eq 0 ]
}

@test "detects leftover tmp file" {
  stub 'touch "$TMPDIR/_git_secret.abc"'
  run_stub tmp
  grep -q '^monkey: FAIL: tmpfiles: tmp: ' "$MONKEY_FAILS"
}

@test "failure line is one line for newline input" {
  stub 'exit 127'
  run_stub newline $'a\nb'
  [ "$(fail_count)" -eq 1 ]
  grep -qF "\$'a\\nb'" "$MONKEY_FAILS"
}

@test "command line in failure can be re-run" {
  stub 'exit 127'
  run_stub rerun 'a b' "it's"
  line=$(cat "$MONKEY_FAILS")
  cmd="${line#monkey: FAIL: exit_code: rerun: }"
  eval "set -- $cmd"
  [ "$#" -eq 3 ]
  [ "$2" = 'a b' ]
  [ "$3" = "it's" ]
}

@test "cases are isolated" {
  mkdir "$MONKEY_ROOT/template/.gitsecret"
  stub 'rm -rf .gitsecret'
  run_stub first
  stub 'test -d .gitsecret || exit 200'
  run_stub second
  [ "$(fail_count)" -eq 0 ]
}

@test "counts cases" {
  stub 'exit 0'
  run_stub one
  run_stub two
  [ "$MONKEY_COUNT" -eq 2 ]
}

@test "temp root removed" {
  root="$MONKEY_ROOT"
  monkey_cleanup
  [ ! -d "$root" ]
}

@test "temp root kept with MONKEY_KEEP=1" {
  root="$MONKEY_ROOT"
  run env MONKEY_KEEP=1 bash -c "source '$BATS_TEST_DIRNAME/../monkey.sh'; MONKEY_ROOT='$root'; monkey_cleanup"
  [ -d "$root" ]
  [ "$output" = "monkey: kept: $root" ]
}

@test "timeout works without the timeout command" {
  MONKEY_TIMEOUT=1
  PATH="$MONKEY_ROOT/state/bin:/usr/bin:/bin"
  stub 'sleep 5'
  run_stub perl-timeout
  if command -v timeout > /dev/null; then skip "a timeout command is in /usr/bin or /bin"; fi
  grep -q '^monkey: FAIL: timeout: perl-timeout: ' "$MONKEY_FAILS"
}

@test "temp root is short enough for gpg's sockets" {
  # gpg puts a socket in .gitsecret/keys; macOS limits socket paths to 104 bytes
  path="$MONKEY_ROOT/cases/99999/.gitsecret/keys/S.gpg-agent.extra"
  [ "${#path}" -le 104 ]
}

@test "inputs load" {
  # shellcheck source=utils/monkey/inputs.sh
  source "$BATS_TEST_DIRNAME/inputs.sh"
  [ "${#MONKEY_INPUTS[@]}" -ge 60 ]
  for want in '' '-' '--' '-e' $'a\nb' '../x' '@OUTSIDE@/x'; do
    found=0
    for i in "${MONKEY_INPUTS[@]}"; do [ "$i" = "$want" ] && found=1; done
    [ "$found" -eq 1 ] || { echo "missing: $(printf %q "$want")"; false; }
  done
}

@test "expand replaces token" {
  [ "$(monkey_expand '@OUTSIDE@/x')" = "$MONKEY_ROOT/outside/x" ]
  [ "$(monkey_expand 'a@OUTSIDE@b@OUTSIDE@')" = "a$MONKEY_ROOT/outsideb$MONKEY_ROOT/outside" ]
  [ "$(monkey_expand $'plain\nline')" = $'plain\nline' ]
}

# log_stub: a stub that records each call's arguments, one line per call
log_stub() {
  MONKEY_LOG="$MONKEY_ROOT/state/calls"
  : > "$MONKEY_LOG"
  stub "printf '%q ' \"\$@\" >> '$MONKEY_LOG'; echo >> '$MONKEY_LOG'; $1"
}

@test "filenames case passes the name as one argument" {
  log_stub 'exit 0'
  MONKEY_INPUTS=($'a b\nc')
  monkey_cases_filenames
  grep -qxF "add -- \$'a b\\nc' " "$MONKEY_LOG"
}

@test "-c limits to one command" {
  log_stub 'exit 0'
  MONKEY_INPUTS=(x '-e')
  MONKEY_ONLY=cat
  monkey_cases_all
  [ -s "$MONKEY_LOG" ]
  ! grep -v '^cat ' "$MONKEY_LOG"
}

@test "-g limits to one generator" {
  log_stub 'exit 0'
  MONKEY_INPUTS=(x)
  MONKEY_GENERATOR=keys
  monkey_cases_all
  [ "$(wc -l < "$MONKEY_LOG")" -eq 3 ]
}

@test "random mode is reproducible" {
  log_stub 'exit 0'
  MONKEY_INPUTS=(a b c d e f g)
  monkey_cases_random 7 20
  cp "$MONKEY_LOG" "$MONKEY_ROOT/state/first"
  : > "$MONKEY_LOG"
  monkey_cases_random 7 20
  [ "$(wc -l < "$MONKEY_LOG")" -eq 20 ]
  cmp "$MONKEY_LOG" "$MONKEY_ROOT/state/first"
}

@test "roundtrip check detects a changed file" {
  stub 'if [ "$1" = reveal ]; then for f in monkey-*; do :; done; for f in empty binary no-newline big; do printf changed > "monkey-$f"; done; fi'
  monkey_cases_contents
  grep -q '^monkey: FAIL: roundtrip: contents/' "$MONKEY_FAILS"
}

@test "roundtrip check passes when the file comes back the same" {
  stub 'case "$1" in hide) mkdir -p ../../state/saved; cp monkey-* ../../state/saved/;; reveal) cp ../../state/saved/monkey-* .;; esac'
  monkey_cases_contents
  ! grep -q 'roundtrip' "$MONKEY_FAILS"
}

@test "contents case keeps the encrypted files" {
  stub 'names="monkey-empty monkey-binary monkey-no-newline monkey-big"
case "$1" in
  hide) for f in $names; do touch "$f.secret"; done;;
  reveal) for f in $names; do [ -f "$f.secret" ] && cp "../../state/orig.d/$f" .; done;;
esac'
  monkey_cases_contents
  ! grep -q 'roundtrip' "$MONKEY_FAILS"
}

@test "-d cases don't count gpg's files in that dir as outside" {
  stub 'if [ "$2" = -d ]; then touch ../../outside/gpg-file; fi'
  MONKEY_INPUTS=('@OUTSIDE@')
  monkey_cases_option_values
  ! grep -q 'outside' "$MONKEY_FAILS"
}

@test "inputs include an arithmetic subscript that runs a command" {
  source "$BATS_TEST_DIRNAME/inputs.sh"
  found=0
  for i in "${MONKEY_INPUTS[@]}"; do [ "$i" = 'x[$(touch @OUTSIDE@/pwned-arith)]' ] && found=1; done
  [ "$found" -eq 1 ]
}

@test "commands run in their own session, away from the terminal" {
  stub "ps -o tty= -p \$\$ > '$MONKEY_ROOT/state/tty'; ps -o pgid= -p \$\$ > '$MONKEY_ROOT/state/pgid'"
  run_stub session
  [ "$(tr -d ' ' < "$MONKEY_ROOT/state/pgid")" != "$(ps -o pgid= -p $$ | tr -d ' ')" ]
  # no controlling terminal: ps shows ?? on macOS, ? on Linux
  [[ "$(tr -d ' ' < "$MONKEY_ROOT/state/tty")" == '?'* ]]
}

@test "timeout kills the command's children too" {
  MONKEY_TIMEOUT=1
  stub "sleep 30 & echo \$! > '$MONKEY_ROOT/state/child'; wait"
  run_stub children
  grep -q '^monkey: FAIL: timeout: children: ' "$MONKEY_FAILS"
  sleep 1
  ! kill -0 "$(cat "$MONKEY_ROOT/state/child")" 2> /dev/null
}

@test "-d cases skip absolute paths outside the temp root" {
  log_stub 'exit 0'
  MONKEY_INPUTS=('/' '//' '@OUTSIDE@/x')
  monkey_cases_option_values
  ! grep -E -- "-d / |-d // " "$MONKEY_LOG" || false
  grep -qF -- "-d $MONKEY_ROOT/outside/x " "$MONKEY_LOG"
}

@test "refuses to run as root" {
  run bash -c "source '$BATS_TEST_DIRNAME/../monkey.sh'; monkey_uid() { echo 0; }; MONKEY_GIT_SECRET=/nonexistent; monkey_main"
  [ "$status" -eq 2 ]
  [[ "$output" == *"don't run as root"* ]]
}

@test "monkey_run stops if the temp root is unset" {
  run bash -c "source '$BATS_TEST_DIRNAME/../monkey.sh'; rm() { echo \"rm \$*\" >> '$MONKEY_ROOT/state/rm-calls'; }; MONKEY_ROOT=; MONKEY_CASE=/nonexistent; monkey_run x true"
  [ "$status" -ne 0 ]
  [ ! -s "$MONKEY_ROOT/state/rm-calls" ]
}

@test "unicode inputs are real characters under bash 3.2" {
  run /bin/bash -c "source '$BATS_TEST_DIRNAME/inputs.sh'; for i in \"\${MONKEY_INPUTS[@]}\"; do case \"\$i\" in *'\\u'*) echo \"literal: \$i\"; esac; done"
  [ -z "$output" ]
}
