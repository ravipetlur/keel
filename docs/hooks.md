# Hooks

Skills are instructions the model can drift from. Hooks are scripts that run every time, so keel uses them for the rules that matter most. There are seven.

## careful

**Runs:** before every Bash command, in every session, whether or not a keel task is open.

| Blocked | Asks you first |
|---|---|
| `rm -rf /`, `rm -rf ~`, `rm -rf $HOME` | `git push --force` to any branch |
| Force-push to `main` or `master` | `git reset --hard`, `git clean -f` |
| A bare keelctl (not the absolute path `/usr/local/bin/keelctl`) | |
| | `git branch -D`, `git checkout -- .`, `git restore .` |
| | `--no-verify` |
| | `DROP TABLE/DATABASE/SCHEMA`, `TRUNCATE TABLE` |
| | `kubectl delete`, `terraform destroy`, `helm uninstall` |

Commands like `rm -rf node_modules` or `git branch -d merged` pass through to Claude Code's normal permissions.

The force-push and keelctl rules read each command of a chain on its own, not the whole line, through one shared reader (`hooks/lib/segments.sh`, also used by `track`; if it is missing, `careful` denies). Quoted text and heredoc bodies fed to `cat`, `git commit -F -` or `tee` are text, not commands. A command inside `bash -c '...'`, `ssh host '...'` or a heredoc fed to a shell is read too, up to 8 levels of nesting; deeper is denied. Git and keelctl are found wherever they sit in a segment, so `nice -n 5 git push -f origin main` is read, and so is a keelctl behind `timeout 10`. A push's flags are matched case-sensitively (a commit's `-F` is not a force). Push options are read as git reads them: bundles such as `-fu` and `-qd`, abbreviated long options such as `--de` and `--force-w`, and the values of `-o` and `--push-option` are skipped. Refspecs are read too (a destination is main only when it is exactly `main` or `master`, with `refs/heads/` or `heads/` stripped, so `feature/main` is a branch): `+src:main`, `+main` and a `+` push to `refs/heads/master` are force-pushes to main, and deleting main or master on a remote (`:main`, `--delete main`, `-d master`) is denied; a `+` push to another branch asks. A shell behind a wrapper (`timeout 10 bash -c '...'`) has its `-c` string read; a shell whose script comes from stdin, a here-string, a process substitution or a heredoc under a wrapper falls back to the old whole-line check for a force-push to main. A `&` right after `>` or `<` (`2>&1`) does not end a command; `&>f` does. A keelctl is denied unless it is exactly `/usr/local/bin/keelctl`: one found through `PATH` can lie about enrollment ([keeld](keeld.md)). A git subcommand computed at run time (`git $(...)`, a variable) asks, and a keelctl verb computed at run time is denied while the submit gate is armed. Wrapper options the reader does not model can hide a `cd` or a `-C` from the submit gate. An `env -S` string is read only in its plain forms (`-S 'cmd'`, `-S'cmd'`, `--split-string`); one with escape sequences (`\_`), an abbreviated `--split-string`, or an `-S` after another option's value can hide a command, as in [Secrets](secrets.md#known-limits). Other computed commands and arguments (variables, `$'...'`, `$(...)`, a script file on disk) are not read; for an enrolled project keeld is the boundary. Known false positive: an unquoted `echo git push -f origin main` reads as a push, and an echo of a keelctl verb as a keelctl call.

This is string matching. It catches the common mistakes, including ones hidden in chains like `git commit -m "x" && rm -rf /`. It is not a security boundary, and a determined command can get past it.

## gate-guard

**Runs:** after every file edit, only while a keel task is open.

It compares the edited file with the last commit and flags anything newly added that weakens a check:

- Skipped tests: `.skip(`, `xit(`, `@pytest.mark.skip`, `t.Skip(`, `@Disabled`
- Focused tests that stop the others from running: `.only(`, `fit(`
- Type-check suppressions: `@ts-ignore`, `@ts-expect-error`, `# type: ignore`
- Lint suppressions: `eslint-disable`, `# noqa`, `//nolint`, `@SuppressWarnings`

Each one is logged once to `.work/<task>/gates.tsv`, and the agent is told to give a reason or remove it. The reasons appear in the PR under **Gates weakened** for you to approve.

