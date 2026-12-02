#!/usr/bin/env bash
# Linux Secret Service backend (via libsecret's `secret-tool`). Sourced by common.sh.

be_label() { echo "Secret Service"; }

be_ready() {
  local err
  if ! command -v secret-tool >/dev/null 2>&1; then
    echo "keel-secret: secret-tool not found. Install libsecret-tools (e.g. apt install libsecret-tools)" >&2
    return 4
  fi
  err="$(secret-tool lookup service keel account keel-probe-nonexistent 2>&1 >/dev/null)"
  if [ -n "$err" ]; then
    echo "keel-secret: no Secret Service is reachable (is a keyring such as gnome-keyring running and unlocked?)" >&2
    return 4
  fi
  return 0
}

be_has() { secret-tool lookup service keel account "$1" >/dev/null 2>&1; }

# be_put ACCOUNT LABEL; value on stdin.
be_put() {
  secret-tool store --label="$2" service keel account "$1" >/dev/null 2>&1 || return 1
  be_has "$1"
}

be_get() { secret-tool lookup service keel account "$1" 2>/dev/null; }

# be_del ACCOUNT: 0 deleted, 1 missing, 2 failed.
be_del() {
  be_has "$1" || return 1
  secret-tool clear service keel account "$1" >/dev/null 2>&1 || return 2
}
