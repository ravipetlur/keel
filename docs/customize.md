# Customize

keel is a small set of Markdown files and shell scripts. Changing it means editing those files.

## Where things live

| Want to change | Edit |
|---|---|
| The principles | `skills/keel/PRINCIPLES.md` |
| Sizes, the flow, roles and models, autonomy rules, reply format | `skills/keel/SKILL.md` |
| The tracker page or its data | `skills/track/SKILL.md`, `skills/track/template.html` |
| One phase | `skills/<phase>/SKILL.md` |
| The brief, shape or PR layout | `skills/frame/brief.md`, `skills/shape/shape.md`, `skills/ship/PR.md` |
| What gets blocked or asked about | `hooks/careful.sh` |
| What counts as weakening a gate | the `patterns` list in `hooks/gate-guard.sh` |
| What the secrets guard denies or asks about | `hooks/secrets-guard.sh` |
| Which key formats the paste hook blocks | the pattern list at the end of `hooks/secrets-paste.sh` |
| Which times a tracker or decision-log write may hold | `hooks/clock-guard.sh` (the exempt keys are in its `item_check`) |
| Which events are logged, what the dispatch gate and Stop check require | `hooks/track.sh` (its `SYNC` list names the events that must reach the tracker) |
| Lease length and claim rules | sections 4 and 5 of `skills/track/SKILL.md` |

After an edit, run `/plugin` and update keel, or reinstall it, so Claude Code picks up the change.

## Rules for changing keel

1. **Keep skills short.** Strong models don't need step-by-step instructions. Say the goal, the bar for done, and the hard limits.
2. **Turn repeated mistakes into code, not more words.** If you keep adding the same instruction, write a hook, lint or test instead.
3. **Prove a change helps.** Run the same few real tasks with and without the change. Keep it only if the results get better.
4. **Test hook changes.** Add a case to `tests/hooks.test.sh` and run it.

## Common tweaks

**Make S tasks lighter or heavier.** Edit the S row of the size table in `skills/keel/SKILL.md`.

**Commit the `.work/` files on big tasks.** Step 4 of "Open the task" in `skills/keel/SKILL.md` already allows this for L. Widen it if you want.

**Share lessons with your team.** Move `.work/learnings.md` to a committed path such as `docs/learnings.md`, and update `skills/learn/SKILL.md` to match.

**Change which model plays which role.** Edit the roles table in section 0 of `skills/keel/SKILL.md`. The `Agent model` column is what keel passes when it starts a subagent (`sonnet`, `fable`, `opus`). Update the `roles` line in `skills/track/SKILL.md` and the Roles block in `skills/ship/PR.md` to match.

**Use a different second model for review.** `review` tries the `codex` CLI first, then a subagent on a different model, then fresh subagents. Reorder that list to suit what you have.

**Track S tasks too.** Change the "When" line in `skills/track/SKILL.md`.

**Quieter tracking.** Set `KEEL_BEAT_SECS=300` for fewer heartbeats, `KEEL_TRACK_GATE=off` to keep the event log without the dispatch gate and Stop check, or `KEEL_TRACK=off` to turn the `track` hook off. These go in the `env` block of your Claude Code settings.
