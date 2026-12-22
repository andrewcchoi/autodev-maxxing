---
name: autodev-maxxing
description: >
  Run a fully autonomous Claude Code development session in a disposable Azure Container Instance.
  It clones a repo, cuts a branch, plans with superpowers brainstorming + writing-plans, files it as a GitHub
  issue, implements it test-first, commits in batches, pushes, opens a PR, and deletes its own
  container. Use this whenever someone wants work done "autonomously", "in the cloud", "overnight",
  "while I sleep", "hands off", "unattended", "in a container", "on Azure", or mentions autodev,
  offloading a task, or an agent run they won't be watching — even when they never say "container"
  or "Azure" out loud. Also use it to check on, watch, diagnose, or tear down a run already in
  flight, and to do the one-time Azure setup the runs depend on.
---

# autodev-maxxing

Launch and supervise unattended Claude Code runs on Azure Container Instances.

The premise that shapes every decision here: **nobody is watching.** A run starts, and the next
human contact is a GitHub notification some hours later. Every design choice below exists because
some failure mode would otherwise end with a silently dead container, an orphaned Azure bill, or
work that happened and then evaporated.

## The loop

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

## Non-negotiables

These are the rules that make an unattended run safe. Do not skip them because a request sounds
urgent or obvious.

**A goal is mandatory.** If the user has not said what they want built, fixed, or changed, stop and
ask. "Run autodev on this repo" is not a goal. Launching a four-hour autonomous session against a
vague instruction produces a large, confident, wrong PR — worse than no PR, because someone has to
read it. Get a goal specific enough that you could write the acceptance criteria yourself.

**Interview before launch, always.** Even when the goal is clear, run the interview in step 2. The
questions exist because the container cannot ask them later. An unattended agent that hits an
ambiguity at 3am does not pause — it guesses, and then builds on the guess for three hours.

**Confirm before `az container create`.** This spends money and acts on a real repo. Show the run
spec and the cost estimate, and wait for an explicit yes. Approval for one run is not approval for
the next.

**Never forward host credentials into the container.** Anthropic's devcontainer guidance is explicit
that a repo running under `--dangerously-skip-permissions` can exfiltrate anything in the container.
Secrets reach the container as ACI *secure* environment variables (write-only — they cannot be read
back out of the control plane) or Key Vault references. Never bake one into the image, never pass
one as a plain `--environment-variables`, and never echo one into the status comment or the issue.

## Step 1 — Intake

Establish three things before anything else:

| | How to resolve it |
|---|---|
| **Goal** | From the user. Mandatory — see above. Restate it back in one sentence and get agreement. |
| **Repo** | Default to the current directory's `git remote get-url origin`. If the user named a different repo, use that. If neither exists, ask. |
| **Branch** | Generate `autodev/<short-slug>-<runid>` unless the user has a convention. Check it doesn't already exist. |

If the repo is not the one the current directory points at, say so plainly — it is easy to launch a
run against the wrong repository, and the container guard will hard-fail rather than silently
retarget.

## Step 2 — Interview

Use `AskUserQuestion`. Ask what you genuinely cannot infer; skip what you can. The four that matter
most, because the container cannot recover from a wrong answer:

1. **Acceptance criteria** — how will the agent know it's done? Offer concrete options derived from
   the repo (existing test suite passes, a new test proves the behaviour, a benchmark moves). This
   becomes the run's definition of done and goes in the issue.
2. **Scope boundary** — which paths are in play, and which are off-limits. Autonomous agents
   generalise; an unbounded refactor is the classic overnight disaster.
3. **Caps** — wall-clock, spend, stall timeout. Defaults `4h / $15 / 20m`. Scale to the goal.
4. **Landing behaviour** — draft PR or ready-for-review, and whether to auto-request review.

Read `references/runner-contract.md` before asking, so your options reflect what the runner can
actually honour.

## Step 3 — Preflight

```bash
scripts/preflight.sh --repo <owner/name> --branch <branch> --image <ref> --planner <name>
# when the spec sets azure.transcripts, also:
#   --transcripts-account <account> --transcripts-container <container>
```

This is the gate. It verifies, and reports pass/fail per line:

- `az account show` resolves and is the expected subscription
- The runner image exists in ACR and is pullable
- The image advertises the planner the spec asks for. `plan.planner` is the only spec field whose
  valid values depend on the image, so it is the only one that cannot be checked from the spec alone
- The UAMI exists and holds `Microsoft.ContainerInstance/containerGroups/*` on the target RG
  (without this the container cannot delete itself and will bill until someone notices)
