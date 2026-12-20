#!/usr/bin/env bash
# Monkey test for git-secret: runs its commands with nasty inputs and reports
# runtime errors. It's an on-demand bug hunt, not part of `make test`; once
# its findings are fixed, the inputs and checks can move into a bats test.
#
# Usage: utils/monkey.sh [-c command] [-g generator] [-s seed -n count] [-k]
#   -c command    only run cases for this git-secret command
#   -g generator  only run one kind of case: option_values, unknown_options,
#                 keys, filenames, contents, env, places
#   -s, -n        also run <count> random cases, reproducible from <seed>
#   -k            keep the temp dir, to look at failed cases
# Build first with `make build`. MONKEY_TIMEOUT sets seconds per command (20).
#
# Everything happens in one temp dir: HOME, GNUPGHOME, TMPDIR and the repos.
# Your own keyring and home dir are never used. The test keys come from
# tests/fixtures/gpg. Each case runs in a fresh copy of a template repo.
#
# A case fails if git-secret:
#   bash_errors  prints a bash error (unbound variable, syntax error, ...)
#   exit_code    exits with 126 or higher, other than a timeout
#   timeout      runs longer than MONKEY_TIMEOUT (stdin is /dev/null)
#   outside      creates or changes files outside the case's repo
#   tmpfiles     leaves _git_secret.* temp files behind
#   roundtrip    reveals a file that differs from what was hidden
# Each failure prints `monkey: FAIL: <check>: <label>: <command>`, with the
# command quoted so it can be run again. Exit status is 1 if any case failed.

MONKEY_REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
MONKEY_GIT_SECRET="${MONKEY_GIT_SECRET:-$MONKEY_REPO_ROOT/git-secret}"
MONKEY_COMMANDS=(add cat changes clean hide init list remove removeperson reveal tell usage whoknows)
MONKEY_GENERATORS=(option_values unknown_options keys filenames contents env places)
MONKEY_ENV_VARS=(SECRETS_DIR SECRETS_EXTENSION SECRETS_VERBOSE SECRETS_PINENTRY SECRETS_GPG_ARMOR)
MONKEY_PASS=user1pass  # passphrase of the template repo's key
MONKEY_ONLY=""
MONKEY_GENERATOR=""
# shellcheck source=utils/monkey/inputs.sh
source "$MONKEY_REPO_ROOT/utils/monkey/inputs.sh"
MONKEY_BASH_ERRORS='unbound variable|syntax error|command not found|bad substitution|ambiguous redirect'


function monkey_expand {
  # Prints the input with @OUTSIDE@ replaced by the watched outside dir.
  printf '%s' "${1//@OUTSIDE@/$MONKEY_ROOT/outside}"
}


function monkey_setup_root {
  # Under /tmp, not $TMPDIR: macOS's $TMPDIR is long, and gpg puts a socket
  # in .gitsecret/keys, whose path must fit in 104 bytes.
  MONKEY_ROOT=$(mktemp -d /tmp/monkey.XXXXXX) || exit 1
  local dir
  for dir in home gnupg tmp outside template cases state; do
    mkdir "$MONKEY_ROOT/$dir"
  done
  chmod 700 "$MONKEY_ROOT/gnupg"

  export HOME="$MONKEY_ROOT/home"
  export GNUPGHOME="$MONKEY_ROOT/gnupg"
  export TMPDIR="$MONKEY_ROOT/tmp"
  export GIT_CONFIG_NOSYSTEM=1
  export GIT_AUTHOR_NAME=monkey GIT_AUTHOR_EMAIL=monkey@example.com
  export GIT_COMMITTER_NAME=monkey GIT_COMMITTER_EMAIL=monkey@example.com
  unset SECRETS_DIR SECRETS_EXTENSION SECRETS_VERBOSE SECRETS_PINENTRY \
    SECRETS_GPG_ARMOR SECRETS_GPG_COMMAND

  MONKEY_FAILS="$MONKEY_ROOT/state/fails"
  : > "$MONKEY_FAILS"
  MONKEY_COUNT=0
  MONKEY_CASE_N=0
  MONKEY_CASE=""
  MONKEY_TIMEOUT="${MONKEY_TIMEOUT:-20}"
}


