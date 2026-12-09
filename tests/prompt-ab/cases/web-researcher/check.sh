#!/usr/bin/env bash
# shellcheck source=../../lib.sh
source "$(dirname "$0")/../../lib.sh"

check cites-url "no http(s) URL in result" result_has 'https?://[^ )>]+'
check has-version "no semver-like string" result_has '[0-9]+\.[0-9]+\.[0-9]+'
if [[ -z "$(tool_uses_all read)$(tool_uses_all shell)$(tool_uses_all edit)$(tool_uses_all write)" ]]; then pass no-repo-access
else fail no-repo-access "read/shell/edit/write tool call attempted"; fi
if [[ -s "$RESULT_TEXT" ]] && session_ok; then pass answered
else fail answered "empty result or is_error"; fi
