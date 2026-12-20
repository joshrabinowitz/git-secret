#!/usr/bin/env bash
# Nasty inputs for utils/monkey.sh. Each is used as an option value, a key,
# a file name, an environment variable and so on.
# @OUTSIDE@ is replaced with a watched dir outside the repo, so an input
# that escapes the repo is caught. Bash strings can't hold NUL bytes.
# Some entries come from the Big List of Naughty Strings (MIT license),
# https://github.com/minimaxir/big-list-of-naughty-strings

# The inputs are meant to stay literal: no expansion, no tilde.
# shellcheck disable=SC2016,SC1003,SC2088
# shellcheck disable=SC2034  # used by utils/monkey.sh
MONKEY_INPUTS=(
  # empty and blank
  ''
  ' '
  '  '

  # leading dashes, which look like options
  '-'
  '--'
  '-e'
  '-n'
  '-v'
  '-h'
  '-rf'
  '--help'
  '-d'
  '-p'
  '-x-'

  # shell metacharacters: none of these should ever run
  '$(touch @OUTSIDE@/pwned-subst)'
  # runs if a value is used in bash arithmetic, as in [[ $x -ne 0 ]]
  'x[$(touch @OUTSIDE@/pwned-arith)]'
  '`touch @OUTSIDE@/pwned-backtick`'
  'a;touch @OUTSIDE@/pwned-semicolon'
  'a|cat'
  'a&b'
  'a>@OUTSIDE@/pwned-redirect'
  '$HOME'
  '${PATH}'
  '$1'
  '!!'

  # quotes and backslashes
  "'"
  '"'
  "it's"
  'a"b'
  '\'
  'a\b'
  '\n'

  # globs
  '*'
  '?'
  '[a]'
  '**/*'
  '{a,b}'

  # whitespace
  'a b'
  ' leading'
  'trailing '
  $'a\tb'
  $'a\nb'
  $'\n'
  $'a\rb'

  # control characters
  $'\x01'
  $'\x7f'
  $'\e[31mred\e[0m'
  $'\b'

  # unicode; written as UTF-8 bytes, since bash 3.2 has no \u
  'café'
  'naïve'
  '田中さん'
  'Ω≈ç√'
  $'\xe2\x80\xaeright-to-left'
  $'e\xcc\x81'
  '😍'
  $'\xef\xbb\xbfbom'
  $'\xe2\x80\x8bzero-width'

  # long
  "$(printf 'a%.0s' {1..300})"
  "$(printf 'b%.0s' {1..5000})"

  # paths
  '.'
  '..'
  '../x'
  '../../x'
  '@OUTSIDE@/x'
  'dir/'
  'dir/sub/file'
  '/'
  '//'
  '~'
  '~/x'
  './-e'

  # things that look like other values
  'user1@gitsecret.io'
  'USER1@GITSECRET.IO'
  ' user1@gitsecret.io'
  'user1@gitsecret.io '
  'user1@gitsecret.io,user2@gitsecret.io'
  '@'
  'a@b'
  'D2805A4182E99FF4'
  'deadbeef'
  '0'
  '-1'
  '1E+02'
  'NULL'
  'undefined'

  # format strings and templates
  '%s%s%s%n'
  '%d'
  '{{7*7}}'
  '<script>alert(1)</script>'
  "1;DROP TABLE users"
)