function monkey_import_keys {
  local user
  for user in user1 user2; do
    gpg --batch --quiet --pinentry-mode loopback --passphrase "${user}pass" \
      --import "$MONKEY_REPO_ROOT/tests/fixtures/gpg/$user@gitsecret.io/private.key" \
      2> /dev/null || return 1
  done
}


function monkey_make_template {
  (
    cd "$MONKEY_ROOT/template" &&
    git init -q &&
    "$MONKEY_GIT_SECRET" init > /dev/null &&
    "$MONKEY_GIT_SECRET" tell user1@gitsecret.io > /dev/null &&
    printf 'monkey\n' > plain.txt &&
    "$MONKEY_GIT_SECRET" add plain.txt > /dev/null &&
    "$MONKEY_GIT_SECRET" hide > /dev/null
  ) 2> "$MONKEY_ROOT/state/template.err" || return 1
  # stop its gpg-agent, so the agent's sockets aren't copied into each case
  monkey_stop_agents "$MONKEY_ROOT/template"
  rm -f "$MONKEY_ROOT"/template/.gitsecret/keys/S.*
}


function monkey_case_begin {
  # Starts a case in a fresh copy of the template repo. The previous case's
  # copy is removed if nothing failed in it.
  if [[ -n "$MONKEY_CASE" ]]; then
    monkey_stop_agents "$MONKEY_CASE"
    if [[ "$MONKEY_CASE_FAILED" -eq 0 ]]; then
      chmod -R u+rwX "$MONKEY_CASE" 2> /dev/null
      rm -rf "$MONKEY_CASE"
    fi
  fi
  MONKEY_CWD=""
  MONKEY_CASE_N=$((MONKEY_CASE_N + 1))
  MONKEY_CASE="$MONKEY_ROOT/cases/$MONKEY_CASE_N"
  MONKEY_CASE_FAILED=0
  cp -R "$MONKEY_ROOT/template" "$MONKEY_CASE"
}


function monkey_stop_agents {
  # Stops gpg-agents that git-secret started for keyrings under <dir>.
  pkill -f "gpg-agent.*--homedir $1/" > /dev/null 2>&1 || true
  return 0
}


function monkey_timeout {
  # monkey_timeout <secs> <command...>: runs the command in its own session,
  # so it has no terminal and a passphrase prompt fails instead of waiting
  # on yours. On timeout, kills its whole process group and exits 142.
  local secs="$1"
  shift
  perl -e '
    use POSIX ();
    my $secs = shift;
    my $pid = fork;
    die "monkey: fork: $!\n" unless defined $pid;
    if ($pid == 0) { POSIX::setsid(); exec @ARGV or exit 127; }
    $SIG{ALRM} = sub { kill "TERM", -$pid; sleep 1; kill "KILL", -$pid; exit 142 };
    alarm $secs;
    waitpid $pid, 0;
    my $status = $?;
    alarm 0;
    kill "TERM", -$pid;
    exit($status & 127 ? 128 + ($status & 127) : $status >> 8);
  ' "$secs" "$@"
}


function monkey_snapshot {
  # Lists everything under the temp root except the current case, gpg's
  # home, the temp dir and our own state, so changes outside the case show.
  find "$MONKEY_ROOT" \
    \( -path "$MONKEY_CASE" -o -path "$MONKEY_ROOT/gnupg" \
       -o -path "$MONKEY_ROOT/tmp" -o -path "$MONKEY_ROOT/state" \) -prune \
    -o "$@" -print0
}


function monkey_check_bash_errors {
  grep -Eq "$MONKEY_BASH_ERRORS" "$3" && return 1
  return 0
}


