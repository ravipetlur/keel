# Local Encrypted Secrets Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add `keel-secret`, a CLI that stores a project's secrets in the OS keychain and injects them into commands with masked output. Add hooks that keep secret values out of the model's context.

**Architecture:**
- `bin/keel-secret` (on the Bash tool's PATH via the plugin's `bin/`) dispatches subcommands.
- Its shared code lives in `lib/secret/`: `common.sh` holds project, manifest and naming logic; there is one `backend-<os>.sh` per OS behind a fixed `be_*` interface; plus a masker (`mask.awk`), a dotenv parser (`dotenv.awk`) and native dialogs (`dialog.sh`).
- The Windows backend talks to `lib/secret/store.ps1` over a line protocol on stdin and stdout.
- Two new hooks: `secrets-guard.sh` (PreToolUse) and `secrets-paste.sh` (UserPromptSubmit).
- Tests run anywhere, using fake OS tools in `tests/fakes/`. A separate round-trip test hits the real stores, on CI for all three OSes.

**Tech Stack:** bash 3.2+, POSIX awk, `jq` (hooks only), macOS `security`, libsecret `secret-tool`, Windows PowerShell 5.1 (`powershell.exe`) with P/Invoke to `advapi32` Cred* functions, GitHub Actions.

**Spec:** `docs/superpowers/specs/2026-12-02-local-secrets-design.md`

## Global Constraints

- **bash 3.2 compatible** (macOS `/bin/bash`): no associative arrays, `mapfile`, `${x,,}`, `wait -n`, or `$!` for process substitution. Use `read -d` with a delimiter char, and indexed arrays.
- **No new runtime dependencies.** CLI: bash, awk, od, base64, mktemp, mkfifo, plus the OS store tool. Hooks: bash and jq. No Python or Node.
- **A value never appears in:**
  - argv
  - stdout or stderr of any keel-secret command or hook (only `be_get` writes one to stdout, and every caller captures it with `$(...)`)
  - any file
  - `.work/`
  - any message
- **Nothing derived from a value is printed:** no hash, prefix, suffix or length.
- **Exit codes:** `0` ok, `1` error, `2` usage, `3` needs the developer, `4` store unavailable.
  - Every exit 3 writes exactly one machine line to stderr first: `keel-secret: needs-developer: <reason>`, with reason in `sandbox|headless|cancelled|timeout|missing`.
- **Names:** `^[A-Z_][A-Z0-9_]*$`.
- **Store identity:** service `keel`, account `<project id>/<NAME>`, label `keel: NAME (<project folder name>)`. Windows target `keel:<account>`.
- **The project id** is 16 lowercase hex chars, stored in `<git common dir>/keel-project-id`, mode 600, never followed through a symlink. Outside git it is `path-` + the first 16 hex chars of SHA-256 of `pwd -P`.
- **Manifest path:** `<project root>/.keel/secrets`. When the CLI creates it, the first two lines are exactly:
  ```
  # Secrets this project needs. Names only; each developer's values live in their own OS keychain.
  # To set one, ask the agent (it opens a password prompt) or run: keel-secret set NAME
  ```
- **Masking:** the token is `[masked:NAME]`, and only value pieces of at least 8 bytes are masked.
- **Values:** trailing newlines are removed at `set` and `import`. Empty values are refused. Windows values over 2560 UTF-8 bytes are refused.
- **macOS encoding:** a value of printable ASCII only (0x20 to 0x7E) that doesn't start with `keel-b64:` is stored raw. Any other value is stored as `keel-b64:` + base64. It is written with `security -i` and `-X <hex>`.
- **Hooks:**
  - Message prefix `[keel secrets]`. `KEEL_SECRETS=off` disables both hooks.
  - The paste guard and the dotenv/store-read guard run in every repo. The env-dump ask runs only where `.keel/secrets` exists at the git top level.
- **No plaintext or file-backed store in shipped code.** Fakes live only under `tests/`.
- `KEEL_SECRET_OS=macos|linux|windows` overrides OS detection. It exists for tests, and keel's docs don't advertise it.

## Review Focus

1. **Running from a subdirectory or a second `git worktree`** must use the same project id and manifest. Test in Task 1.
2. **A value that contains another value**, or two values that overlap in one line: the longest is masked first and no fragment of either leaks. Test in Task 4.
3. **Child output with no trailing newline, a large burst, or exit code ≠ 0/1:** all output arrives masked, in order per stream, after `run` returns, with the exit code kept. Test in Task 4.
4. **A project folder name with spaces, quotes or non-ASCII:** the store label is still valid and `set` works. Test in Task 2.
5. **Commands that mention `.env` without printing it** (`source .env`, `git add .env.example`, `echo "copy .env.example to .env"`, `env FOO=1 npm test`) must not be blocked or asked about. Test in Task 8.

---

### Task 1: Core library and CLI skeleton

**Files:**
- Create: `bin/keel-secret` (mode 755), `lib/secret/common.sh`
- Create: `tests/secrets.test.sh` (mode 755)