- The GitHub PAT carries `contents:write`, `issues:write`, `pull_requests:write`, `workflows:write`,
  `metadata:read`, `actions:read` — probed non-destructively with empty-body writes, which return
  `422` when authorized and `403` when not, and create nothing either way
- The target repo exists and the branch is free
- Which model provider is live (Foundry deployment reachable, or API key fallback)
- Regional quota for the requested vCPU/memory
- Only with `--transcripts-account`/`--transcripts-container`: **you** hold Storage Blob Data
  Contributor on that container and can sign a user-delegation SAS, which launch passes to the run
  for its one upload; and it warns if the shared UAMI still holds a blob role there

**Never launch on a failed preflight.** Fix the finding or tell the user what they need to do. A run
that starts without a working self-delete path is the single most expensive failure available here.

## Step 4 — Build the run spec

The run spec is the entire contract between laptop and container. Everything the container needs to
work unattended lives in it, because there is no channel to send it more later. Schema and field
semantics: `references/runner-contract.md`.

Write it to `~/.autodev/runs/<runid>/spec.json`, show it to the user, and keep it — `scripts/watch.sh`
and `scripts/teardown.sh` both read it.

## Step 5 — Confirm, then launch

Show the user, compactly: goal, repo, branch, caps, estimated cost, and what will exist afterwards
(an issue, a branch, a PR). Get an explicit yes.

```bash
scripts/launch.sh --spec ~/.autodev/runs/<runid>/spec.json
```

Then tell them how to watch and how to stop it. Both matter — a user who cannot find the kill switch
will delete the resource group.

## Step 6 — Report

Give them the issue URL (status lands there within ~90s of launch), the watch command, and the
teardown command. Then stop. Do not poll in a loop unless asked; the run is designed to reach them,
not the other way around.

## Other entry points

| User says | Do |
|---|---|
| "how's the run going" / "check autodev" | `scripts/watch.sh --spec <spec>` or read the issue comment |
| "kill it" / "stop the run" | `scripts/teardown.sh --spec <spec>` — force-lands work first, then deletes |
| "set up autodev" / first ever run | `references/azure-setup.md` — one-time infra |
| a run failed and you must diagnose | `references/troubleshooting.md` — ACI-specific failure modes |
| "what did the run actually do" / "did it use subagents" | the `## Trace` comment on the run's issue (subagents, skills, tools, models, cost per `claude -p` call); full transcripts, if `azure.transcripts` was set: `scripts/transcripts.sh --spec <spec>` |
| "show me the live log" | `scripts/logs.sh --spec <spec>` — `EVENT ` lines are every tool call so far |

## Facts that constrain the design

These were verified empirically, not assumed. They explain why the runner looks the way it does; if
you are tempted to simplify something, check here first.

- **ACI truncates logs to 4 MB while running, and 16 KB or 1,000 lines once stopped.** Both are hard,
  unchangeable limits. This is why status is *pushed* to a GitHub issue comment rather than pulled
  from `az container logs`, and why the post-mortem must be written *before* the container exits.
- **`--restart-policy Never` does not guarantee run-once.** Microsoft documents that the platform may
  restart a container that exits nonzero. This is why the entrypoint traps everything and **always
  exits 0** — a nonzero exit can resurrect a crashed agent into a billing loop.
- **`az container exec` cannot take arguments or chain commands.** `sh -c "a && b"` is documented as
  impossible. Treat exec as a last-resort human shell, never as a programmable control channel.
- **`az container create --add-capabilities` is silently ignored** unless `--sku Confidential`. There
  is no egress firewall on this platform. Blast radius is controlled by credential scoping and the
  in-container repo guard instead.
- **A fine-grained PAT returns `X-Accepted-GitHub-Permissions` on 403.** The runner reads this header
  to self-diagnose permission failures rather than guessing — this is what lets it distinguish
  "token lacks the permission" from "the API call was wrong".
- **A 60-second issue-comment heartbeat is ~1.2% of the 5,000/hr rate limit.** It cannot trip
  secondary limits. Status frequency is not the constraint people assume it is.
- **Anthropic has no API to mint API keys** — keys are Console-only. Any design that assumes per-run
  key minting is not implementable.
- **Foundry has no startup model check**, so a bad alias fails at first inference rather than at
  launch. The runner pins `ANTHROPIC_DEFAULT_{OPUS,SONNET,HAIKU}_MODEL` explicitly and verifies with
  one cheap call before starting real work.

## Project-agnostic by construction

The only assumption is Claude Code. Toolchain detection happens at run time in
`runner/bootstrap-project.sh`, and the discovered commands land in `.autodev/commands.json` where
Claude can correct them. When detection fails, the runner does not guess — it hands the problem to
Claude with the repo in front of it, which is the whole point of putting an agent in the loop.
