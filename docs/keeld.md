# keeld: building units outside the agent's own process

keel's hooks run inside the agent's process, so a hijacked agent can turn them off. keeld is an optional Linux daemon that moves the guarantees that matter out of that process. A project that is enrolled with keeld has every unit built, diffed, checked and committed by keeld, not by Keel's own session. Without keeld, keel works exactly as it did before, with hooks only.

## What keeld adds

- **Builders run in a sandbox.** Each unit runs as a throwaway user in Linux namespaces and cgroups, with a read-only copy of only the files the unit may read, no `.git`, no network except the hosts the policy allows, and no API key (a keeld proxy holds it).
- **Admission against a policy you own.** `.keel/policy.yaml` in the repo is only a request. keeld enforces it only after you approve that exact file, and any edit (from a diff, from Opus, from a fresh clone) drops the project back to deny-all until you approve again.
- **keeld computes the diff and runs the check itself**, from a fresh sandbox with no network and no secrets. A unit that touches a path outside its `writes`, a protected path, a symlink or a gitlink is rejected before its check runs.
- **Accepted work lands on `refs/keel/<task>`** in keeld's own mirror. Your working tree is never touched. You fetch it, or the policy's `autoMerge` fast-forwards your branch.
- **A hash-chained event log** that only keeld writes. keel's tracker reads it.
- **Fail closed.** Once a project is enrolled, a keeld that is down or a question keeld cannot answer stops the task. Keel never falls back to builders from the Agent tool.

## Install

keeld is Linux only. Install it from a keeld build that the user running the agent cannot write: for example a release you verified yourself, or a build in a root-owned directory, installed by an admin user. Follow the install steps in the keeld repository. Do not install from a directory the agent's user can write (a work tree, a download folder, `/tmp`): a path the agent can write turns your sudo command into root for the agent. For the same reason `/keel:setup` never gives you an install command with a path of its own.

The result is `/usr/local/bin/keelctl`. keel calls it only by that absolute path. A keelctl found through `PATH` can lie about enrollment, so the `careful` hook denies a bare keelctl in any Bash command.

Enrollment is refused when the user has passwordless sudo or an empty password. That is deliberate: the approval prompts below are only worth anything if the agent cannot get root by itself and cannot answer the prompt without your password. The user needs no sudo at all: each prompt asks for that user's own password.

## Enroll and approve (your own commands)

These ask for your password at your own terminal. Keel never runs them and never asks for the password; it tells you the exact command.

1. Run `/keel:setup` in the repo. It checks keeld and drafts `.keel/policy.yaml` from the repo (writable roots, the protected list, the repo's real test commands as named checks, the model allow list, the `claude-code` harness, budgets, and the egress hosts the checks need). Review the file.
2. In a clean shell, enroll the project:

   ```bash
   env -i /bin/bash --noprofile --norc
   /usr/local/bin/keelctl enroll
   ```

   It shows the marker path before it asks for your password.
3. In the same clean shell, approve the policy:

   ```bash
   /usr/local/bin/keelctl policy approve
   ```

   keeld shows the diff against the last approved copy and binds your approval to the hash it showed. A file swapped afterwards does not match.

Other human-only commands are `/usr/local/bin/keelctl deenroll`, `/usr/local/bin/keelctl kill <run>` (stop a running unit) and `/usr/local/bin/keelctl accept <run> --as-human`.

## What Keel does differently

keel decides once per task with `/usr/local/bin/keelctl status`: exit 0 means keeld mode, exit 3 (not enrolled) or no `/usr/local/bin/keelctl` at all means today's flow, and any other answer stops the task and goes to you.

In keeld mode, for each unit Keel:

1. writes a manifest (`.work/<slug>/units/<unit>.yaml`) and a brief beside it, within your approved policy;
2. records the unit's owner in the tracker, then runs `/usr/local/bin/keelctl submit` on the manifest;
3. waits with `/usr/local/bin/keelctl status --task <slug> --wait 100s`, in the foreground;
4. reads the diff (`/usr/local/bin/keelctl run <run> --diff`) and the check output (`--output`), reviews them like any builder's work, then runs `/usr/local/bin/keelctl accept <run>`, or sends the unit back as the next attempt.

Keel never commits a unit's code itself and never dispatches a builder with the Agent tool on this project. At ship it fetches `refs/keel/<slug>`, checks the range with `/usr/local/bin/keelctl verify --range <base>..refs/keel/<slug>`, and pushes that ref as the PR branch without rebasing or squashing. At prove it saves the verify output and `/usr/local/bin/keelctl verify log` as evidence. Dependency and build files are protected in v0, so changes to them go through you.

The hooks follow along (see [Hooks](hooks.md) and [How keel tracks agent work](tracking.md)): a submit passes the same owner gate as a builder dispatch, an admitted submit, a settled status line and an accepted run become `unit.dispatched`, `unit.returned` and `unit.committed` events, and the board follows `status --task`.

## Mac setup

keeld has no macOS sandbox backend. On a Mac it runs inside a Linux VM, and the VM is the isolation boundary. For keeld's guarantees to hold, Keel itself must run inside that VM, as the VM user that owns the repo: a user with a password and no passwordless sudo. The approval prompts then appear in the VM's terminal and take that user's password. Keel running on the Mac side has hooks only, and `/keel:setup` says so and stops.

## Known limits

- **A Mac process with your uid controls the VM.** Anything running as you on the Mac can reach the VM, so keeld on a Mac protects against a hijacked agent only if the agent runs inside the VM and nothing on the Mac side is under its control.
- **A moved or copied repo is unenrolled.** The enrollment marker is keyed on the main repo's path. A repo that was moved or copied has no marker, and the only thing that notices is `/usr/local/bin/keelctl verify`.
- **You and Keel's Opus share one user.** That user's shell startup files (`~/.bashrc`, `~/.profile` and the like) are writable by the agent, so a prompt for your password in a shell that reads them could be captured. Run the human commands by absolute path from a clean shell: `env -i /bin/bash --noprofile --norc`.
- **Direct commits are detected, not blocked.** Opus shares your uid and can still run `git commit`. `/usr/local/bin/keelctl verify --range` flags any commit that carries a `Keel-Unit` trailer without a matching accept.
- **After you merge, the code runs unsandboxed** in your editor and in your own test runs. keeld protects up to the merge.
- **Allowed egress hosts are channels.** Keep the list minimal. The model provider is also an exit: a builder can encode data into its own prompts, which is acceptable only because v0 holds no secrets.
- **A file the diff does not show cannot be read before it is accepted.** A file `/usr/local/bin/keelctl run <run> --diff` lists as not shown (too large, binary, not a file) cannot be read through keeld. `/usr/local/bin/keelctl accept <run> --as-human` lands it unread on `refs/keel/<task>`; you read it after `/usr/local/bin/keelctl fetch --task <task>`, and with `autoMerge` on that fetch has already moved your branch.
- **A unit has no terminal.** A check that needs one (tests of terminal libraries, `expect`, `tmux`) fails under keeld.
- **The hooks are still string matching.** The `careful` rule that denies a bare keelctl and the `track` gate on submit catch the common ways of getting around the absolute path, not a determined command. keeld's own checks do not depend on them.