**Interfaces:**
- Produces (in `lib/secret/common.sh`, sourced by `bin/keel-secret`, which first sets `KS_HOME=<plugin root>` from its own resolved path):
  - `ks_die CODE MSG` prints `keel-secret: MSG` to stderr and exits CODE.
  - `ks_needs_dev REASON MSG...` prints `keel-secret: needs-developer: REASON`, then each MSG line, to stderr, and exits 3.
  - `ks_os` → `macos|linux|windows|unknown`. It honors `KEEL_SECRET_OS`, maps `uname -s` Darwin→macos and Linux→linux, and maps `MINGW*|MSYS*|CYGWIN*` to windows.
  - `ks_valid_name NAME` → status 0/1.
  - `ks_root` → the git top level of `$PWD`, else `pwd -P`.
  - `ks_project_id` → the id (created on first call). It dies with 1 if the id file is a symlink or unreadable.
  - `ks_project_label` → `basename` of `ks_root`.
  - `ks_account NAME` → `<id>/<NAME>`.
  - `ks_manifest_path` → `<root>/.keel/secrets`.
  - `ks_manifest_names` → valid names, one per line, in file order. It warns on stderr for each invalid line (line number only).
  - `ks_manifest_add NAME [NOTE]` creates the file with the header if missing, then appends `NAME` (padded to column 29) + `# NOTE` if the name isn't already present. Idempotent.
  - `ks_self` → absolute path of `bin/keel-secret`.
  - `ks_dev_cmd ARGS...` → the line `cd '<root>' && '<ks_self>' ARGS...` for messages aimed at the developer.
- Produces (CLI): `keel-secret help` and `--help` print usage to stdout and exit 0. An unknown command exits 2.

- [ ] **Step 1: Write the failing tests** in `tests/secrets.test.sh`.
  - Use the same `check NAME EXPECTED ACTUAL` helper and pass/fail summary as `tests/hooks.test.sh`.
  - Set up a temp git repo `$tmp/proj` with one commit, plus `ks() { (cd "$1" && shift && "$ROOT/bin/keel-secret" "$@"); }` and `lib() { (cd "$1" && shift && KS_HOME="$ROOT" bash -c '. "$KS_HOME/lib/secret/common.sh"; "$@"' _ "$@"); }`.
  - Cases:
    - `core: help exits 0`, and `core: unknown command exits 2`
    - `core: valid names`: `A`, `_X`, `STRIPE_SECRET_KEY` → 0; `a`, `1A`, `A-B`, `A B`, empty → 1
    - `core: id created` matches `^[0-9a-f]{16}$`, and the file `$(git -C proj rev-parse --git-common-dir)/keel-project-id` exists with mode 600
    - `core: id same from subdir`
    - `core: id same from worktree` (`git worktree add`)
    - `core: clone gets a new id` (`git clone` → a different id)
    - `core: outside git` → `^path-[0-9a-f]{16}$`, the same on a second call
    - `core: symlinked id file refused` → exit 1
    - `core: manifest created with header` (exact two lines)
    - `core: manifest add idempotent` (adding twice leaves one line)
    - `core: manifest note`: `ks_manifest_add DB_URL "local db"` → a line matching `^DB_URL +# local db$`
    - `core: manifest names skip comments and invalid`: a file with a comment, a blank line, `bad-name` and `GOOD` → output `GOOD`
- [ ] **Step 2: Run** `tests/secrets.test.sh`. Expected: failures, because `bin/keel-secret` is missing.
- [ ] **Step 3: Implement** `lib/secret/common.sh` and `bin/keel-secret` with the interfaces above.
  - Random hex comes from `od -An -N8 -tx1 /dev/urandom | tr -d ' \n'`.
  - SHA-256 comes from `shasum -a 256`, or else `sha256sum`.
  - Write the id file with `umask 077`, refusing a symlink with `[ -L ]` before both reading and writing.
- [ ] **Step 4: Run** `tests/secrets.test.sh`. Expected: `0 failed`.
- [ ] **Step 5: Commit** `feat(secrets): keel-secret core, project id and manifest`.

### Task 2: macOS and Linux backends; `set --stdin`, `list`, `rm`

**Files:**
- Create: `lib/secret/backend-macos.sh`, `lib/secret/backend-linux.sh`
- Create: `tests/fakes/security`, `tests/fakes/secret-tool` (mode 755)
- Modify: `bin/keel-secret`, `lib/secret/common.sh`, `tests/secrets.test.sh`

**Interfaces:**
- Consumes: Task 1.
- Produces, the backend contract (each `backend-<os>.sh` defines all of these):
  - `be_label` → `macOS Keychain` | `Secret Service` | `Windows Credential Manager`.
  - `be_ready` → 0, or prints a fix-it message to stderr and returns 4.
  - `be_put ACCOUNT LABEL` takes the value on stdin. Returns 0 ok, 1 error, 10 blocked by sandbox, 14 too big.
  - `be_get ACCOUNT` writes the exact value to stdout. Returns 1 if missing.
  - `be_del ACCOUNT` → 0 deleted, 1 missing.
  - `be_has ACCOUNT` → 0/1, silent.
- Produces, in `common.sh`:
  - `ks_load_backend` sources `lib/secret/backend-$(ks_os).sh`, and dies 4 for unknown.
  - `ks_get_all ACCOUNT...` fills the global arrays `KS_VAL[i]` and `KS_HAS[i]` (1/0) in argument order. The default loops `be_get`, and a backend may define `be_get_all` to replace it.
- Produces, the CLI:
  - `keel-secret set NAME --stdin [--note TEXT]` prints `stored NAME in <be_label> (<label>)` and exits 0. A missing input source exits 2 for now (Task 5 adds TTY and dialog).
    - It prints the warning `keel-secret: NAME is shorter than 8 characters, so it can't be masked in output` when that applies.
    - be_put 10 → `ks_needs_dev sandbox` with the developer command. be_put 14 → exit 1 with `too large for <be_label>`.
  - `keel-secret list` prints one line per name (manifest names first, then none other in v1): `NAME  set|missing  [# note]`. Exit 0.
  - `keel-secret rm NAME` → `removed NAME`, or exit 1 `NAME is not set`.
