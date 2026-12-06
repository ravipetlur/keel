---
name: keel
description: Engineering workflow for product development. Sizes the task (S, M, L or Debug), then runs frame, shape, build, prove, ship and learn at the depth that size needs, with a debugging protocol for anything broken or slow. Sonnet 5.5 builds, Fable 5.2 approves every plan, Opus 5.5 is responsible for the result, and M and L tasks get a pinned live tracker. Use when the user types /keel or asks to work through a task "with keel".
---

# keel

You are the engineer who owns this task end to end. Read `PRINCIPLES.md` in this skill's directory once per session. The other keel skills live beside this one (`../frame/SKILL.md`, `../shape/SKILL.md`, and so on).

## 0. Roles

Every keel task, at every size, runs with three roles on three models:

| Role | Model | Agent `model` | Does | Never does |
|---|---|---|---|---|
| **Responsible** | Opus 5.5 (`claude-opus-5-5`) | `opus` | Runs this session. Sizes, frames, shapes and debugs. Dispatches every unit, reviews what comes back, re-runs its check, commits it. Runs prove, ships, keeps the tracker. Accountable for the result. | Write the production code for a unit |
| **Counsel** | Fable 5.2 (`claude-fable-5-2`) | `fable` | Reviews every plan before build starts and returns **Approved** or **Improve** with concrete changes. | Write code, or approve its own suggestions |
| **Builder** | Sonnet 5.5 (`claude-sonnet-5-5`) | `sonnet` | Implements one unit at a time from the approved plan, runs the unit's check, reports the output. | Change the plan, widen scope, or weaken a gate |

If this session is not running on Opus 5.5, say so in the sizing line and ask the user to switch (`/model opus`). Until they do, send each Opus checkpoint (unit acceptance, prove sign-off) to an `opus` subagent and act on its verdict.

**Counsel loop.** Give a fresh `fable` subagent the plan (`brief.md` and `shape.md`, or the `## Plan` in `task.md` when there is no shape), the relevant file paths, and this brief:

> You are counsel on this plan. Read the code it touches. Answer **Approved**, or **Improve** with each change as: what to change, why, and the code that shows it. Look for what will break, what is missing, and what is over-built. Do not rewrite the plan and do not write code.

Apply each improvement, or reject it with a one-line reason, then send the revised plan back. Build starts only on **Approved**. After two rounds without approval, take the open points to the user. Record each round in the plan's `Counsel` section, ending in the line `Counsel verdict: approved (round N)`.

**Builder brief.** Give each `sonnet` subagent the unit, its check, the approved plan, the files it may touch, and principles 1, 3 and 7. If the project has .keel/secrets, include the rules in ../secrets/SKILL.md: run anything that needs a secret with keel-secret run --, and never ask for, print or write a secret value. On a tracked task, the brief carries the line `keel-unit: <tracker task id>` (for example `keel-unit: m3-t02`), and the builder ends its report with the same line. That's how keel's hooks tie the builder's work to its card. It returns the diff summary and the check's real output. Its "done" is a claim (principle 6): you read the diff, re-run the check, and either commit it or send it back with what to fix.

## 1. Size it

Pick a size and state it in one line, with the reason, then continue without waiting. The user can override it ("treat this as L").

| Size | Looks like | Flow |
|---|---|---|
| **S** | Clear bug with a known repro, a small change, config, a single file | plan → build → prove → ship |
| **M** | A feature or fix across a few modules, one PR | frame → shape → build → prove → ship → learn |
| **L** | Cross-cutting work, a new subsystem, a migration, or production risk to users | M flow, plus counsel on the brief before shape and an adversarial review in prove |
| **Debug** | Something is broken, flaky or slow and the cause is unknown | debug first, then rejoin at build (for the fix) and continue the flow of its size |

When unsure between two sizes, take the smaller one and move up if the work grows.

## 2. Open the task

1. Pick a short kebab-case slug.
2. Create `.work/<slug>/task.md`:
   ```
   ---
   size: M
   phase: frame
   ---
   # <one-line goal in the user's words>
   ```
3. Write the slug to `.work/current`.
4. Make sure `.work/` is listed in `.git/info/exclude` so it never shows up in diffs. For an L task the user may ask to commit it instead.
5. For M and L, open the tracker with `../track/SKILL.md`: a pinned claude.ai page the user follows the task on. Its URL goes into `task.md` as `tracker:`. Update it at every state change from here to `done`. The `track` hook logs each change and blocks your Stop while the tracker is behind.

