# Design: local encrypted secrets for keel

Date: 2026-12-02. Status: draft for approval.

## Intent

Developers using keel need API keys, tokens and connection strings to run and prove what they build. Today the easy paths put those values into the model's context: pasting a key into the chat, the agent reading `.env`, or a command printing the environment. Once a value is in context it is in the transcript, in logs, and in requests to the model provider.

keel should let a developer hand over the secrets a project needs, and let the agent use them, without any value ever entering the model's context. Values are stored encrypted by the operating system's own credential store. The developer's goal, in their words: make it "really secure to use this harness for developers."

## Threat model (decided)

**In scope: accidental exposure.** Values must not reach the model's context through the normal ways work gets done: chat, file reads, command output, logs keel writes.

**Out of scope: a hijacked or prompt-injected agent.** Any command that runs with a secret injected can send it anywhere, and keel can't prevent that. The docs say this plainly. A per-secret "ask before every use" flag is in "Later" (see "Calls made after review").

## Goals

1. The developer enters values outside the chat: a hidden prompt in their own terminal, or a native OS password dialog that the agent opens.
2. Values are stored encrypted by the OS: macOS Keychain, Windows Credential Manager, or Linux Secret Service (GNOME Keyring or KWallet through libsecret).
3. The agent uses secrets by name. `keel-secret run -- <cmd>` injects them as environment variables into that one command, and masks their values in its output.
4. Hooks guard the common accidental paths: pasting a key into the chat, reading `.env` files, dumping the environment, and reading values straight out of the OS store.
5. A committed manifest lists the names a project needs, never values, so teammates know what to set.
6. It works with no keel task open. The paste guard and the `.env` read guard run in every repo. The environment-dump prompts run only in repos that have a `.keel/secrets` manifest. One off switch covers all of it.

## Non-goals

- Defending against a deliberately malicious agent (threat model B).
- Secret *files*, such as a service-account JSON that `GOOGLE_APPLICATION_CREDENTIALS` points at. v1 manages values held in environment variables.
- Sharing or syncing values between developers. Each developer stores their own. Only names are shared.
- Global values shared across projects (decided). Every value belongs to one project, so a cloned repo can never receive a developer's keys.
- Rotation, expiry, or fetching from cloud secret managers (1Password, Vault, AWS Secrets Manager).
- Deploy and CI secrets. Those stay in the CI provider's own secret store.
- A plaintext fallback of any kind.
- Catching a value that leaves in another form (base64, URL-encoded) or through a file the app writes, then gets read. See "Later".
- Windows without Git Bash. keel's hooks already need bash.

## Anti-goals (a failure even if it technically works)

- Any path in keel's own code that puts a value on stdout or stderr, in a file, in a process's argv, in `.work/`, in the event log, or in the tracker.
- Falling back to an unencrypted store when the OS store is unavailable.
- Guards noisy enough that developers turn them off, or go back to pasting keys.
- Changing the behaviour of existing keel flows and hooks for projects that use no secrets.

## Constraints (verified 2026-12-02)

- keel is bash plus `jq`. macOS ships bash 3.2: no associative arrays, no `mapfile`, no `${x,,}`.
- Commands run through Claude's Bash tool have no TTY on stdin, stdout or stderr (checked in this session). The agent can't answer a hidden prompt.
- A plugin's `bin/` directory is on the Bash tool's PATH while the plugin is enabled, so the agent can run `keel-secret` as a bare command. `CLAUDE_PLUGIN_ROOT` is not set for Bash tool commands. Skill bodies get `${CLAUDE_PLUGIN_ROOT}` substituted inline. `bin/` is not on the developer's own terminal PATH. (Source: code.claude.com/docs/en/plugins-reference.md.)
- A UserPromptSubmit hook blocks with `{"decision":"block","reason":"..."}`. `hookSpecificOutput.suppressOriginalPrompt: true` keeps the prompt out of the block message. The reason is shown to the user and not added to context. The blocked prompt can still be written to the local transcript and prompt history, so the paste guard keeps a key away from the model but not off disk. (Source: code.claude.com/docs/en/hooks.md.)
- PreToolUse decisions are `deny`, `ask` or `allow` via `hookSpecificOutput.permissionDecision`. Tool inputs: Read `file_path`; Grep `pattern`, `path`, `glob`; Glob `pattern`, `path`.
- PostToolUse can replace a built-in tool's output with `updatedToolOutput` (it must match the tool's output shape). v1 doesn't use this; see "Later".
- Claude Code's sandbox is off by default. When it is on, macOS blocks Apple Events, so `osascript` dialogs fail. Keychain reads via `security` work inside the sandbox, but writes fail with `UNIX[Operation not permitted]` (both checked here). So `set` and `import` run by the agent under the sandbox also need the "retry outside the sandbox" path.
- `security find-generic-password -w` returns a printable-ASCII value exactly. Any other value (non-ASCII, tab, newline) comes back hex-encoded, and a value that merely looks like hex comes back raw, so you can't tell which happened (checked here). `!` commands in the prompt box run outside the sandbox, and their output goes into the model's context.
- This machine is macOS only. Docker isn't running. Linux and Windows can only be proven on CI runners.