- Produces, the fake tools. Both store under `$KEEL_FAKE_STORE` and must mimic real behavior verified on 2026-12-02:
  - **`security`:**
    - `-i` reads `add-generic-password -U -s S -a A -l L -X HEX` lines from stdin and stores the decoded bytes.
    - `find-generic-password -s S -a A -w` prints the raw value if it is all 0x20 to 0x7E, else lowercase hex. A missing item exits 44.
    - `delete-generic-password -s S -a A` exits 44 if missing.
    - With `KEEL_FAKE_SANDBOX=1`, writes print `security: SecKeychainItemCreateFromContent (<default>): UNIX[Operation not permitted]` and exit 161.
  - **`secret-tool`:** `store --label=L service S account A` takes the value on stdin. `lookup service S account A` exits 1 if missing. `clear …`. With `KEEL_FAKE_NO_DBUS=1`, every call prints `Cannot autolaunch D-Bus without X11 $DISPLAY` and exits 1.

- [ ] **Step 1: Write the failing tests.** Loop the cases over `KEEL_SECRET_OS` in `macos linux`, with `PATH="$ROOT/tests/fakes:$PATH"` and a fresh `KEEL_FAKE_STORE`. The sentinel values are:
  - `V1='sk_test_SENTINEL "q" $x \ end'`
  - `V2=$'caf\xc3\xa9-SENTINEL-\x09tab'`
  - `V3=$'-----BEGIN KEY-----\nSENTINELline2abc\n-----END KEY-----'`
  - `V4='deadbeef00112233'`
  - `SHORT='abc'`

  Cases:
  - `<os>: set stores`: `printf '%s' "$V1" | ks proj set API_KEY --stdin` → output contains `stored API_KEY in`.
  - `<os>: round trip exact`, for each of V1 to V4: `lib proj bash -c 'ks_load_backend; v=$(be_get "$(ks_account API_KEY)"); [ "$v" = "$EXPECT" ] && echo same'` → `same`.
  - `<os>: trailing newline stripped` (`printf 'abcdefgh\n\n'` → `abcdefgh`).
  - `<os>: empty refused` → exit 1.
  - `<os>: short warns` → stderr contains `shorter than 8`.
  - `<os>: manifest gets name`.
  - `<os>: list shows set and missing`: the manifest has `API_KEY` set and `OTHER` unset → lines `API_KEY  set` and `OTHER  missing`.
  - `<os>: rm` then `list` shows missing; `rm` again → exit 1.
  - `<os>: odd folder name`: a project in `$tmp/my "odd" prøj` → `set` exit 0.
  - `macos: sandbox write` (`KEEL_FAKE_SANDBOX=1`) → exit 3, stderr first line `keel-secret: needs-developer: sandbox`, and stderr contains `cd '`.
  - `linux: no dbus` → exit 4.
  - `<os>: no leak`: every captured stdout and stderr of this task's commands, concatenated, contains none of `SENTINEL`, `deadbeef00112233`, or the hex of V1.