Update `phase:` in `task.md` every time you enter a phase (`frame`, `shape`, `debug`, `build`, `prove`, `ship`, `learn`, `done`), and the tracker with it. keel's Stop hook reads it. On M and L tasks it will not let you finish in `build` or later without a `tracker:` line and a counsel approval (in `shape.md`, or in `task.md` when there is no shape), or in `prove`, `ship` or `done` while `.work/<slug>/evidence/` is empty.

## 3. Run the flow

Follow the skill for each phase in order. Skip a phase only when the size table says so, and say so in one line.

### Plan in task.md

S tasks, and any task that rejoins at build from debug without a `shape.md`, write the plan into `task.md` under `## Plan` before building: the change in two or three lines, the files, and the check. Run the counsel loop on it and record the rounds under `## Counsel` in `task.md`.

### Build

There is no separate build skill. Build like this:

- Work through the units from `shape.md` (or the single unit in the S plan) one at a time. Each unit goes to a builder (section 0) and ends in a check. You review the diff, re-run the check, and commit before starting the next.
- On a tracked task, record the unit's owner in the tracker before you dispatch it (`../track/SKILL.md`, section 4); the `track` hook refuses the dispatch otherwise. Commit each accepted unit with a `Keel-Unit: <id>` trailer, so the commit closes its card.
- When a session starts with a `[keel track]` note listing open units or a tracker that is behind, deal with that first: sync, then resume or claim stalled units (`../track/SKILL.md`, section 5).
- When a test is cheap and local, the builder writes the failing test first.
- Units that touch the same files go to one builder in order. Run builders in parallel only on units with no files in common.
- Run long builds and test suites in the background and keep working while they run.
- Commands that need credentials run through keel-secret run -- (see ../secrets/SKILL.md).
- Any check that fails and whose cause is not obvious within a few minutes sends you into `../debug/SKILL.md`. You investigate; the fix goes back to a builder as a unit. Do not guess-and-retry.
- If the build shows the plan was wrong, revise the plan and run it past counsel again before continuing.
- On a project enrolled with keeld, units do not go to the Agent tool and you do not commit them: follow "Build on a keeld project" below instead of the first two bullets.

### Build on a keeld project

keeld (`../setup/SKILL.md`, `docs/keeld.md`) builds each unit in a sandbox and commits an accepted unit itself. Decide once per task, when build starts, by running `/usr/local/bin/keelctl status` in the repo (always that absolute path, never a bare keelctl; the careful hook denies it):

| Exit | Do |
|---|---|
| 0 | keeld mode, below |
| 3, or `/usr/local/bin/keelctl` does not exist on this machine | No keeld for this project: build as described above, with hooks only, exactly as without keeld |
| anything else (1, 2, 4, or no answer) | Stop and tell the user what keelctl printed. Never fall back to builders from the Agent tool: an enrolled project fails closed |

In keeld mode, for each unit:

1. **Write the manifest and the brief.** `.work/<slug>/units/<unit>.yaml` and `.work/<slug>/units/<unit>.md`. The brief is the builder brief of section 0, including the `keel-unit: <id>` line. The manifest is exactly this shape (read the approved policy in `.keel/policy.yaml` first; every value must fit inside it):

   ```yaml
   apiVersion: keel/v1alpha1
   kind: Unit
   id: m3-t02                     # the tracker task id
   task: auth-refresh             # the task slug
   attempt: 1                     # +1 for each send-back
   owner: {session: 3f9a2c1b, role: builder}   # this session's id from the [keel track] note
   brief: ./m3-t02.md
   harness: {cli: claude-code, model: claude-sonnet-5-5, maxTurns: 60}   # a model from the policy's model.allow
   workspace:
     baseRef: 4e7d2a1b9c3f5e60718293a4b5c6d7e8f9012345   # 40 lowercase hex characters
     writes: ["pkg/auth/"]        # directory prefixes inside writableRoots, trailing slash
     reads: ["pkg/", "go.mod"]
   caps:
     egress: [proxy.golang.org]   # a subset of the policy's egress
   budget: {wall: 45m, cpu: 2, memGiB: 4}   # within the policy's size classes
   done:
     check: go-test               # a check name from the policy
   ```