## Approaches (decided: 1)

1. **Bash on each OS's own tools (chosen).** One script calls `security` (macOS), `secret-tool` (Linux) or `powershell.exe` (Windows). It matches keel's bash-plus-jq footprint and adds no install step for macOS or Windows users. Linux needs `libsecret-tools` and a running keyring. Cost: three backends to write and test.
2. **Python `keyring` library.** One code path, and masking is easier in Python. Rejected: every keel user would need Python and `pip install keyring`, and headless Linux has the same gap.
3. **Delegate to 1Password, Doppler or Bitwarden.** Their CLIs already inject and mask (`op run`), so keel would ship only the hooks and the skill. Rejected: every developer would need a third-party product, and it isn't the OS's own store, which the developer asked for.

## Design

### Pieces

| Piece | Path in keel | Job |
|---|---|---|
| CLI | `bin/keel-secret` | `set`, `run`, `list`, `rm`, `import`, `doctor`, `install` |
| Backends | functions inside the CLI | macOS Keychain, Linux Secret Service, Windows Credential Manager |
| Manifest | `.keel/secrets` in the developer's project, committed | Names and notes. No values. |
| Guard hook | `hooks/secrets-guard.sh` (PreToolUse: Bash, Read, Grep) | Blocks or asks on the common leak paths |
| Paste hook | `hooks/secrets-paste.sh` (UserPromptSubmit) | Keeps recognizable keys typed into the chat away from the model |
| Skill | `skills/secrets/SKILL.md` | Rules the agent and its builders follow |
| Docs | `docs/secrets.md`, plus rows in `README.md`, `docs/hooks.md`, `docs/customize.md` | |
| Tests | `tests/secrets.test.sh`, cases in `tests/hooks.test.sh`, `.github/workflows/test.yml` | |

### Storage

- **Item identity:** service `keel`, account `<project id>/<NAME>`. The label is `keel: NAME (<project folder name>)`, so items are easy to find in Keychain Access, Seahorse or Credential Manager.
- **Local project id.** It is never committed, so a cloned repo can't claim another project's values.
  - Inside git, it is a random id stored at `<git common dir>/keel-project-id`. It is created on first use. Clones don't carry `.git` contents, all worktrees share the common dir, and the id survives moving the folder.
  - Outside git, it is a hash of the directory's absolute path.
- **Names** follow environment-variable rules, `^[A-Z_][A-Z0-9_]*$`. Anything else is rejected.
- **No global scope in v1 (decided).** Reusing a key in another project means setting it there too, which takes one prompt.
- **macOS:** add with `security add-generic-password -U -s keel -a <account> -l <label> -w <value>`, but sent on stdin to `security -i` so the value never appears in a process's argv. Read with `security find-generic-password -s keel -a <account> -w`. Items created by `security` trust `/usr/bin/security`, so reads don't prompt.
  - The value goes in as hex (`-X <hex>`), so `security -i` never has to parse it.
  - A value made only of printable ASCII (0x20 to 0x7E) that doesn't start with `keel-b64:` is stored as-is, so it reads naturally in Keychain Access. Any other value is stored as `keel-b64:<base64>`. A read that starts with `keel-b64:` is decoded. This makes every value round-trip exactly.
  - When a write fails with `Operation not permitted` (the sandbox), keel exits 3 with reason `sandbox`.