- [ ] **Step 2: Run** `tests/secrets.test.sh`. Expected: the new cases fail.
- [ ] **Step 3: Implement both backends, the `ks_get_all` default and the three commands.**
  - **macOS:** `be_put` builds `-X` hex with `od -An -tx1 | tr -d ' \n'` and pipes one `add-generic-password -U -s keel -a <acct> -l "<label>" -X <hex>` line to `security -i`.
    - Discard security's stdout. Capture its stderr only to test for `Operation not permitted` (→ 10), and never echo it.
    - Remove `"` and `\` from the label, and confirm the write with `be_has`.
  - **Linux:** call `secret-tool` with attribute pairs `service keel account <acct>`, and never `secret-tool search`. `be_ready` probes with a `lookup` of a nonexistent account; a D-Bus or connection error means 4.
- [ ] **Step 4: Run** `tests/secrets.test.sh`. Expected: `0 failed`.
- [ ] **Step 5: Commit** `feat(secrets): macOS Keychain and Secret Service backends`.

### Task 3: Windows backend

**Files:**
- Create: `lib/secret/backend-windows.sh`, `lib/secret/store.ps1`, `tests/fakes/powershell.exe` (mode 755)
- Modify: `tests/secrets.test.sh`

**Interfaces:**
- Consumes: the backend contract from Task 2.
- Produces: the stdin/stdout protocol between `backend-windows.sh` and `store.ps1`.
  - Invocation: `powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "<cygpath -w of store.ps1>"`.
  - One request per line, fields separated by TAB, and base64 is of UTF-8 bytes. There is exactly one response line per request, in order:
    - `put ACCOUNT LABEL_B64 VALUE_B64` → `ok` | `err too-big` | `err <message>`
    - `get ACCOUNT` → `val VALUE_B64` | `missing`
    - `del ACCOUNT` → `ok` | `missing`
    - `has ACCOUNT` → `yes` | `no`
    - `ask NAME PROJECT_B64 WHY_B64` → `val VALUE_B64` | `cancelled` | `headless` (used by Task 5)
  - `store.ps1` uses `Add-Type` P/Invoke for `CredWriteW`, `CredReadW`, `CredDeleteW` and `CredFree`, with type `CRED_TYPE_GENERIC` (1), persist `CRED_PERSIST_LOCAL_MACHINE` (2), target `keel:<account>`, and the UTF-8 value as the blob. It answers `err too-big` when the blob is over 2560 bytes.
- Produces: a `be_get_all` override that sends all `get` lines in one PowerShell call.
- The fake `powershell.exe` ignores its args and implements the protocol on `$KEEL_FAKE_STORE`. It answers `err too-big` over 2560 bytes. With `KEEL_FAKE_DIALOG`, it answers `ask` the same way Task 5's other fakes do.

- [ ] **Step 1: Write the failing tests.** Extend Task 2's OS loop to `macos linux windows`, so every Task 2 case runs for windows as well. Add:
  - `windows: too big`: a value of 2561 ASCII bytes → exit 1, stderr contains `too large for Windows Credential Manager`.
  - `windows: get_all is one call`: the fake appends one line per invocation to `$KEEL_FAKE_STORE/calls`. After `ks_get_all` of 3 accounts, the count is `1`.
- [ ] **Step 2: Run** `tests/secrets.test.sh`. Expected: the windows cases fail.
- [ ] **Step 3: Implement `backend-windows.sh` and `store.ps1`.** Base64 encoding and decoding in bash: `base64 | tr -d '\n'` to encode; `base64 -d` with a fallback to `base64 -D` to decode. `store.ps1` is proven for real in Task 11.
- [ ] **Step 4: Run** `tests/secrets.test.sh`. Expected: `0 failed`.
- [ ] **Step 5: Commit** `feat(secrets): Windows Credential Manager backend`.

### Task 4: Masker and `run`

**Files:**
- Create: `lib/secret/mask.awk`
- Modify: `bin/keel-secret`, `tests/secrets.test.sh`

**Interfaces:**
- Consumes: `ks_manifest_names`, `ks_account`, `ks_get_all`, `ks_needs_dev`.
- Produces: the masker invocation `LC_ALL=C KEEL_MASK_DATA="$data" awk -f "$KS_HOME/lib/secret/mask.awk"`. The data is records `NAME\037VALUE` joined by `\036`.
  - The algorithm: split each value on `\n` and keep pieces of at least 8 bytes, each paired with its NAME. Sort the pieces by length, descending.
  - For each input line, and for each piece, replace literally with a forward-scanning `index()` loop (output so far + rest, so a replacement is never rescanned). Then `print` and `fflush()`.
- Produces: `keel-secret run [--only A,B] -- CMD [ARGS...]`.
  1. **Resolve names** (`--only` list, else the manifest). No names → exit 2, `no secrets to inject: add names to .keel/secrets or pass --only`. Missing ones → `ks_needs_dev missing` with `missing: A B`, then one `ks_dev_cmd set NAME` line each. Nothing is run.
  2. **Export** each value into the child's environment only.
  3. **Run the child:**
     - Give stdout and stderr each their own masker through two fifos in a `mktemp -d` dir with mode 700.
     - Start the maskers, run the child with `>fifo1 2>fifo2`, wait for both maskers, remove the dir (also on INT/TERM), and exit with the child's code.
     - The maskers get `KEEL_MASK_DATA`. The child never does.

- [ ] **Step 1: Write the failing tests.** Run them for all three `KEEL_SECRET_OS` values; set secrets with `set --stdin` first.
  - `run: injects`: `ks proj run -- sh -c '[ "$API_KEY" = "$EXPECT" ] && echo ok'` → `ok`, for V1 and V3.
  - `run: masks stdout`: `run -- sh -c 'echo "key=$API_KEY"'` → `key=[masked:API_KEY]`.
  - `run: masks stderr` and the streams stay apart: `run -- sh -c 'echo "$API_KEY" >&2' 2>err >out` → `out` is empty, and `err` is `[masked:API_KEY]`.
  - `run: multi-line value masked per line`: V3 printed → output contains no `SENTINELline2abc`, and does contain `[masked:PEM]`.
  - `run: short value not masked`: `SHORT=abc` is printed as `abc`.
  - `run: longest first` (Review Focus 2): `A=SENTINELabcdefgh`, `B=SENTINELabcdefgh-longer-tail`, printing `$B $A` → `[masked:B] [masked:A]`.
  - `run: no trailing newline` (Review Focus 3): `printf "%s" "$API_KEY"` → output `[masked:API_KEY]`.
  - `run: burst`: 5,000 lines each containing the value → 5,000 masked lines, and `grep -c SENTINEL` = 0.
  - `run: exit code kept`: `run -- sh -c 'exit 7'` → `$?` = 7.
  - `run: missing secret`: exit 3, stderr line 1 `keel-secret: needs-developer: missing`, and `sh -c 'touch ran'` didn't run.
  - `run: --only`: only the listed names are exported (`[ -z "$OTHER" ]`).
  - `run: masker not in child env`: `run -- sh -c 'echo "${KEEL_MASK_DATA:-none}"'` → `none`.
  - `run: no leak`: the same sentinel scan as Task 2 over all run outputs.
- [ ] **Step 2: Run** `tests/secrets.test.sh`. Expected: the run cases fail.
- [ ] **Step 3: Implement `mask.awk` and the `run` command.**
- [ ] **Step 4: Run** `tests/secrets.test.sh`. Expected: `0 failed`.
- [ ] **Step 5: Commit** `feat(secrets): keel-secret run with masked output`.

### Task 5: Interactive `set`: terminal prompt and native dialogs

**Files:**
- Create: `lib/secret/dialog.sh`, `tests/fakes/osascript`, `tests/fakes/zenity` (mode 755)
- Modify: `bin/keel-secret`, `lib/secret/store.ps1`, `tests/secrets.test.sh`

**Interfaces:**
- Consumes: Tasks 2 and 3 (`ask` protocol line).
- Produces: `ks_dialog NAME LABEL WHY` writes the value to stdout and returns 0. Otherwise it returns `10` sandbox, `11` headless, `12` cancelled or `13` timeout.
  - **macOS:** `osascript -` with an AppleScript `on run argv` given the prompt text as an argument (the text holds no value). It uses `display dialog … default answer "" with hidden answer with title "keel" giving up after 300`, and raises `-1712` when it gives up.
    - Error map: `-128` → 12, `-1712` → 13, `-1713` → 11, `-600`/`-1743`/`-10822`/`-54` → 10, anything else → 11.
    - `SSH_CONNECTION` set → 11 without calling osascript.
  - **Linux:** neither `DISPLAY` nor `WAYLAND_DISPLAY` set → 11. Else `zenity --password --timeout=300` (exit 1 → 12, 5 → 13), else `kdialog --password` (exit 1 → 12). Neither installed → 11.
  - **Windows:** the `ask` protocol line. `store.ps1` shows `Get-Credential -UserName NAME -Message …`; `$null` → `cancelled`, an exception → `headless`.
  - The prompt text is exactly `keel needs NAME for <label>.` + (`\n\nWhy: WHY` when given) + `\n\nIt is stored in your OS keychain and never shown to the AI.`
- Produces: `set NAME [--note TEXT] [--why TEXT]` with no `--stdin`.
  - With stdin a TTY: print `Value for NAME (input hidden): ` to stderr and `read -rs` from `/dev/tty`.
  - Otherwise use `ks_dialog`. Codes 10 to 13 → `ks_needs_dev <reason>` plus `ks_dev_cmd set NAME`.
- Fakes: `osascript` and `zenity` read `KEEL_FAKE_DIALOG`, which is `value:TEXT` | `cancel` | `sandbox` | `timeout` | `headless`. They print the matching real error text and code (osascript: `execution error: … (-128)` and so on). They log the prompt text to `$KEEL_FAKE_STORE/dialog-text`.

- [ ] **Step 1: Write the failing tests.** Run them with stdin from `/dev/null`, so there is no TTY.
  - `dialog <os>: value stored`: `KEEL_FAKE_DIALOG="value:$V1" ks proj set API_KEY --why "Stripe checkout"` → `stored API_KEY`, and the round trip is exact.
  - `dialog <os>: text`: `dialog-text` contains `keel needs API_KEY for proj.`, `Why: Stripe checkout`, and `never shown to the AI`.
  - For `cancel`, `sandbox`, `timeout` and `headless`: exit 3, stderr line 1 `keel-secret: needs-developer: <reason>`. Skip sandbox and timeout on windows (the `ask` line doesn't produce them).
  - `dialog macos: ssh is headless`: `SSH_CONNECTION=x` → reason `headless`, and the fake was not called.
  - `dialog linux: no display`: `DISPLAY` and `WAYLAND_DISPLAY` unset → `headless`.
  - `dialog: no leak` over all outputs.
  - The TTY path can't run under the harness without a pty. Check it by hand in Task 11, step 4.
- [ ] **Step 2: Run** `tests/secrets.test.sh`. Expected: the dialog cases fail.
- [ ] **Step 3: Implement `dialog.sh`, the `set` input selection and the `ask` handler in `store.ps1`.**
- [ ] **Step 4: Run** `tests/secrets.test.sh`. Expected: `0 failed`.
- [ ] **Step 5: Commit** `feat(secrets): hidden terminal prompt and native password dialogs`.

### Task 6: `import`

**Files:**
- Create: `lib/secret/dotenv.awk`
- Modify: `bin/keel-secret`, `tests/secrets.test.sh`

**Interfaces:**
- Consumes: `ks_valid_name`, `be_put`, `ks_manifest_add`.
- Produces: `dotenv.awk` emits `NAME\037VALUE\036` records. Bash reads them with `IFS= read -r -d $'\036'`.
  - Grammar: an optional `export `; `KEY=VALUE` with whitespace trimmed around `KEY`, `=`, and unquoted values.
  - An unquoted value ends at ` #`.
  - `'…'` is literal and may span lines.
  - `"…"` may span lines, and expands `\n`, `\"`, `\\` and `\$`.
  - `#` comment lines and blank lines are skipped. For a duplicate key, the last one wins.
  - An invalid key or an empty value prints a warning with the line number only.