It doesn't block anything. Sometimes a skip is the right call, and the point is that you get to see it. Markdown and text files are ignored.

## evidence-stop

**Runs:** when the agent tries to finish, only while a keel task is open.

For an M or L task, it blocks finishing when:

- the task is in build or later and `task.md` has no `tracker:` line (`tracker: none (<reason>)` counts),
- the task is in build or later and the plan (`shape.md`, or `task.md` when there is no shape) has no `Counsel verdict: approved` line,
- the task is in prove, ship or done and `.work/<task>/evidence/` has no non-empty file.

The agent is told what's missing and how to fix it.

If the agent is only pausing to ask you something, its second attempt to stop always goes through, so this hook can never trap it in a loop. S tasks are never blocked.

## track

**Runs:** on every tool call, when a builder is dispatched or returns, before a `/usr/local/bin/keelctl submit`, and when a session starts, compacts, ends a turn, fails or ends. It is active only while a keel task is open.

It keeps the tracker current without relying on the agent to remember. Everything it sees goes to `.work/<task>/events.jsonl`, and on top of that:

| When | It does |
|---|---|
| A builder is dispatched with `keel-unit: <id>` | Refuses the dispatch unless the unit's owner was written to the tracker since its last dispatch |
| An untagged Sonnet builder is dispatched in build | Reminds the agent to tag the unit |
| `/usr/local/bin/keelctl submit <manifest>`, in any command segment (spacing, quotes, `&&`, wrappers, `bash -c` all read) | The same owner gate, once per submit, on the unit id read from the manifest's `id:` line. A submit through any keelctl other than the exact path, or on a line with a shell whose script it cannot read (`... | bash`) that also mentions keelctl and submit, is denied while armed. A `cd`, `pushd`, `popd` or a wrapper's `-C`/`--chdir` before the submit also denies, and keelctl's output is trusted only when keelctl is the first word of the command. With the gate armed, a manifest it cannot read (a symlink, a missing file, a variable or substitution in the path, a `cd` before it) is denied with a note to submit by a plain path from the repo root |
| keelctl's answers: `admitted`, a `status --task` line, `accepted`, only when the command is exactly one `/usr/local/bin/keelctl` call with the matching verb, keelctl its first word (an environment assignment, wrapper, pipe or chain logs nothing) | Log `unit.dispatched` (with the run id and `via: "keeld"`), `unit.returned` (Checked, DiffRejected, Killed or Accepted, once per dispatch) and `unit.committed` (with the commit and run). A commit that `accept` already logged is not logged again by the `git commit` check. When a submit's answer was not readable, the first later lone `status` line or `accepted` answer naming that run logs the `unit.dispatched` (with `from`), and an `Accepted` status line logs the commit when the accept answer was not read. On the gate: if the next owner record is written before any lone `status` or `accept` follows a chained submit, the recovered dispatch lands after that record and the next submit of the unit is refused until the owner is recorded again |
| The agent tries to finish a turn | Blocks while board changes (dispatches, returns, commits, phase changes, counsel approval) have not reached the tracker, and names them |
| A session starts, resumes or compacts | Tells the agent its session id, the open units with their leases, and what the tracker is missing |

The dispatch gate and the Stop check arm only after the hook has seen one write to the task's tracker, so a setup where those writes are invisible to hooks is never blocked. A second stop always goes through, as with evidence-stop. With `tracker: none`, it only logs.

It reads tracker writes made with `ArtifactData` (by its `url`) and with the claude-artifacts MCP's `db_write` (by the `url` in its answer). Known limits: a refused `db_write` is not seen, because it is not a write, and `db_str_replace` is not read.

The whole design is in [How keel tracks agent work](tracking.md).

## secrets-guard

**Runs:** before every Bash command, Read and Grep, in every session. It needs no keel task.

| Denied | Asks you first |
|---|---|
| Reading a dotenv file (`.env`, `.env.*`, `*.env`, `.envrc`, `.envrc.*`, except `.example`, `.sample`, `.template`, `.dist`, `.defaults`) | Printing the environment: `env` with no command after it, any `printenv`, `export -p`, `declare -x` or `-p`, bare `set`, `ps e` or `ps -E`, `/proc/*/environ` |
| A recursive search that would read a dotenv file, unless an exclude covers it: `grep -r`, `rg` (following its hidden, gitignore, glob and type rules), and the Grep tool when its output mode is `content` | |
| Reading a stored value directly: `security find-generic-password … -w` or `-g`, `security dump-keychain -d`, `secret-tool lookup` or `search` naming keel's items, and running keel's own Windows store helper (`store.ps1`) from PowerShell | |