- **Linux:** `secret-tool store --label=<label> service keel account <account>` reads the value from stdin. Read with `secret-tool lookup`, delete with `secret-tool clear`. Never call `secret-tool search`: it prints secrets. When no Secret Service is reachable, keel says so and explains how to fix it (`doctor` does the same). It never falls back to anything else.
- **Windows:** Credential Manager generic credentials with target `keel:<account>`, through `powershell.exe -NoProfile -NonInteractive -Command -`, with the script and values on stdin. Use `CredWrite`, `CredRead` and `CredDelete` via `Add-Type` P/Invoke.
  - `run` reads every name it needs in a single PowerShell call, because `Add-Type` costs about a second.
  - Values cross from PowerShell to bash in an encoding that survives any character (for example base64 per line). They are decoded into bash variables only, never printed.
  - Credential Manager caps a value at 2,560 bytes. A larger value is refused at `set`/`import` with a clear message. Splitting it across several credentials is in "Later".

### The manifest: `.keel/secrets`

```
# Secrets this project needs. Names only; each developer's values live in their own OS keychain.
# To set one, ask the agent (it opens a password prompt) or run: keel-secret set NAME
STRIPE_SECRET_KEY            # Stripe test-mode key for local checkout
DATABASE_URL                 # local Postgres
```

- It lives at the git top level of the working tree, or the current directory outside git. It is committed, so every worktree and every teammate sees the same names.
- Line grammar: `NAME [# note]`.
- The guards never block reading it. It contains no values.

### Entering a value: `keel-secret set NAME [--note TEXT] [--why TEXT] [--stdin]`

The input source is picked in this order:

1. `--stdin`: read the value from stdin, multi-line values included. This is for the developer's own pipelines (`op read … | keel-secret set NAME --stdin`) and for multi-line values such as a PEM key (`keel-secret set NAME --stdin < key.pem`).
2. stdin is a TTY (the developer's own terminal): a hidden `read -rs` prompt.
3. Otherwise (the agent's Bash tool): open a native password dialog showing the name, the project, and the `--why` text.
   - macOS: `osascript` `display dialog … with hidden answer`, giving up after 5 minutes.
   - Linux: `zenity --password` or `kdialog --password`, when `DISPLAY` or `WAYLAND_DISPLAY` is set.
   - Windows: a PowerShell masked input dialog.
   - The value comes back on the dialog's stdout into a bash variable.
4. No dialog opened: exit code **3**.
   - stderr carries one machine-readable reason line: `keel-secret: needs-developer: <reason>`, where the reason is `sandbox`, `headless`, `cancelled` or `timeout`. Every exit 3 uses this line. A secret missing at `run` uses reason `missing`.
   - keel then prints the exact command for the developer to run in their own terminal. It uses the CLI's absolute path, because `bin/` isn't on their PATH (unless they ran `install`).
   - The skill tells the agent what to do for each reason (see Skill).

The TTY prompt and the dialogs take one line. Multi-line values go through `--stdin` or `import`.

After a successful store, keel adds the name to the manifest (creating the manifest if needed) and prints `stored NAME in <store> (<project folder name>)`. It never prints the value or anything derived from it: no hash, prefix, suffix or length.

An empty value is refused. A value shorter than 8 characters is stored, with a warning that it is too short to mask safely and won't be masked.

### Running it from the developer's own terminal: `keel-secret install`

The CLI's absolute path includes the plugin version, so it changes on every keel update.

- `install` writes a small shim to `~/.local/bin/keel-secret`. At run time, the shim finds the newest installed keel's `bin/keel-secret` and runs it, so it keeps working across updates.
- `install` is optional and is run by the developer. The agent can suggest it but doesn't run it, because it writes outside the project.
- Every message aimed at the developer gives the full command with the current absolute path. That works whether or not the shim is installed.

### Using values: `keel-secret run [--only A,B] -- <cmd> [args…]`

1. **Resolve names:** every name in the manifest, or only the `--only` list, from this project's store.
   - If any are missing, keel prints the missing names, each with its `set` command, and exits **3** before running anything.
   - With no manifest and no `--only`, keel says so and exits 3.
2. **Inject:** export each value as an environment variable for the child process only.
3. **Mask:** the child's stdout and stderr each pass, line by line, through a masker that replaces every value of 8 characters or more with `[masked:NAME]`.
   - A multi-line value is masked line by line: each of its lines of 8 characters or more is replaced wherever it appears.
   - Longest values are replaced first.
   - The masker gets the values through its environment or an inherited file descriptor, never through argv.
   - stdout and stderr stay separate, and the child's exit code is preserved.
4. **Known limits, documented:**
   - The child gets no TTY, so interactive programs run without one.
   - Encoded forms of a value are not masked.

### Other commands

- **`list`:** each manifest name (every `set` and `import` adds one), whether it is set or missing, and its note. Never values. The stores are never enumerated, because `secret-tool search` prints secrets.
- **`rm NAME`:** deletes the stored value. The manifest line stays, because the project still needs the name.
- **`import FILE`:** parses a dotenv file (`KEY=VALUE`, an optional `export ` prefix, single and double quotes, quoted multi-line values, comments, blank lines). It stores each value, adds the names to the manifest, and prints the names it imported. It never changes or deletes the source file. It ends by telling the developer the file can now be deleted. The agent may run `import`: values go from file to store and never through output.
- **`doctor`:** which backend is in use, a round-trip test with a throwaway item, whether a dialog can open, and where the manifest is.

### Hooks

Neither hook needs a keel task to be open.

- **Every repo:** the paste guard, and the rows of the guard table that block `.env` reads and direct store reads.
- **Only repos with a `.keel/secrets` manifest:** the environment-dump row, which asks first (decided: "mixed").

`KEEL_SECRETS=off` turns both hooks off. They use the same `decide` output pattern as `hooks/careful.sh`, and both are string matching. Like `careful`, they catch the common mistakes and are not a security boundary.

**`secrets-guard.sh`** (PreToolUse; matchers `Bash`, `Read`, `Grep`):

| Situation | Decision |
|---|---|
| Read of a dotenv file: basename `.env`, `.env.*` or `*.env`, except `.example`, `.sample`, `.template`, `.dist`, `.defaults` | deny, pointing to `keel-secret import <file>` |
| Grep whose `path` or `glob` targets a dotenv file | deny, same message |
| Bash command that reads a dotenv file with a printing tool (`cat`, `less`, `more`, `head`, `tail`, `bat`, `grep`, `rg`, `awk`, `sed`, `cut`, `strings`, `xxd`, `od`, `base64`, and similar) | deny, same message |
| Bash command that reads a value out of the store directly: `security find-generic-password … -w`/`-g` with `keel`; `secret-tool lookup … keel`; PowerShell reading a `keel:` credential | deny |
| Bash command that dumps the environment, in a repo with a manifest: bare `env` or `printenv` (no command after it), `printenv NAME`, `export -p`, `declare -x`/`-p`, bare `set`, `ps` with `e`/`-E`/`eww`, `/proc/*/environ` | ask: "this prints environment variables, which can include keys exported in your shell" |

**`secrets-paste.sh`** (UserPromptSubmit):

- It matches well-known, high-precision key formats:
  - Anthropic `sk-ant-…`, OpenAI `sk-…`/`sk-proj-…`
  - GitHub `gh[pousr]_…` and `github_pat_…`
  - AWS access key ids `AKIA…`/`ASIA…`
  - Slack `xox[abprs]-…`, Stripe `sk_`/`rk_` + `live_`/`test_`, Google `AIza…`
  - any `-----BEGIN … PRIVATE KEY-----` block
- On a match it blocks with `suppressOriginalPrompt: true`. The reason names the kind of key found (never the key) and says:
  - store it with `keel-secret set NAME` in the terminal (`--stdin < file` for a PEM key), or ask the agent to open a prompt for it;
  - Claude Code may already have saved the message to local history, so a live key should be rotated;
  - to send the message anyway, add `#allow-secret` anywhere in it.

### Skill: `skills/secrets/SKILL.md`

The skill is short and follows keel's style: goal, the bar, hard limits.

- Never ask for a secret's value in chat. Never write a value into code, tests, fixtures, docs, commits, `.work/` or the tracker. Code reads secrets from environment variables by name.
- `keel-secret list` shows what exists. For a missing secret, run `keel-secret set NAME --why "<what needs it>"`. On exit 3, act on the reason:
  - `sandbox`: retry the same command once outside the sandbox. That goes through the developer's normal permission prompt.
  - `cancelled`: don't retry. Ask in chat whether they want to set it now.
  - `headless` or `timeout`: give the developer the printed terminal command and wait.
- Any command that needs secrets runs as `keel-secret run -- <cmd>`.
- If the project has a `.env`, propose `keel-secret import .env` and don't read the file.
- If a value appears in output anyway, say so and tell the developer to rotate it.
- `skills/keel/SKILL.md` gets one line in the builder brief and one in Build, pointing at this skill. Prove's "real surface" runs go through `keel-secret run`.

### Proof

- **`tests/secrets.test.sh`** runs anywhere. It puts fake `security`, `secret-tool` and `powershell.exe` shims on PATH, which store into a temp directory. Only the tests use these shims; keel never ships a file-backed store. It covers:
  - manifest parsing and creation, and name validation
  - the local project id: stable across worktrees, and not carried by a clone
  - exit codes, including 3 for missing secrets and no dialog
  - `import` parsing
  - masking: special characters, overlapping values, short values left alone, stdout and stderr kept apart, exit code preserved
  - a check that no test value ever appears in any output the CLI writes
- **Hook cases** are added to `tests/hooks.test.sh` for every row of the guard table and for each paste pattern, including the negatives (`.env.example`, `env FOO=1 cmd`, `postgres://postgres:postgres@localhost`).
- **Real backends:** a round trip (`set --stdin`, `run`, `list`, `rm`) against the real OS store with a throwaway project id.
  - macOS: run locally, outside Claude Code's sandbox.
  - Linux and Windows: a new GitHub Actions matrix in `.github/workflows/test.yml`. Ubuntu uses `gnome-keyring` under `dbus-run-session`. `windows-latest` uses Git Bash.
- **The dialog path** is checked by hand on macOS, with a screenshot as evidence.
- **Release bar:** all three backends pass for real before 0.4.0. The developer asked for macOS, Windows and Linux.
  - The workflow is the repo's first CI. It proves anything only once the branch is pushed.
  - Pushing waits for the developer's go-ahead at ship time.

### Release

- Bump the plugin version 0.3.0 → 0.4.0.
- README gets a "Secrets" section.
- `docs/secrets.md` covers what keel does, the threat model in plain words (including what it doesn't stop), and the commands.

## Later (not v1)

- **Safety net on all tool output.** A PostToolUse hook would use `updatedToolOutput` to mask stored values in any Bash, Read or Grep output, not only `keel-secret run` output. That would catch a value written to a log file and read back.
  - Reading every value from the store on each tool call is too slow on Windows (about 1 second per call).
  - The workable version keeps SHA-256 fingerprints of values of 12 characters or more (lengths and hashes only, in a 0600 file). The hook hashes only the output tokens whose length matches a stored length.
  - The exact output shape for Bash and Read still needs checking.
- Masking base64 and URL-encoded forms.
- Backends for `pass`, 1Password or Bitwarden on headless Linux.
- **A per-secret `ask` flag** that needs the developer's approval before any run injecting it. A hook `ask` can be settled by auto mode or skipped in bypass mode, so a real version has the CLI confirm through its own dialog or TTY.
- Values over Windows Credential Manager's 2,560-byte cap, split across several credentials.
- Secret files (service-account JSON, certificates).
- Global keys shared across projects, reaching a project only after the developer approves it there once, in their terminal or a dialog.

## Calls made after review

A reviewer read the draft as its builder would. These are calls I made on what it raised; the developer can override any of them.

- **Multi-line values** (PEM keys) are supported through `--stdin` and `import`, and masked line by line. Windows refuses values over 2,560 bytes.
- **The project id is local**, kept in the git common dir and never committed, so a cloned or copied repo can't pick up another project's values.
- **`keel-secret install`** gives the developer a shim that survives updates. Every developer-facing message also prints the full current path.
- **No dialog** returns exit 3 with a reason. In the sandbox case, the skill retries once outside the sandbox through the normal permission prompt.
- **The `ask` flag** moves to "Later": a hook-only version can be approved without a human.
- **CI** is added. All three OSes must pass before release.

## Decided by the developer after review

1. **Guard scope: mixed.** The paste guard and the `.env` read guard run in every repo. The environment-dump prompts run only in repos with a manifest.
2. **No global keys in v1.** Every value belongs to one project.

## Left to the builder

- The exact regexes and command lists in both hooks.
- The masker's implementation (awk or perl), and how values reach it without argv.
- PowerShell interop details, including how the credential blob is encoded, as long as it round-trips any value.
- Manifest parser details, `doctor` output, help text, and error wording.
- Whether the two hooks live in one script or two.