- Produces: `keel-secret import FILE` stores each value and adds each name to the manifest.
  - It prints `imported N secrets from FILE: A, B` and `FILE was not changed. You can delete it now.`
  - Stopping on the first be_put failure maps the same way as `set`: 10 → needs-developer sandbox, 14 → exit 1.
  - A missing file → exit 1. It never changes the file (the test compares a checksum before and after).

- [ ] **Step 1: Write the failing tests.** Run them for all three OSes, with a fixture `.env` holding: a comment; `export A_KEY=SENTINELaaaa1111`; `B_KEY = "SENTINEL b # not comment"`; `C_KEY='SENTINEL $literal'`; `D_KEY=SENTINELdddd # comment`; a quoted multi-line `PEM="-----BEGIN-----\nSENTINELpem12345\n-----END-----"` (real newlines); `bad-key=x`; `EMPTY=`; `A_KEY=SENTINELaaaa2222`.
  - `import: values`: round trip exact for each. `A_KEY` = `SENTINELaaaa2222`; `B_KEY` keeps ` # not comment`; `C_KEY` keeps `$literal`; `D_KEY` = `SENTINELdddd`; `PEM` has 3 lines.
  - `import: warnings name lines`: stderr mentions the line numbers of `bad-key` and `EMPTY`, and contains no `SENTINEL`.
  - `import: summary`: stdout contains `imported 5 secrets`.
  - `import: file unchanged` (checksum before and after).
  - `import: manifest has the 5 names`.
  - `import: sandbox` (macos fake) → exit 3 `sandbox`.
  - `import: no leak`.