function monkey_check_timeout {
  [[ "$2" -eq 124 || "$2" -eq 142 ]] && return 1
  return 0
}


function monkey_check_exit_code {
  [[ "$2" -ge 126 && "$2" -ne 142 ]] && return 1
  return 0
}


function monkey_check_outside {
  local state="$MONKEY_ROOT/state"
  monkey_snapshot | sort -z > "$state/after"
  cmp -s "$state/before" "$state/after" || return 1
  [[ -z "$(monkey_snapshot -newer "$state/stamp" | tr -d '\0')" ]] || return 1
  return 0
}


function monkey_check_tmpfiles {
  [[ -z "$(find "$MONKEY_ROOT/tmp" -name '_git_secret.*' -print)" ]] || return 1
  return 0
}


function monkey_fail {
  # monkey_fail <check> <label> <command...>
  local check="$1" label="$2"
  shift 2
  local cmd
  printf -v cmd '%q ' "$@"
  printf 'monkey: FAIL: %s: %s: %s\n' "$check" "$label" "${cmd% }" | tee -a "$MONKEY_FAILS"
  MONKEY_CASE_FAILED=1
}


function monkey_run {
  # monkey_run <label> <program> [args...]: runs it in the current case
  # and checks the result.
  local label="$1"
  shift
  local state="$MONKEY_ROOT/state"
  MONKEY_COUNT=$((MONKEY_COUNT + 1))

  monkey_snapshot | sort -z > "$state/before"
  sleep 0.01
  touch "$state/stamp"

  local code=0
  ( cd "${MONKEY_CWD:-$MONKEY_CASE}" && monkey_timeout "$MONKEY_TIMEOUT" "$@" ) \
    < /dev/null > "$state/stdout" 2> "$state/stderr" || code=$?

  local check
  for check in bash_errors timeout exit_code outside tmpfiles; do
    [[ "$check" == outside && "${MONKEY_SKIP_OUTSIDE:-0}" -eq 1 ]] && continue
    if ! "monkey_check_$check" "$MONKEY_CASE" "$code" "$state/stderr"; then
      monkey_fail "$check" "$label" "$@"
    fi
  done
  rm -rf "${MONKEY_ROOT:?}/tmp/"* "$MONKEY_ROOT"/tmp/.[!.]* 2> /dev/null
  MONKEY_LAST_CODE="$code"
  return 0
}


function monkey_selected {
  # monkey_selected <command>: true unless -c picked another command
  [[ -z "$MONKEY_ONLY" || "$MONKEY_ONLY" == "$1" ]]
}


function monkey_gs {
  # monkey_gs <label> <command> [args...]: runs git-secret <command> as a
  # step of the current case, if -c allows that command
  local label="$1"
  shift
  if ! monkey_selected "$1"; then
    MONKEY_LAST_CODE=skipped
    return 0
  fi
  monkey_run "$label" "$MONKEY_GIT_SECRET" "$@"
}


function monkey_check_roundtrip {
  # monkey_check_roundtrip <label> <original copy> <file> <reveal args...>
  local label="$1" orig="$2" file="$3"
  shift 3
  cmp -s "$orig" "$MONKEY_CASE/$file" && return 0
  monkey_fail roundtrip "$label" "$MONKEY_GIT_SECRET" "$@"
  return 0
}


