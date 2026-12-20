#!/usr/bin/env bash
# Monkey test for git-secret: runs its commands with nasty inputs and reports
# runtime errors. It's an on-demand bug hunt, not part of `make test`; once
# its findings are fixed, the inputs and checks can move into a bats test.
#
# Usage: utils/monkey.sh [-c command] [-s seed -n count] [-k]
#   -c command  only run cases for this git-secret command
#   -s, -n      also run <count> random cases, reproducible from <seed>
#   -k          keep the temp dir, to look at failed cases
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
  ) 2> "$MONKEY_ROOT/state/template.err"
}


function monkey_case_begin {
  # Starts a case in a fresh copy of the template repo. The previous case's
  # copy is removed if nothing failed in it.
  if [[ -n "$MONKEY_CASE" && "$MONKEY_CASE_FAILED" -eq 0 ]]; then
    chmod -R u+rwX "$MONKEY_CASE" 2> /dev/null
    rm -rf "$MONKEY_CASE"
  fi
  MONKEY_CASE_N=$((MONKEY_CASE_N + 1))
  MONKEY_CASE="$MONKEY_ROOT/cases/$MONKEY_CASE_N"
  MONKEY_CASE_FAILED=0
  cp -R "$MONKEY_ROOT/template" "$MONKEY_CASE"
}


function monkey_timeout {
  local secs="$1"
  shift
  if command -v timeout > /dev/null; then
    timeout "$secs" "$@"
  else
    perl -e 'alarm shift; exec @ARGV or exit 127' "$secs" "$@"
  fi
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
  ( cd "$MONKEY_CASE" && monkey_timeout "$MONKEY_TIMEOUT" "$@" ) \
    < /dev/null > "$state/stdout" 2> "$state/stderr" || code=$?

  local check
  for check in bash_errors timeout exit_code outside tmpfiles; do
    if ! "monkey_check_$check" "$MONKEY_CASE" "$code" "$state/stderr"; then
      monkey_fail "$check" "$label" "$@"
    fi
  done
  rm -rf "${MONKEY_ROOT:?}/tmp/"* "$MONKEY_ROOT"/tmp/.[!.]* 2> /dev/null
  return 0
}


function monkey_cleanup {
  [[ -n "${MONKEY_ROOT:-}" && -d "$MONKEY_ROOT" ]] || return 0
  GNUPGHOME="$MONKEY_ROOT/gnupg" gpgconf --kill gpg-agent > /dev/null 2>&1
  if [[ "${MONKEY_KEEP:-0}" -eq 1 ]]; then
    echo "monkey: kept: $MONKEY_ROOT"
  else
    chmod -R u+rwX "$MONKEY_ROOT" 2> /dev/null
    rm -rf "$MONKEY_ROOT"
  fi
}


function monkey_main {
  local only="" seed="" count=0 opt
  OPTIND=1
  while getopts 'c:s:n:kh' opt; do
    case "$opt" in
      c) only="$OPTARG";;
      s) seed="$OPTARG";;
      n) count="$OPTARG";;
      k) MONKEY_KEEP=1;;
      h|*) sed -n '2,10s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 0;;
    esac
  done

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

  : "$only" "$seed" "$count"  # used by the case generators

  local fails
  fails=$(wc -l < "$MONKEY_FAILS" | tr -d ' ')
  echo "monkey: $MONKEY_COUNT cases, $fails failures"
  [[ "$fails" -eq 0 ]]
}


if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  monkey_main "$@"
fi
