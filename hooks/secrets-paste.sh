#!/usr/bin/env bash
# UserPromptSubmit hook. Blocks a message that contains something key-shaped before it reaches the model.
# Runs in every repo. It names only the kind of key, never any part of the prompt.
# #allow-secret anywhere in the message sends it anyway; KEEL_SECRETS=off disables the hook.
# A regex check, not a security boundary, and it must never block on its own error.
set -uo pipefail

[ "${KEEL_SECRETS:-}" = "off" ] && exit 0
command -v jq >/dev/null 2>&1 || exit 0

prompt=$(jq -r '.prompt // empty' 2>/dev/null) || exit 0
[ -n "$prompt" ] || exit 0
case "$prompt" in *'#allow-secret'*) exit 0 ;; esac

# kind|regex, first match wins (an Anthropic key also fits the OpenAI shape)
kind=
while IFS='|' read -r k re; do
  # the OpenAI regex contains its own '|', so re is everything after the first one
  if [[ $prompt =~ $re ]]; then kind=$k; break; fi
done <<'PATTERNS'
an Anthropic API key|sk-ant-[A-Za-z0-9_-]{20,}
an OpenAI API key|sk-(proj-|svcacct-|admin-)?[A-Za-z0-9_-]{20,}
a GitHub token|gh[pousr]_[A-Za-z0-9]{36,}|github_pat_[A-Za-z0-9_]{22,}
an AWS access key|(AKIA|ASIA)[A-Z0-9]{16}
a Slack token|xox[abprs]-[A-Za-z0-9-]{10,}
a Stripe key|(sk|rk)_(live|test)_[A-Za-z0-9]{16,}
a Google API key|AIza[0-9A-Za-z_-]{35}
a private key|-----BEGIN ([A-Z]+ )*PRIVATE KEY-----
PATTERNS
[ -n "$kind" ] || exit 0

reason="[keel secrets] Your message was not sent: it contains what looks like $kind. Store it outside the chat: ask me to open a password prompt for it, or run keel-secret set NAME in your terminal (add --stdin < file for a key file). Claude Code may already have saved the message to local history, so rotate the key if it is live. To send it anyway, add #allow-secret to your message."
jq -cn --arg r "$reason" '{decision:"block",reason:$r,hookSpecificOutput:{hookEventName:"UserPromptSubmit",suppressOriginalPrompt:true}}'