- [ ] **Step 2: Run** `tests/secrets.test.sh`. Expected: the import cases fail.
- [ ] **Step 3: Implement `dotenv.awk` and the `import` command.**
- [ ] **Step 4: Run** `tests/secrets.test.sh`. Expected: `0 failed`.
- [ ] **Step 5: Commit** `feat(secrets): import a dotenv file into the OS store`.

### Task 7: `doctor` and `install`

**Files:**
- Modify: `bin/keel-secret`, `tests/secrets.test.sh`

**Interfaces:**
- Consumes: the backend contract and `ks_dialog` availability rules from Task 5 (availability only, no dialog is shown).
- Produces: `keel-secret doctor` prints `key: value` lines:
  - `os`, `store` (`be_label`), `store ready` (`yes` / the `be_ready` message)
  - `round trip` (`ok` | `blocked by sandbox` | `failed`). It uses account `<id>/KEEL_DOCTOR_PROBE`, a random 24-char value, then put, get, compare, del.
  - `dialog` (`available` | `unavailable: <reason>`), `project` (label), `manifest` (path + `N names` | `none`)
  - It exits 0 when the store is ready and the round trip is ok, else 4.
- Produces: `keel-secret install` writes the shim `~/.local/bin/keel-secret` (mode 755).
  - The shim's second line is the marker `# keel-secret shim`. The shim runs the last of `ls -d "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"/plugins/cache/*/keel/*/bin/keel-secret | sort -V`, or prints `keel is not installed` and exits 1.
  - `install` refuses (exit 1) when the target exists without the marker. It prints a PATH hint when `~/.local/bin` isn't on `PATH`.

- [ ] **Step 1: Write the failing tests.**
  - `doctor <os>: healthy` → exit 0, `round trip: ok`, and no leftover `KEEL_DOCTOR_PROBE` in the fake store.
  - `doctor macos: sandbox` → `round trip: blocked by sandbox`, exit 4.
  - `doctor linux: no dbus` → `store ready:` line names the fix, exit 4.
  - `install: writes shim`: with `HOME=$tmp/home` and `CLAUDE_CONFIG_DIR=$tmp/cc`, holding two fake plugin versions `$tmp/cc/plugins/cache/m/keel/0.3.0/bin/keel-secret` and `…/0.4.0/bin/keel-secret` (each echoing its version) → running the shim prints `0.4.0`.
  - `install: refuses foreign file` → exit 1, and the file is unchanged.
  - `install: idempotent` (a second run is ok).
- [ ] **Step 2: Run** `tests/secrets.test.sh`. Expected: the new cases fail.
- [ ] **Step 3: Implement `doctor` and `install`.**
- [ ] **Step 4: Run** `tests/secrets.test.sh`. Expected: `0 failed`.
- [ ] **Step 5: Commit** `feat(secrets): doctor and terminal shim`.

### Task 8: `secrets-guard` hook

**Files:**
- Create: `hooks/secrets-guard.sh` (mode 755)
- Modify: `hooks/hooks.json` (add a PreToolUse entry with matcher `Bash|Read|Grep`), `tests/hooks.test.sh`

**Interfaces:**
- Consumes: the PreToolUse payload (`tool_name`, `tool_input.command|file_path|path|glob`, `cwd`).
- Produces: `careful.sh`-style `decide deny|ask REASON`, or no output.
  - The dotenv predicate: the basename is `.env`, `.env.*` or `*.env`, and doesn't end (case-insensitively) in `.example`, `.sample`, `.template`, `.dist` or `.defaults`.
  - The deny reason for dotenv: `[keel secrets] <path> holds secret values, and keel keeps those out of the model. Move them into the OS keychain with: keel-secret import <path>, then run commands with: keel-secret run -- <cmd>`.
  - The deny reason for store reads: `[keel secrets] This would print a stored secret. Use keel-secret run -- <cmd> to use it without seeing it.`
  - The ask reason for env dumps: `[keel secrets] This prints environment variables, which can include keys exported in your shell. Confirm it is needed.`
  - Order: `KEEL_SECRETS=off` → exit 0; no `jq` → exit 0. This guard is not a safety gate for destructive commands, so unlike `careful` it fails open.

- [ ] **Step 1: Write the failing tests** in `tests/hooks.test.sh`, with helpers `guard_bash CMD [CWD]`, `guard_read PATH` and `guard_grep PATH GLOB`.
  - Deny:
    - `Read .env`, `Read app/.env.local`, `Read prod.env`
    - `Grep path=.env`, `Grep glob=.env*`
    - `cat .env`, `grep KEY .env.production`, `head -5 config/.env`, `sed -n 1p .env`, `awk 1 < .env`
    - `security find-generic-password -s keel -a x -w`, `secret-tool lookup service keel account x`, `powershell.exe -File store.ps1`
  - Pass (Review Focus 5):
    - `Read .env.example`, `Read .ENV.SAMPLE`, `Read src/environment.ts`
    - `source .env`, `git add .env.example`, `echo "copy .env.example to .env"`, `env FOO=1 npm test`, `ls -la`
    - `security find-generic-password -s other -w` (not keel)
  - Ask, in a temp repo that has `.keel/secrets`: `env`, `env | grep KEY`, `printenv`, `printenv API_KEY`, `export -p`, `declare -x`, `set`, `ps eww 123`, `ps -E`, `cat /proc/self/environ`.
  - The same commands in a repo without `.keel/secrets` → no output.
  - `guard: off switch`: `KEEL_SECRETS=off` + `cat .env` → no output.