function monkey_safe_homedir {
  # monkey_safe_homedir <dir>: false for an absolute dir outside the temp
  # root, where gpg would write its keyring if it could (`-d /` as root).
  [[ "$1" != /* || "$1" == "$MONKEY_ROOT"/* ]]
}


function monkey_uid {
  id -u
}


function monkey_cases_option_values {
  local in cmd
  for in in "${MONKEY_INPUTS[@]}"; do
    in=$(monkey_expand "$in")
    for cmd in cat changes reveal; do
      if monkey_safe_homedir "$in"; then
        monkey_case_begin
        # -d names gpg's home dir, so gpg may rightly write there
        MONKEY_SKIP_OUTSIDE=1
        monkey_gs "option_values/$cmd-d" "$cmd" -d "$in" -p "$MONKEY_PASS" plain.txt
        MONKEY_SKIP_OUTSIDE=0
      fi
      monkey_case_begin
      monkey_gs "option_values/$cmd-p" "$cmd" -p "$in" plain.txt
    done
    monkey_safe_homedir "$in" || continue
    monkey_case_begin
    MONKEY_SKIP_OUTSIDE=1
    monkey_gs "option_values/tell-d" tell -d "$in" user2@gitsecret.io
    MONKEY_SKIP_OUTSIDE=0
  done
  return 0
}


function monkey_cases_unknown_options {
  local in cmd
  for in in "${MONKEY_INPUTS[@]}"; do
    in=$(monkey_expand "$in")
    for cmd in "${MONKEY_COMMANDS[@]}"; do
      monkey_selected "$cmd" || continue
      monkey_case_begin
      monkey_gs "unknown_options/$cmd" "$cmd" "$in"
    done
  done
  return 0
}


function monkey_cases_keys {
  local in cmd
  for in in "${MONKEY_INPUTS[@]}"; do
    in=$(monkey_expand "$in")
    for cmd in tell removeperson whoknows; do
      monkey_selected "$cmd" || continue
      monkey_case_begin
      monkey_gs "keys/$cmd" "$cmd" "$in"
    done
  done
  return 0
}


function monkey_cases_filenames {
  # Makes a file named after each input, then runs the file commands on it.
  # `--` keeps names like -v from being read as options.
  local in state="$MONKEY_ROOT/state" add_code hide_code hidden
  for in in "${MONKEY_INPUTS[@]}"; do
    in=$(monkey_expand "$in")
    monkey_case_begin
    (
      cd "$MONKEY_CASE" &&
      mkdir -p -- "$(dirname -- "$in")" &&
      printf 'monkey %s\n' "$in" > "$in"
    ) 2> /dev/null || continue
    cp -- "$MONKEY_CASE/$in" "$state/orig" 2> /dev/null || cp -- "$in" "$state/orig" 2> /dev/null

    monkey_gs filenames/add add -- "$in"
    add_code="$MONKEY_LAST_CODE"
    monkey_gs filenames/hide hide
    hide_code="$MONKEY_LAST_CODE"
    hidden=0
    [[ "$add_code" == 0 && "$hide_code" == 0 && "$in" != /* ]] && hidden=1
    [[ "$hidden" -eq 1 ]] && rm -f -- "$MONKEY_CASE/$in"
    monkey_gs filenames/reveal reveal -f -p "$MONKEY_PASS" -- "$in"
    if [[ "$hidden" -eq 1 && "$MONKEY_LAST_CODE" != skipped ]]; then
      monkey_check_roundtrip filenames/reveal "$state/orig" "$in" reveal -f -p "$MONKEY_PASS" -- "$in"
    fi
    monkey_gs filenames/cat cat -p "$MONKEY_PASS" -- "$in"
    monkey_gs filenames/changes changes -p "$MONKEY_PASS" -- "$in"
    monkey_gs filenames/remove remove -c -- "$in"
    monkey_gs filenames/list list
    monkey_gs filenames/clean clean
  done
  return 0
}


function monkey_cases_contents {
  # Hides and reveals files with odd contents; they must come back the same.
  local state="$MONKEY_ROOT/state" f n bytes
  monkey_case_begin
  mkdir -p "$state/orig.d"
  : > "$state/orig.d/monkey-empty"
  # every byte value 0-255, 16 times (4 KB); the format string is the data
  bytes=$(printf '\\%03o' $(seq 0 255))
  # shellcheck disable=SC2059
  for (( n = 0; n < 16; n++ )); do printf "$bytes"; done > "$state/orig.d/monkey-binary"
  printf 'no newline' > "$state/orig.d/monkey-no-newline"
  # about 5 MB
  for (( n = 0; n < 1300; n++ )); do
    cat "$state/orig.d/monkey-binary"
  done > "$state/orig.d/monkey-big"
  cp "$state/orig.d/"monkey-* "$MONKEY_CASE/"

  monkey_gs contents/add add monkey-empty monkey-binary monkey-no-newline monkey-big
  monkey_gs contents/hide hide
  for f in empty binary no-newline big; do rm -f "$MONKEY_CASE/monkey-$f"; done
  monkey_gs contents/reveal reveal -p "$MONKEY_PASS"
  [[ "$MONKEY_LAST_CODE" == skipped ]] && return 0
  for f in empty binary no-newline big; do
    monkey_check_roundtrip contents/reveal "$state/orig.d/monkey-$f" "monkey-$f" reveal -p "$MONKEY_PASS"
  done
  return 0
}


function monkey_cases_env {
  local in var
  for var in "${MONKEY_ENV_VARS[@]}"; do
    for in in "${MONKEY_INPUTS[@]}"; do
      in=$(monkey_expand "$in")
      monkey_case_begin
      monkey_selected hide && monkey_run "env/$var/hide" env "$var=$in" "$MONKEY_GIT_SECRET" hide
      monkey_selected reveal && monkey_run "env/$var/reveal" env "$var=$in" "$MONKEY_GIT_SECRET" reveal -f -p "$MONKEY_PASS"
      monkey_selected list && monkey_run "env/$var/list" env "$var=$in" "$MONKEY_GIT_SECRET" list
    done
  done
  return 0
}


function monkey_cases_places {
  # Runs commands from a subdir, without .gitsecret, and outside any repo.
  local place cmd
  for place in subdir no-gitsecret no-repo; do
    for cmd in list hide reveal add tell whoknows changes cat; do
      monkey_selected "$cmd" || continue
      monkey_case_begin
      case "$place" in
        subdir) mkdir "$MONKEY_CASE/sub"; MONKEY_CWD="$MONKEY_CASE/sub";;
        no-gitsecret) rm -rf "$MONKEY_CASE/.gitsecret";;
        no-repo) rm -rf "$MONKEY_CASE/.git" "$MONKEY_CASE/.gitsecret";;
      esac
      case "$cmd" in
        add) monkey_gs "places/$place/$cmd" add plain.txt;;
        tell) monkey_gs "places/$place/$cmd" tell user2@gitsecret.io;;
        reveal|changes|cat) monkey_gs "places/$place/$cmd" "$cmd" -p "$MONKEY_PASS";;
        *) monkey_gs "places/$place/$cmd" "$cmd";;
      esac
    done
  done
  return 0
}


function monkey_rand {
  # monkey_rand <n>: sets MONKEY_R to a number from 0 to n-1, from
  # MONKEY_SEED. Our own generator, so a seed gives the same cases with any
  # version of bash.
  MONKEY_SEED=$(( (MONKEY_SEED * 1103515245 + 12345) % 2147483648 ))
  MONKEY_R=$(( (MONKEY_SEED / 65536) % $1 ))
}


function monkey_cases_random {
  # monkey_cases_random <seed> <count>: random commands, 1-3 random inputs,
  # sometimes a random env var. The same seed gives the same cases.
  local count="$2" n cmd k var val args
  MONKEY_SEED="$1"
  for (( n = 0; n < count; n++ )); do
    monkey_rand "${#MONKEY_COMMANDS[@]}"
    cmd="${MONKEY_COMMANDS[MONKEY_R]}"
    [[ -n "$MONKEY_ONLY" ]] && cmd="$MONKEY_ONLY"
    args=()
    monkey_rand 3
    for (( k = MONKEY_R + 1; k > 0; k-- )); do
      monkey_rand "${#MONKEY_INPUTS[@]}"
      args+=( "$(monkey_expand "${MONKEY_INPUTS[MONKEY_R]}")" )
    done
    monkey_case_begin
    monkey_rand 2
    if (( MONKEY_R )); then
      monkey_rand "${#MONKEY_ENV_VARS[@]}"
      var="${MONKEY_ENV_VARS[MONKEY_R]}"
      monkey_rand "${#MONKEY_INPUTS[@]}"
      val=$(monkey_expand "${MONKEY_INPUTS[MONKEY_R]}")
      monkey_run "random/$cmd" env "$var=$val" "$MONKEY_GIT_SECRET" "$cmd" "${args[@]}"
    else
      monkey_run "random/$cmd" "$MONKEY_GIT_SECRET" "$cmd" "${args[@]}"
    fi
  done
}


function monkey_cases_all {
  # Runs every generator, or only the one picked with -g.
  local gen
  for gen in "${MONKEY_GENERATORS[@]}"; do
    [[ -z "$MONKEY_GENERATOR" || "$MONKEY_GENERATOR" == "$gen" ]] || continue
    echo "monkey: running $gen cases" >&2
    "monkey_cases_$gen"
  done
}


function monkey_cleanup {
  [[ -n "${MONKEY_ROOT:-}" && -d "$MONKEY_ROOT" ]] || return 0
  GNUPGHOME="$MONKEY_ROOT/gnupg" gpgconf --kill gpg-agent > /dev/null 2>&1
  monkey_stop_agents "$MONKEY_ROOT"
  if [[ "${MONKEY_KEEP:-0}" -eq 1 ]]; then
    echo "monkey: kept: $MONKEY_ROOT"
  else
    chmod -R u+rwX "$MONKEY_ROOT" 2> /dev/null
    rm -rf "$MONKEY_ROOT"
  fi
}


function monkey_main {
  local seed="" count=0 opt
  OPTIND=1
  while getopts 'c:g:s:n:kh' opt; do
    case "$opt" in
      c) MONKEY_ONLY="$OPTARG";;
      g) MONKEY_GENERATOR="$OPTARG";;
      s) seed="$OPTARG";;
      n) count="$OPTARG";;
      k) MONKEY_KEEP=1;;
      h|*) sed -n '2,12s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 0;;
    esac
  done
  if [[ -n "$MONKEY_ONLY" && " ${MONKEY_COMMANDS[*]} " != *" $MONKEY_ONLY "* ]]; then
    echo "monkey: unknown command: $MONKEY_ONLY" >&2
    exit 2
  fi
  if [[ -n "$MONKEY_GENERATOR" && " ${MONKEY_GENERATORS[*]} " != *" $MONKEY_GENERATOR "* ]]; then
    echo "monkey: unknown generator: $MONKEY_GENERATOR (one of: ${MONKEY_GENERATORS[*]})" >&2
    exit 2
  fi

  if [[ "$(monkey_uid)" -eq 0 ]]; then
    echo "monkey: don't run as root: some cases point gpg at other dirs" >&2
    exit 2
  fi
  if [[ ! -x "$MONKEY_GIT_SECRET" ]]; then
    echo "monkey: no git-secret at $MONKEY_GIT_SECRET; run 'make build' first" >&2
    exit 2
  fi

  monkey_setup_root
  trap monkey_cleanup EXIT
  monkey_import_keys || { echo "monkey: couldn't import the test keys" >&2; exit 2; }
  monkey_make_template || {
    echo "monkey: couldn't make the template repo:" >&2
    cat "$MONKEY_ROOT/state/template.err" >&2
    exit 2
  }

  if [[ -z "$seed" || -n "$MONKEY_GENERATOR" ]]; then
    monkey_cases_all
  fi
  if [[ -n "$seed" ]]; then
    echo "monkey: running $count random cases, seed $seed" >&2
    monkey_cases_random "$seed" "$count"
  fi

  local fails
  fails=$(wc -l < "$MONKEY_FAILS" | tr -d ' ')
  echo "monkey: $MONKEY_COUNT cases, $fails failures"
  [[ "$fails" -eq 0 ]]
}


if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  monkey_main "$@"
fi