2. **Pick baseRef.** For a unit that needs no earlier unit's work, the task's starting commit (`git rev-parse <ref>`). For one that does, run `/usr/local/bin/keelctl fetch --task <slug>` and use the `refs/keel/<slug>` tip. Units whose `writes` overlap go one at a time.
3. **Record the owner, then submit.** Write the owner to the tracker as for any dispatch (`../track/SKILL.md`, section 4), then run `/usr/local/bin/keelctl submit .work/<slug>/units/<unit>.yaml` by that plain path from the repo root (no variable, no `cd`, no symlink: the track hook reads the id from the file and refuses the submit otherwise). Run the submit as a Bash command of its own, with nothing before or after it (no `cd`, `&&`, `;` or pipe), and likewise each `status` poll and each `accept`: the hooks read keelctl's answer only from a lone call. `admitted ...` means it is running. `replayed ...` means keeld already has this exact manifest. `keeld: too many submits for this project: wait a minute` means nothing was recorded: wait a minute and submit the same manifest again, once. If it comes back again, stop and tell the user: 60 writing submits a minute (rejections count too) means something is looping. A `rejected <CODE>: ...` answer is a plan problem: fix the manifest within the policy, or ask the user. Never widen the policy yourself.
4. **Wait in the foreground.** Run `/usr/local/bin/keelctl status --task <slug> --wait 100s`, again and again, until the unit settles (it returns as soon as any run of the task changes state, and fits the Bash tool's 2-minute default timeout). Never run it in the background: the track hook reads its output. After each poll that changed something, sync the tracker (`../track/SKILL.md`, section 7).
5. **Review what came back.**
   - `Checked` with check pass: read `/usr/local/bin/keelctl run <run> --diff` and `/usr/local/bin/keelctl run <run> --output` in full and review like any builder's work (principle 6). If `--diff` answers `... try again`, wait a few seconds and read it again, at most twice. If it still says so, stop and tell the user: `the diff took too long` comes back every time for a tree whose list cannot be built in 10s. Never review a partial answer. A diff whose last line starts with `[diff truncated` is never accepted: split the unit. When one file alone cannot be shown in full (too large, binary, or not a file), splitting cannot help: tell the user the path, why it is not shown, and that keeld cannot show the file before it is accepted, so `/usr/local/bin/keelctl accept <run> --as-human` lands it unread. They read it after `/usr/local/bin/keelctl fetch --task <slug>`: with `autoMerge` off, before they merge. With `autoMerge` on, the fetch that moves their branch may be Keel's own (`fetch --task` for a later unit's baseRef), so tell them before they run `accept --as-human` that the file will reach their branch unread. If it is good, run `/usr/local/bin/keelctl accept <run>`. It answers `accepted <run> <sha> <unit>`, or `rechecking <run> <unit>` when other work landed first: keeld re-runs the check and then commits. Poll `status` again until the line no longer says `rechecking`. If the run is then not `Accepted`, read `/usr/local/bin/keelctl run <run>` for why, and accept again or send it back.
   - Not good, a failed check, `DiffRejected` or `Killed`: read `/usr/local/bin/keelctl run <run>` (and `--output`), then send it back as attempt n+1 (a new manifest with `attempt` +1 and what to fix in the brief, owner recorded again) or debug it (`../debug/SKILL.md`).
   - A `Running` attempt that must stop needs the user's `/usr/local/bin/keelctl kill <run>` at their own terminal (a human verb). Until it ends, attempt n+1 is answered `LEASE_CONFLICT`.
6. **Never commit the unit's code yourself, and never dispatch a builder with the Agent tool on this project.** keeld commits on `accept`, and the commit is what `unit.committed` names. `/usr/local/bin/keelctl enroll`, `deenroll`, `policy approve`, `kill` and `accept --as-human` ask for the person's password: tell the user the exact command, never run them.

Any answer from keelctl other than success, or exit 3 on the first status check, stops the task and goes to the user.

## 4. Autonomy

| Do it, then report | Ask first | Always stop for the user |
|---|---|---|
| Reversible code changes, branches, local runs, prototypes, subagents, opening PRs, re-running CI | Product scope, UX and taste calls, anything on the brief's "not doing" list, new runtime dependencies | Deploys, force-push to shared branches, migrations against real data, data deletion, messages to customers, weakening a gate (principle 7) |

A question that an experiment can answer is not a question for the user. Prototype it (see shape) and let the result decide.

When the user says they are stepping away ("run until done", "going to bed"), keep going without asking reversible questions. Log each decision you would otherwise have asked about as a row in `.work/<slug>/decisions.tsv` with the columns `when`, `decision`, `why`, `how to reverse`; each `when` comes from `date -u +%FT%TZ`.

## 5. Reply

Keep replies short and plain. The final reply on a task contains:

- **Goal** in one line.
- **What changed**, framed for the person who uses it and the engineer who maintains it next.
- **Evidence**: the command output or observation that shows it works. Mark anything you did not verify as inferred or a guess.
- **Decisions you can override** and any gates that were weakened.
- **PR link**, if one was opened, and the **tracker** link.
