# Secrets

keel keeps a project's API keys, tokens and connection strings in your operating system's credential store. The agent uses them by name. Their values are kept out of the chat, the model's context and the files keel writes. [What it doesn't stop](#what-it-doesnt-stop) lists the ways a value can still get through.

It works with no keel task open.

## What it does

- You enter a value outside the chat: a hidden prompt in your own terminal, or a password dialog the agent opens.
- The OS stores it encrypted: macOS Keychain, Windows Credential Manager, or Linux Secret Service.
- The agent runs commands with `keel-secret run -- <cmd>`. The values go into that one command's environment, and any value that shows up in its output is replaced with `[masked:NAME]`.
- A committed file, `.keel/secrets`, lists the names a project needs. It never holds values, so teammates know what to set.
- Two hooks guard the common accidents: pasting a key into the chat, and reading `.env` files or the store directly.

## What it protects against

The goal is accidental exposure. A value should not reach the model by the usual routes: you paste it, the agent reads `.env`, a command prints the environment, or a log keel writes picks it up.

It is not a defense against a hijacked agent. Any command that runs with a secret injected can send it anywhere, and keel can't prevent that. Treat `keel-secret run` as giving that command your key.

## What it doesn't stop

| Case | Why | Example |
|---|---|---|
| A hijacked or prompt-injected agent | A command that runs with a secret can send it anywhere | A fetched web page tells the agent to `curl` your key to a server |
| A value in another form | Masking matches the value as stored | A script prints the key as base64 |
| A value written to a file, then read back | Masking covers the output of `run`, not files | A test logs the key to `debug.log`, and the agent reads the log |
| A value pasted into chat anyway | The hook only knows common key formats | A database password or a short token has no recognizable shape |
| Pasted text kept in local history | Claude Code may write the message to local history before the hook sees it | You paste a live key, the hook blocks it, and the text is still on disk. Rotate the key |
| Any process running as you, on macOS | Keychain items trust `/usr/bin/security`, so reads don't prompt | A script you run calls `security find-generic-password` |

On the last row: the guard denies `security find-generic-password … -w` on keel items when the agent tries it. Asking before each read is planned, not built.

## Commands

The agent finds `keel-secret` on its PATH while keel is enabled. In your own terminal, run [`keel-secret install`](#install) first, or use the full path keel prints.

| Command | What it does |
|---|---|
| `keel-secret set NAME [--stdin] [--note TEXT] [--why TEXT]` | Store a value |
| `keel-secret list` | Show this project's names and whether each is set |
| `keel-secret rm NAME` | Remove a stored value |
| `keel-secret import FILE` | Move the values from a `.env` file into the store |
| `keel-secret run [--only A,B] -- CMD [ARGS]` | Run a command with secrets in its environment |
| `keel-secret doctor` | Check that the store and dialogs work here |
| `keel-secret install` | Put a `keel-secret` shim in `~/.local/bin` |

### set

```bash
keel-secret set STRIPE_SECRET_KEY --why "checkout tests"
```

Where the value comes from, in order:

1. `--stdin`: read it from stdin. This is for your own pipelines, and for multi-line values such as a PEM key: `keel-secret set TLS_KEY --stdin < key.pem`.
2. Your terminal: a hidden prompt.
3. The agent's shell, which has no terminal: a password dialog that shows the name, the project and the `--why` text. It gives up after five minutes.

Names follow environment-variable rules: capitals, digits and underscores, not starting with a digit. Trailing newlines are removed, and so are trailing CRLF line ends (a file saved on Windows). An empty value is refused. A value under 8 characters is stored, with a warning that it won't be masked. `set` never prints the value, or anything derived from it.

`set` adds the name to `.keel/secrets`, with `--note` as its comment, and prints:

```
stored STRIPE_SECRET_KEY in macOS Keychain (keel: STRIPE_SECRET_KEY (my-project))
```

The part in parentheses is the item's label in the store. If the name is already in `.keel/secrets`, its line stays as it is: a different `--note` doesn't replace the committed note, and `set` says so. Edit the file to change a note.

### list

```bash
keel-secret list
```

Shows each name in the manifest, whether it is set, and its note. It never shows values. In a project with no manifest it prints `no .keel/secrets in <folder>`.

### rm

```bash
keel-secret rm STRIPE_SECRET_KEY
```

Deletes the stored value. The name stays in the manifest, because the project still needs it.

### import

```bash
keel-secret import .env
```

Reads a dotenv file (`KEY=VALUE`, `export` prefixes, quotes, quoted multi-line values, comments), stores each value, adds the names to the manifest, and prints the names it imported. It never changes or deletes the source file. It says you can delete the file only when every entry in it was stored and read back from the store; otherwise it says which entries were skipped, or stops and lists what was already stored. The agent may run `import`, because values go from the file to the store and never through output.

Values are stored as written. A `${DB_USER}` or `$HOME` in an unquoted or double-quoted value is not expanded the way dotenv-expand, Vite or Docker Compose would, so `import` warns about each such line, by line number only. Single-quoted values never warn, and neither does `\$` inside double quotes.

### run

```bash
keel-secret run -- npm test
keel-secret run --only STRIPE_SECRET_KEY -- node scripts/charge.js
```

Without `--only`, every name in the manifest is injected. If any are missing, `run` lists them with their `set` commands and exits 3 before running anything. Use `--only` when the command needs just some of them. With no names at all (no manifest, or an empty one, and no `--only`), `run` exits 2.

Output is masked line by line, stdout and stderr separately, and the command's exit code is passed through. The command's stdout and stderr are pipes to keel's masker, not a terminal, so interactive programs see no terminal there; stdin is passed through unchanged. If whatever reads `run`'s output stops early (`| head`), that is not a masking failure, whether or not SIGPIPE is ignored. The command runs in your own locale.

### doctor

```bash
keel-secret doctor
```

Prints the backend in use, whether the store is ready, a round trip with a throwaway item, whether a dialog can open, and where the manifest is. The round trip reads `not run (store not ready)` when the store isn't ready, and `blocked by sandbox` inside Claude Code's sandbox. On Windows, when the round trip fails, a `helper error:` line shows the first line PowerShell printed, for example an execution policy that blocks the store helper.

### install

```bash
keel-secret install
```

`bin/` isn't on your own terminal's PATH, and the plugin's path changes on every keel update. `install` writes a small shim to `~/.local/bin/keel-secret` that finds the newest installed keel each time it runs. Make sure `~/.local/bin` is on your PATH. It is optional, and you run it yourself: the agent may suggest it but never runs it, because it writes outside the project.

Every message addressed to you prints the full current command, so things work without the shim. fish can't paste the `$'…'` quoting keel uses when a path has non-ASCII characters.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | Done |
| 1 | Error |
| 2 | Usage error, or `run` with no names to inject |
| 3 | Needs the developer |
| 4 | Store unavailable. Run `keel-secret doctor` |

Exit 3 first prints `keel-secret: needs-developer: <reason>`, then the command for you to run yourself:

| Reason | Meaning |
|---|---|
| `sandbox` | Claude Code's sandbox blocked a write (a value, a removal, or the project id on first use) or the dialog |
| `headless` | No terminal and no dialog is possible |
| `cancelled` | You closed the dialog |
| `timeout` | The dialog waited five minutes |
| `missing` | `run` needs a secret that isn't stored |

## The manifest

`.keel/secrets` lives at the top of the project and is committed. One name per line, with an optional note:

```
# Secrets this project needs. Names only; each developer's values live in their own OS keychain.
# To set one, ask the agent (it opens a password prompt) or run: keel-secret set NAME
STRIPE_SECRET_KEY            # Stripe test-mode key for local checkout
DATABASE_URL                 # local Postgres
```

keel writes the first two lines when it creates the file. Every `set` and `import` adds the name. The guards never block reading it.

The project id that ties a name to your stored value is local. In git it is a random id kept at `<git common dir>/keel-project-id`. It is never committed, so a clone doesn't share values, and a cloned repo can't pick up another project's keys. Worktrees of one repo share it. Outside git it is a hash of the folder path. Values are per project: a key used in two projects is set in each.

## Setup by OS

| OS | Store | Needs |
|---|---|---|
| macOS | Keychain, through `security` | Nothing |
| Windows | Credential Manager, through PowerShell | Git Bash, which keel's hooks already need |
| Linux | Secret Service (GNOME Keyring or KWallet), through `secret-tool` | `libsecret-tools`, and a running, unlocked keyring. For the password dialog: `zenity` or `kdialog`, and `DISPLAY` or `WAYLAND_DISPLAY` set; otherwise `set` from the agent exits 3 `headless` |

On Linux, `doctor` says what is missing. A sandbox that blocks D-Bus shows up as exit 4 (store unavailable), not as exit 3 `sandbox`. keel never falls back to an unencrypted store.

### Size limits

| OS | Limit |
|---|---|
| macOS | About 1.9 KB for ASCII values, about 1.4 KB for non-ASCII, a little less for long names |
| Windows | 2,560 bytes |
| Linux | 8,191 bytes, and the value must be valid UTF-8 text |

On macOS the limit comes from the 4095-byte line that `security -i` accepts. On Linux it comes from `secret-tool`, which reads at most 8,192 bytes and would store a cut-off value without an error, and which stores text, so a value that isn't valid UTF-8 is refused too. Everywhere, a value that doesn't fit is refused before anything is written, any existing value is kept, and every write is read back and compared. `import` says a file can be deleted only when every value in it was stored and read back. A 4096-bit RSA PEM key (about 3.2 KB) doesn't fit on macOS yet. Splitting a value across items is planned.

## In the sandbox

Claude Code's sandbox is off by default. When it is on:

| Action | Inside the sandbox |
|---|---|
| `list`, `run` (reads) | Work |
| `set`, `import`, `rm` (writes) | Fail with exit 3 `sandbox` |
| The first command in a repo, which creates the project id | Fails with exit 3 `sandbox` |
| Password dialogs | Fail with exit 3 `sandbox` (macOS blocks them) |

The agent then retries the same command once outside the sandbox, which goes through your normal permission prompt.

## The hooks

Neither hook needs a keel task to be open. Both are described in [Hooks](hooks.md).

| Hook | Runs | Does |
|---|---|---|
| `secrets-guard` | Before Bash, Read and Grep | Denies reading dotenv files (`.env`, `.env.*`, `*.env`, `.envrc`, `.envrc.*`, but not `.env.example` and other templates) and direct reads of the store. Asks before an environment dump, only in a repo with `.keel/secrets` |
| `secrets-paste` | When you send a message | Blocks a message that contains a key |

`KEEL_SECRETS=off` turns off both. Put it in the `env` block of your Claude Code settings.

## Known limits

The guard and the paste hook are string matching, like [`careful`](hooks.md#careful). They catch accidents. They are not a security boundary, and a command written on purpose to get past them can. Each class below has one example. The patterns are in `hooks/secrets-guard.sh` and `hooks/secrets-paste.sh`.

### The guard

| Class | Example |
|---|---|
| Not caught: an interpreter reads the file | `python -c "open('.env').read()"` |
| Not caught: a pipeline reads it | `find . -name '.env*' \| xargs cat` |
| Not caught: a shell loop reads it | `while read l; do …; done < .env` |
| Not caught: the name is built or changed first | `cd sub && cat .e*`; a brace pattern with more than 64 combinations, which is checked piece by piece, so a name spelled only by joining items of several lists (`.e{n,…}{v,…}…`) gets past; or a symlink to a dotenv under another name |
| Not caught: search options that follow links or come from config | `rg -L`, or options set in a `RIPGREP_CONFIG_PATH` file |
| Not caught: commands nested more than two shells deep, `env -S` escape sequences, and `env` options the guard doesn't model | `bash -c "bash -c \"bash -c '…'\""` is checked only for a dotenv-like name or a keychain read, which quoting or a glob can hide; `env -S 'cat\_.env'`; `env -a x cat .env` |
| Not caught: a search deeper than 4 levels, or inside `node_modules`, `.git`, `vendor` or `.venv` below the folder searched | `grep -r` of a tree with a dotenv five folders down |
| Not caught: a command that prints values it loaded from a dotenv or the environment | `npm run env`, `docker compose config`, `source .env && echo $API_KEY` |
| Blocked more than needed (the safe direction) | `rg TODO $(git diff --name-only)` in a repo with a non-hidden `.env`-style file that isn't gitignored |
| Blocked more than needed: a folder you name that git ignores | `rg --hidden KEY dist` with `dist/` gitignored is denied even when every dotenv inside is gitignored by a rule of its own |
| Blocked more than needed: Grep tool globs keel can't split for sure | In `content` mode, a glob with unbalanced braces or a non-ASCII character is denied |
| Blocked more than needed: a hidden dotenv and the Grep tool | In `content` mode, a hidden, non-ignored `.env` counts as searched |
| Blocked more than needed: Windows, a symlinked folder followed by `..` | A search through it may be denied: `rg KEY link/../sib` when `sib`'s dotenv is gitignored |
| Either way: a repository's own git config | Its `core.excludesFile` or `core.worktree` can change what git, and so the guard, treats as ignored |

A recursive search that would read a dotenv file is denied unless an exclude covers it. The deny message shows how: `--exclude='.env*' --exclude='*.env'`, or for rg `-g '!.env*' -g '!*.env'`.

- `grep -r` reads every file below the folders it is given.
- `rg` skips hidden files (unless `--hidden` or `-uu`) and gitignored ones (unless `-u` or `--no-ignore`). It still reads a file that one of its `-g` globs matches, or that a `-t` type names (`rg -t sh` reads a hidden `.env`), and it applies no ignore rule to a folder you name (`rg KEY dist` reads a gitignored `dist/`). The guard follows the same rules, so `rg KEY` in a repo whose `.env` is gitignored passes.
- The Grep tool gets the same check as `rg` when its output mode is `content`, with hidden files counted as searched, since keel can't see whether the tool searches them. `files_with_matches` (the default) and `count` print no file contents, so they aren't checked.

### The paste hook

It matches well-known key formats: Anthropic, OpenAI, GitHub, AWS, Slack, Stripe, Google, and private key blocks. On a match it blocks the message and names the kind of key, never the key. To send the message anyway, add `#allow-secret` anywhere in it.

| Class | Example |
|---|---|
| Blocked by mistake | A long hyphenated phrase that starts with `sk-` and contains a digit, such as a project name with a year in it |
| Not caught on purpose | An AWS key id ending in `EXAMPLE`, as in AWS's documentation |
| Not caught | An Anthropic or OpenAI key with no digit in it, or any value with no known format |
| Unverified on Windows | A key right after a lone carriage return (a CR with no newline after it). Under Git Bash the CR is lost on the way to the check, and the cause is not known yet, so that test skips there |

### run and masking

| Limit | Detail |
|---|---|
| Text only | A NUL byte truncates a line on macOS |
| Short values | Values under 8 bytes are not masked |
| Total size | The Linux environment limit (128 KB) caps the combined size of the secrets that can be masked |
| Background children | `run` waits for descendants that still hold stdout or stderr, so a program that daemonizes looks hung |
| Supervisors | A supervisor that sends TERM only to `keel-secret`'s own PID waits for the child. Signal the process group instead |
| Signals in setup and while output drains | `keel-secret` ignores INT for the whole of `run`, and the command still receives it. A TERM that lands during `run`'s own setup, before the command starts, is dropped and the command runs. After the command has exited, while `run` is still draining its output, INT and TERM are ignored and the command's own exit code stands. On macOS, `run` can return up to 0.2 s after its output ends |
| Ctrl-C on Windows | Unverified. Git Bash emulates signals and process groups, and INT or TERM sent to a `run` hung in CI, so those tests are skipped there. Check it by hand |

## What was checked

CI runs the secrets tests on macOS, Linux and Windows, against each OS's real store, and runs the hook tests on all three (on Windows, `tests/secrets.test.sh` runs them). The suites run under a UTF-8 locale. Some parts can't run in CI because they need a person: the dialogs, the hidden prompt, and Ctrl-C during `run` on Windows.

Checked by hand on 2026-12-03 (macOS):
- the hidden terminal prompt
- the macOS password dialog, which opened in front of other windows
- the paste guard, in a real Claude Code session

The Windows password dialog and Ctrl-C during `run` on Windows haven't been checked by hand yet.

## Planned

Not built yet:

- Masking in all tool output, to catch a value written to a log and read back
- Masking base64 and URL-encoded forms
- Asking before each use of a chosen secret, and before each macOS Keychain read
- Splitting a large value across several items, for macOS and Windows
- Secret files, such as a service-account JSON
- Keys shared across projects, after you approve each use
- Backends for `pass`, 1Password and Bitwarden on headless Linux

Next: [Hooks](hooks.md).