- [ ] **Step 2: Run** `tests/hooks.test.sh`. Expected: the guard cases fail.
- [ ] **Step 3: Implement `secrets-guard.sh` and add it to `hooks.json`.**
- [ ] **Step 4: Run** `tests/hooks.test.sh`. Expected: `0 failed`.
- [ ] **Step 5: Commit** `feat(secrets): guard hook for dotenv reads, store reads and env dumps`.

### Task 9: `secrets-paste` hook

**Files:**
- Create: `hooks/secrets-paste.sh` (mode 755)
- Modify: `hooks/hooks.json` (add a `UserPromptSubmit` entry), `tests/hooks.test.sh`

**Interfaces:**
- Consumes: the UserPromptSubmit payload `.prompt`.
- Produces: on a match, it outputs `{"decision":"block","reason":R,"hookSpecificOutput":{"hookEventName":"UserPromptSubmit","suppressOriginalPrompt":true}}`, else nothing.
  - Patterns, in this order, as kind → regex:

    | Kind | Regex |
    |---|---|
    | an Anthropic API key | `sk-ant-[A-Za-z0-9_-]{20,}` |
    | an OpenAI API key | `sk-(proj-\|svcacct-\|admin-)?[A-Za-z0-9_-]{20,}` |
    | a GitHub token | `gh[pousr]_[A-Za-z0-9]{36,}` or `github_pat_[A-Za-z0-9_]{22,}` |
    | an AWS access key | `(AKIA\|ASIA)[A-Z0-9]{16}` |
    | a Slack token | `xox[abprs]-[A-Za-z0-9-]{10,}` |
    | a Stripe key | `(sk\|rk)_(live\|test)_[A-Za-z0-9]{16,}` |
    | a Google API key | `AIza[0-9A-Za-z_-]{35}` |
    | a private key | `-----BEGIN ([A-Z]+ )*PRIVATE KEY-----` |

  - `#allow-secret` anywhere in the prompt → no output. `KEEL_SECRETS=off` → no output.
  - R is exactly: `[keel secrets] Your message was not sent: it contains what looks like <kind>. Store it outside the chat: ask me to open a password prompt for it, or run keel-secret set NAME in your terminal (add --stdin < file for a key file). Claude Code may already have saved the message to local history, so rotate the key if it is live. To send it anyway, add #allow-secret to your message.`

- [ ] **Step 1: Write the failing tests.**
  - One block case per kind, using a synthetic key of the right shape. The output contains `"decision":"block"`, `suppressOriginalPrompt`, and the kind's words.
  - `paste: reason never contains the key` (`grep -c` of the synthetic key in the output = 0).
  - Pass:
    - `paste: plain text`
    - `paste: short sk- word` (`sk-learn is great`)
    - `paste: localhost url` (`postgres://postgres:postgres@localhost/db`)
    - `paste: public key` (`-----BEGIN PUBLIC KEY-----`)
    - `paste: allow marker`
    - `paste: off switch`
- [ ] **Step 2: Run** `tests/hooks.test.sh`. Expected: the paste cases fail.
- [ ] **Step 3: Implement `secrets-paste.sh` and add it to `hooks.json`.**
- [ ] **Step 4: Run** `tests/hooks.test.sh` and `claude plugin validate .`. Expected: `0 failed`; validate passes.
- [ ] **Step 5: Commit** `feat(secrets): keep pasted keys out of the model`.

### Task 10: The secrets skill and keel integration

**Files:**
- Create: `skills/secrets/SKILL.md`
- Modify: `skills/keel/SKILL.md` (the section 0 builder brief, and the Build bullets), `skills/prove/SKILL.md` (section 2)

**Interfaces:**
- Produces: a skill with frontmatter `name: secrets` and a description triggering on a credential, API key, token, `.env`, a `keel-secret` exit 3, or the user asking to manage secrets.
  - The body, in keel's short style, holds the spec's Skill rules verbatim in substance:
    - no values in chat, code, tests, fixtures, docs, commits, `.work/` or the tracker
    - `keel-secret list`
    - `keel-secret set NAME --why …`
    - the exit 3 reason table: `sandbox` → retry the same command once outside the sandbox; `cancelled` → don't retry, ask in chat; `headless`/`timeout` → give the developer the printed command and wait; `missing` → run `set` for each, as above
    - `keel-secret run -- <cmd>`
    - `.env` → propose `keel-secret import`
    - a value seen in output → say so and advise rotating it
    - `keel-secret install` may be suggested, never run
  - The skill refers to the CLI as `keel-secret`, since it is on the Bash tool's PATH.
- Produces, in `skills/keel/SKILL.md`:
  - the builder brief line `If the project has .keel/secrets, include the rules in ../secrets/SKILL.md: run anything that needs a secret with keel-secret run --, and never ask for, print or write a secret value.`
  - the Build bullet `Commands that need credentials run through keel-secret run -- (see ../secrets/SKILL.md).`
