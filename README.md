# autodev-maxxing

Run a Claude Code session unattended in a disposable Azure Container Instance. It clones your repo,
cuts a branch, plans, files the plan as a GitHub issue, implements it test-first, commits in batches,
pushes, opens a PR, and deletes its own container.

The premise that shapes every design decision: **nobody is watching.** A run starts, and the next
human contact is a GitHub notification some hours later.

```
laptop                                  ACI container (disposable)
──────                                  ──────────────────────────
intake + interview
preflight  ─────────────────────────▶
run spec (JSON)  ──── az container create ────▶  bootstrap → clone → branch
                                                 PLAN (brainstorming → writing-plans)
                                                   └─▶ GitHub issue  ◀── status heartbeat, 60s
                                                 EXECUTE (TDD, batched commits)
                                                   └─▶ issue body kept current
                                                 LAND (push, PR)
                                                 self-delete, exit 0
```

## What this costs, before you install it

A run bills Azure Container Instances for its wall-clock life (default cap 4h) plus Claude usage
(default cap $15, passed to `claude --max-budget-usd`). Both caps are enforced in-container. The
single most expensive failure mode is a container that cannot delete itself, so preflight refuses to
launch unless the managed identity can prove it holds `Contributor` on the resource group.

## Requirements

| | |
|---|---|
| Azure subscription | with quota for 4 vCPU / 16 GB in your chosen region |
| Region | one that offers Anthropic models — `eastus2` does, `westus2` offers zero |
| Docker | to build and push the runner image |
| GitHub fine-grained PAT | `contents:write`, `issues:write`, `pull_requests:write`, `workflows:write`, `metadata:read`, `actions:read` |
| `superpowers` plugin | `/plugin marketplace add obra/superpowers-marketplace` then `/plugin install superpowers@superpowers-marketplace` |

The `superpowers` plugin is the only plugin dependency and it is baked into the runner image at build
time, not fetched at container start — a network fetch during startup is exactly the unattended
failure mode this design exists to remove.

## Install

```
/plugin marketplace add andrewcchoi/autodev-maxxing
/plugin install autodev-maxxing
```

Then say "set up autodev" and follow `references/azure-setup.md` — a one-time pass that creates the
resource group, the managed identity that lets a run delete itself, the container registry, the
runner image, and your model provider.

After that, describe what you want built. The skill runs an interview, shows you a run spec and a
cost estimate, and waits for an explicit yes before spending anything.

## What makes it safe to leave alone

Each of these exists because some failure mode would otherwise end with a silently dead container, an
orphaned Azure bill, or work that happened and then evaporated.

- **The container always exits 0.** ACI may restart a container that exits nonzero even under
  `--restart-policy Never`, which would resurrect a crashed agent into a billing loop.
- **Status is pushed, not pulled.** ACI truncates logs to 16 KB once a container stops, so the run
  posts to a GitHub issue comment on a 60s heartbeat and writes its post-mortem *before* exiting.
- **Force-land from any phase.** Wall-clock, spend and stall rails all route to the same path: push
  whatever is committed, open the PR, report, delete. A cut-short run still leaves reviewable work.
- **Credentials never enter the image.** Secrets arrive as ACI *secure* environment variables, which
  cannot be read back out of the control plane. The clone token is stripped from `.git/config`
  immediately after cloning.
- **A repo guard confines writes** to the target repo, enforced by a git hook rather than trusting
  the agent's own restraint.
- **Every run leaves a trace.** Before it deletes itself the container posts a `## Trace` comment:
  which subagents ran, which skills loaded, tool counts, models, and the cost of each `claude -p`
  call. Optionally it also uploads the full transcripts to a private blob container
  (`azure.transcripts`), fetched with `scripts/transcripts.sh`.
- **Preflight fails closed.** Write permissions are verified with non-destructive probes that create
  nothing; anything inconclusive refuses the launch.

## Planners

The PLAN phase is pluggable. A planner is two files baked into the image — a prompt block and a
manifest of the plugins it needs — selected by `plan.planner` in the run spec. The stock planner is
`superpowers:brainstorming` to settle an approach, then `superpowers:writing-plans` to decompose it.

Adding one is additive: drop `planners/<name>.txt` and `planners/<name>.plugins` into the build
context. The entrypoint, the rails and the phase machine do not change — the planner must never
become a reason to fork the machinery that self-deletes the container.

Images advertise which planners they carry, and preflight refuses a spec that asks for one the image
does not have.

## Docs

| | |
|---|---|
| `skills/autodev-maxxing/SKILL.md` | the operating procedure Claude follows |
| `references/azure-setup.md` | one-time infrastructure |
| `references/runner-contract.md` | the run spec schema and the laptop↔container contract |
| `references/troubleshooting.md` | ACI-specific failure modes |

## License

MIT. See `LICENSE`.
