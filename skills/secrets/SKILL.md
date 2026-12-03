---
name: secrets
description: Rules for credentials, API keys, tokens and .env files in a keel project. Keeps secret values out of chat, code and files, and runs commands that need them through keel-secret. Use whenever a task needs a credential, API key or token, touches a .env file, hits a keel-secret exit 3, or the user asks to manage secrets.
---

# Secrets

Goal: code and commands get the secrets they need, and no value ever reaches the model or a file. The developer's values live in their OS keychain. `keel-secret` is on the Bash tool's PATH, so call it by that name.

## The bar

- Never ask for a secret's value in chat. If the paste hook blocked the developer's message, point them to `keel-secret set NAME`.
- Code reads secrets from environment variables by name.
- `keel-secret list` shows which secrets exist and whether each is set.
- For a missing secret, run `keel-secret set NAME --why "<what needs it>"`. It may open a password dialog that waits up to 300 s, so give that Bash call a timeout of at least 310000 ms.
- Run anything that needs secrets as `keel-secret run -- <cmd>`. Output comes back masked as `[masked:NAME]`.
- Without `--only`, `run` injects every name in `.keel/secrets`, and exits 3 if any of them isn't set. When the command needs only some, name them: `keel-secret run --only STRIPE_SECRET_KEY,DATABASE_URL -- <cmd>`. That way a teammate's repo doesn't make the developer set secrets the command never uses.
- If the project has a `.env`, propose `keel-secret import .env` and don't read the file.

## When a command exits 3

Exit 3 means the developer is needed. The line `keel-secret: needs-developer: <reason>` comes first. Act on the reason:

| Reason | Do |
|---|---|
| `sandbox` | Retry once outside the sandbox: run the same Bash call again with `dangerouslyDisableSandbox: true`. That goes through the developer's normal permission prompt. |
| `cancelled` | Don't retry. Ask in chat whether they want to set it now. |
| `headless`, `timeout` | Give the developer the printed terminal command and wait. |
| `missing` | Run `set` for each missing name, as above. |

Other exit codes: 0 ok, 1 error, 2 usage. On 4 the store is unavailable: suggest the developer run `keel-secret doctor`.

## Hard limits

- No values in chat, code, tests, fixtures, docs, commits, `.work/` or the tracker.
- When a guard hook denies a command (messages start with `[keel secrets]`), don't look for another way to read the same file or value. Follow its message: `keel-secret run`, or `import`.
- If a value shows up in output anyway, say so and tell the developer to rotate it.
- `keel-secret install` puts a shim in `~/.local/bin` for the developer's own terminal. You may suggest it. Never run it.