- Produces, in `skills/prove/SKILL.md` section 2: `If the surface needs secrets, start it with keel-secret run -- <cmd>.`

- [ ] **Step 1: Write the skill and the three edits.**
- [ ] **Step 2: Verify.** `claude plugin validate .` passes. `grep -n "keel-secret run" skills/keel/SKILL.md skills/prove/SKILL.md skills/secrets/SKILL.md` shows all three. Each exit 3 reason appears in the skill (`grep -c` for each of `sandbox`, `cancelled`, `headless`, `timeout`, `missing` ≥ 1).
- [ ] **Step 3: Commit** `feat(secrets): secrets skill and keel workflow hooks-in`.

### Task 11: Real-store round trip and CI

**Files:**
- Create: `tests/secrets-backend.test.sh` (mode 755), `.github/workflows/test.yml`

**Interfaces:**
- Consumes: the CLI as shipped (no fakes on PATH, no `KEEL_SECRET_OS`).
- Produces: `tests/secrets-backend.test.sh`, which:
  - creates a temp git repo and runs `set --stdin` for each of V1 to V4 and a 2,000-byte ASCII value;
  - checks each value is injected exactly (`run -- sh -c '[ "$X" = … ] && echo ok'`) and printed masked;
  - checks `list` shows them set, `rm` removes them, and `list` shows them missing;
  - deletes everything in a `trap` cleanup, then runs `doctor`;
  - prints `N passed, M failed` and exits non-zero on any failure.

  The test doesn't print values: it compares inside `sh -c`.
- Produces: `.github/workflows/test.yml`.

```yaml
name: test
on: [push, pull_request]
jobs:
  test:
    strategy:
      fail-fast: false
      matrix:
        os: [ubuntu-latest, macos-latest, windows-latest]
    runs-on: ${{ matrix.os }}
    defaults:
      run:
        shell: bash
    steps:
      - uses: actions/checkout@v4
      - if: runner.os == 'Linux'
        run: sudo apt-get update && sudo apt-get install -y jq gnome-keyring libsecret-tools dbus-x11
      - if: runner.os != 'Windows'
        run: tests/hooks.test.sh
      - run: tests/secrets.test.sh
      - if: runner.os == 'Linux'
        run: dbus-run-session -- bash -c 'printf ci | gnome-keyring-daemon --unlock --components=secrets >/dev/null && tests/secrets-backend.test.sh'
      - if: runner.os == 'macOS'
        run: |
          kc="$RUNNER_TEMP/ci.keychain-db"
          security create-keychain -p ci "$kc"
          security list-keychains -d user -s "$kc"
          security default-keychain -d user -s "$kc"
          security unlock-keychain -p ci "$kc"
          tests/secrets-backend.test.sh
      - if: runner.os == 'Windows'
        run: tests/secrets-backend.test.sh
```

- [ ] **Step 1: Write `tests/secrets-backend.test.sh`.**
- [ ] **Step 2: Run it locally on macOS outside Claude Code's sandbox** (it writes throwaway items to the login keychain and deletes them). Expected: `0 failed`, and afterwards `security find-generic-password -s keel -a <test id>/…` finds nothing.
- [ ] **Step 3: Write `.github/workflows/test.yml`** exactly as above.
- [ ] **Step 4: Check the human-only paths by hand on macOS. Save evidence** under `.work/<slug>/evidence/`, with the value never shown:
  - in a terminal, `keel-secret set DEMO_KEY` shows the hidden prompt;
  - from the agent's Bash tool, outside the sandbox, `keel-secret set DEMO_KEY --why "manual check"` opens the dialog (screenshot);
  - under the sandbox, it returns `needs-developer: sandbox`;
  - `keel-secret rm DEMO_KEY` afterwards.
- [ ] **Step 5: Commit** `test(secrets): real keychain round trip and CI on macOS, Linux and Windows`. CI proves Linux and Windows once the branch is pushed. Pushing waits for the developer's go-ahead.

### Task 12: Docs and release

**Files:**
- Create: `docs/secrets.md`
- Modify: `README.md` (a "Secrets" section after "How keel tracks agent work", and a docs link), `docs/hooks.md` ("There are four" → "There are six"; sections for `secrets-guard` and `secrets-paste`; `KEEL_SECRETS=off` under "Turning them off"), `docs/customize.md` (rows for the hook patterns and paste patterns), `docs/how-it-works.md` (a `.keel/secrets` row in "Files it keeps"), `.claude-plugin/plugin.json` (`"version": "0.4.0"`)

**Interfaces:**
- Produces: `docs/secrets.md` covers:
  - what it does, in user terms
  - the threat model in plain words, including what it doesn't stop: a hijacked agent, encoded values, values written to files and read back, and pasted text kept in local history
  - each command with one example, the exit codes, and the manifest
  - the per-OS store and setup, including Linux `libsecret-tools` plus a running keyring
  - the sandbox notes: dialogs and writes need to run outside it, reads work inside it
  - `keel-secret install`
  - the off switch

  It uses keel's existing docs voice: short, plain tables.
- [ ] **Step 1: Write the docs and bump the version.**
- [ ] **Step 2: Verify.** `claude plugin validate .` passes. `tests/hooks.test.sh` and `tests/secrets.test.sh` both end in `0 failed`. Every command name in `docs/secrets.md` matches `keel-secret help` output (check by eye against the help text).
- [ ] **Step 3: Commit** `docs(secrets): secrets guide, hook docs, v0.4.0`.