The environment-dump prompts run only in a repo that has a `.keel/secrets` manifest. The denials run everywhere. A denial points to `keel-secret import` and `keel-secret run`.

This is string matching, like `careful`. It catches accidents and is not a security boundary. What it misses is listed in [Secrets](secrets.md#known-limits).

## secrets-paste

**Runs:** when you send a message, in every session. It needs no keel task.

It blocks a message that contains a well-known key format: Anthropic, OpenAI, GitHub, AWS, Slack, Stripe, Google, or a private key block. AWS's documentation key, which ends in `EXAMPLE`, passes. The block message names the kind of key, never the key, and gives the full `keel-secret set NAME` command, with the plugin's absolute path, to store it from your terminal. Add `#allow-secret` anywhere in the message to send it anyway.

Claude Code may already have saved the message to local history, so rotate a live key.

## clock-guard

**Runs:** before every Bash command, file write and tracker write, in every session, whether or not a keel task is open (a tracker write after `.work/current` is deleted is still checked).

It denies a write that holds a UTC time more than 2 minutes after the machine's clock. A time written from memory runs ahead; the deny reason gives the time, where it is, how far ahead, and the hook's own now, and says to run `date -u +%FT%TZ` in a call of its own and write that time.

What it reads:

- **A keel tracker:** an `ArtifactData` write whose `url` is the `tracker:` of any `.work/*/task.md` in the repo, and a `db_write` to it (by that URL, or by the database's UUID slug when the repo has a tracker and every path is in a keel collection: `project/`, `status/`, `milestones/`, `tasks/`, `assignments/`, `asks/`). Every string that is wholly a time is checked, at any depth, in `data`, in each batch write, and in the JSON of a `file_path` (a regular file, not a link, up to 1 MB).
- **A decision log:** a Write, Edit or MultiEdit to `.work/<slug>/decisions.tsv`, and a Bash command that mentions `decisions.tsv` (a `printf >>`, `tee -a` or heredoc). A time computed when the command runs (`$(date -u +%FT%TZ)`) is not a literal and passes.

A time is `YYYY-MM-DDTHH:MM[:SS[.fff]]Z`. An offset (`+00:00`), a bare `HH:MMZ` and a string that is not a real date are not read. These keys are future by design and are never checked: a key starting with `planned` or `expected`, or ending in `Until` or `Eta` (`leaseUntil`, `plannedEnd`, `expectedAt`, `milestoneEta`). The match is case-sensitive. On the tracker, a time inside a sentence (a `headline`) is not checked; in the decision log every time is.

It is a mistake catcher, not a boundary. Without jq, or with a payload it cannot parse, it lets the call through. Known limits: `ArtifactData` `str_replace` and `db_str_replace` are not read; on Bash, a future literal anywhere in a command that merely mentions `decisions.tsv` (a commit message, a grep) is denied; a `db_write` by UUID to another artifact whose paths all sit in the keel collections is read as a tracker write.

## Turning them off

The hooks come with the plugin. To turn all of them off, disable the plugin with `/plugin`. gate-guard, evidence-stop and track are already quiet whenever no keel task is open. To end a task early, delete `.work/current`.

To turn off secrets-guard and secrets-paste together, set `KEEL_SECRETS=off`.

To turn off clock-guard, set `KEEL_CLOCK_GUARD=off`.

For track alone, set `KEEL_TRACK=off` (no logging at all) or `KEEL_TRACK_GATE=off` (it keeps logging but never refuses or blocks) in the `env` block of your Claude Code settings.

## Testing them

```bash
tests/hooks.test.sh
```

This feeds sample commands and edits to each hook and checks its decision. The secrets hooks' cases live in `tests/secrets-hooks.test.sh`, which `hooks.test.sh` runs, and which `tests/secrets.test.sh` runs on Windows. It includes a check that compares the guard with ripgrep on one fixture for many everyday `rg` commands and Grep tool inputs. Add a case whenever you change a pattern.

Next: [Debugging](debugging.md).
