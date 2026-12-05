---
name: setup
description: Checks whether keeld, the sandbox runtime that builds keel's units, is installed and whether this project is enrolled and its policy approved, and drafts .keel/policy.yaml for the user to review. Never installs, enrolls or approves anything itself. Use when the user types /keel:setup, asks to run keel's builds through keeld, or a keelctl call says the project is not enrolled.
---

# Setup

keeld is optional. Without it keel works with hooks only, exactly as before. With it, every unit of an enrolled project is built in a sandbox keeld controls, and Keel accepts or sends back what comes out (`../keel/SKILL.md`, "Build on a keeld project"). The design, the install and the limits are in `docs/keeld.md` in the plugin.

This skill only looks, drafts and tells. Enrolling, approving a policy, killing a run and accepting as a human are the user's own commands: each asks for their password at their own terminal. Never ask for a password, never type one, never run those commands, and never give the user a command with a path you chose. Print each one exactly as written here and let them run it.

## 1. Which machine

Run `uname -s`.

- **Linux**: continue at section 2.
- **Darwin (macOS)**: keeld runs in a Linux VM. For its guarantees Keel itself must run inside that VM, as the VM user that owns the repo (a user with a password and no passwordless sudo). On the Mac side Keel has hooks only. Say so, point to `docs/keeld.md` ("Mac setup") and stop. Do not look for keelctl on the Mac.

## 2. Is keeld installed

Check `test -x /usr/local/bin/keelctl`. Only that path counts: never look for keelctl through PATH.

If it is missing, say keeld is not installed on this machine, point to `docs/keeld.md` for installing it, and say Keel keeps working with hooks only. Do not give a sudo command or any install path of your own. A directory the agent's user can write would turn that command into root for the agent. `docs/keeld.md` says to install from a keeld build the agent's user cannot write. Stop.

## 3. Ask keeld about this repo

From the repo root run `/usr/local/bin/keelctl status` and read the exit code.

| Exit | Meaning | Do |
|---|---|---|
| 0 | Enrolled | Print the enrollment and policy state keelctl reports. If the policy is not approved, tell the user to review `.keel/policy.yaml` and run `/usr/local/bin/keelctl policy approve` at their own terminal. Until then no unit is admitted. |
| 3 | Not enrolled | Draft `.keel/policy.yaml` (section 4), then tell the user to run `/usr/local/bin/keelctl enroll` and then `/usr/local/bin/keelctl policy approve` themselves. |
| 4 | Enrolled, but keeld cannot answer | Stop and print keelctl's own message. The causes are: keeld is not running (the user starts keeld); the project is unknown to keeld, which means a stale marker (the user repairs it by running `/usr/local/bin/keelctl enroll`); a non-identity uid namespace (keelctl cannot tell who is calling: nothing to repair from here, tell the user); or a legacy marker from an older keeld (`enrollment marker from an older keeld: start keeld to update it`: the user starts keeld, and `enroll` is not the repair). Never fall back to hooks-only work on this project. |
| other | Something else | Stop and show the output. |

When you hand over a human command, say to run it by its absolute path from a clean shell, `env -i /bin/bash --noprofile --norc`, because your shell's startup files may be writable by the agent.

## 4. Draft the policy

Only on exit 3, and only if `.keel/policy.yaml` does not exist (if it does, show a diff against your draft and let the user choose). The file is a request: keeld enforces it only after the user approves that exact file, and any later edit drops the project back to default-deny until they approve again. Write it from what the repo really has:

```yaml
writableRoots: [src/, tests/]          # the directories units may change; an allowlist
protected:                             # never writable, even inside writableRoots
  [".keel/**", ".git*", ".github/**", ".claude/**", ".vscode/**",
   "CLAUDE.md", "AGENTS.md", ".mcp.json", ".envrc", ".pre-commit-config.yaml",
   "Makefile", "go.mod", "go.sum", "package.json", "**/conftest.py", "**/build.rs"]
egress: [proxy.golang.org, sum.golang.org]   # hosts a builder may reach, port 443 only
model:
  allow: [claude-sonnet-5-5]
  maxRequestsPerUnit: 200
  maxTokensPerUnit: 2000000
harnesses: [claude-code]
checks:                                # named commands keeld runs on the full tree plus the diff, no network
  test: "go test ./..."
budgets:
  S: {wall: 20m, cpu: 1, memGiB: 2}
  M: {wall: 60m, cpu: 2, memGiB: 4}
  L: {wall: 120m, cpu: 4, memGiB: 8}
limits: {maxFileMB: 20, maxFiles: 5000}
maxParallelUnits: 3
autoMerge: false
```

- `writableRoots`: the source and test directories you find, with a trailing slash each. Never the repo root, never anything in `protected`.
- `protected`: keep the list above, and add the repo's own build, dependency, hook and editor config files.
- `checks`: the repo's real test, vet and lint commands, copied from its scripts, `Makefile`, `package.json` or CI config. One name each (lowercase letters, digits, dashes). Do not invent a command the repo does not have. Each check is one line, or a literal `|` block for several lines: keeld refuses a folded `>` block and a value written over several lines. It also refuses a check with a tab, a line ending in a blank, a `\` before an empty line, a heredoc (`<<`, or a line ending in `<` and one or more `\`), a backquote (write `$( )` instead), a block header other than `|`, `|-` or `|+`, or `''` inside a single-quoted YAML value. Scripts, a `Makefile` and CI config often hold tabs and trailing blanks, so when copying, replace tabs with spaces, strip trailing blanks, and write a quote as a `|` block or in double quotes, and where a script uses a heredoc, write its text to a file with `printf`. Copy each command as a plain command the reader can read as written, with no `eval`, `sh -c`, `trap`, alias or computed command name, and where a script must hold text `printf` cannot write, keep it in the repo and list it in `protected`. When a command is moved out of backquotes into `$( )`, each `\\`, `\$` and `` \` `` inside loses one `\`, or what runs changes; a literal backquote is written `$(printf '\140')`. A check that needs a terminal fails under keeld.
- `egress`: only what the checks and the builders need, for example the module proxy of the repo's package manager. Leave it empty when nothing is needed.
- `model.allow`: the Sonnet model the policy should allow for builders (`claude-sonnet-5-5`).
- Keep the budget and limit numbers unless the repo's checks are known to need more.

Show the draft, say what each choice rests on, and say what it means: dependency files are protected, so dependency changes go through the user in v0. Then give the two commands.
