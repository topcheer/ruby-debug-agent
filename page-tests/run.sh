#!/bin/sh
# Renders the chat page into page-tests/page.html (git-ignored) and runs the
# shared M7 page behavior tests with Node's built-in test runner.
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
LOCK="$REPO/Gemfile.lock"

HAD_LOCK=0
if [ -e "$LOCK" ]; then
  HAD_LOCK=1
fi

if [ -d "/opt/homebrew/opt/ruby@3.4/bin" ]; then
  export PATH="/opt/homebrew/opt/ruby@3.4/bin:$PATH"
fi
if [ -z "${BUNDLE_PATH:-}" ] && [ -d "$REPO/vendor/bundle" ]; then
  export BUNDLE_PATH=vendor/bundle
fi

cd "$REPO"

status=0
bundle exec ruby -Ilib -e "require 'debug_agent'; print DebugAgent::ChatPage.render('/agent')" > "$HERE/page.html" || status=$?

if [ "$HAD_LOCK" -eq 0 ] && [ -e "$LOCK" ]; then
  rm "$LOCK"
fi

if [ "$status" -ne 0 ]; then
  exit "$status"
fi

exec node --test page-tests/
