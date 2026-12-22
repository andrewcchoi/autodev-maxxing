# Runner contract

Everything the laptop and the container agree on. The run spec is the *only* channel — once
`az container create` returns, there is no way to send the container more information.

## Contents

- [Run spec schema](#run-spec-schema)
- [Environment the container receives](#environment-the-container-receives)
- [Phase state machine](#phase-state-machine)
- [Status protocol](#status-protocol)
- [GitHub issue layout](#github-issue-layout)
- [Toolchain detection](#toolchain-detection)
- [Caps and the watchdog](#caps-and-the-watchdog)
- [Force-land](#force-land)
- [Trace and transcripts](#trace-and-transcripts)

## Run spec schema

Written to `/tmp/autodev/<runid>/spec.json` on the laptop, passed to the container base64-encoded in
`AUTODEV_SPEC`. Keep it under ~30 KB; ACI environment variables are not a bulk transport.

```jsonc
{
  "run_id": "7f3a2c",                      // short, unique; names the container group and branch
  "goal": "Cap retry backoff at 30s and cover it with a regression test",
  "acceptance": [                          // definition of done; becomes the issue checklist
    "A new test fails before the change and passes after",
    "uv run pytest is green",
    "uv run ruff check . && uv run mypy src are clean"
  ],
  "repo": {
    "full_name": "acme/widget-service",
    "clone_url": "https://github.com/acme/widget-service.git",
    "default_branch": "main",
    "branch": "autodev/retry-backoff-7f3a2c"
  },
  "scope": {
    "allow": ["src/**", "tests/**"],       // advisory: given to Claude in the prompt
    "deny":  [".github/**", "infra/**"]    // enforced: repo-guard blocks writes here
  },
  "caps": {
    "wall_clock_sec": 14400,               // 4h  — hard SIGTERM, then force-land
    "max_spend_usd": 15,                   // passed to claude --max-budget-usd
    "stall_sec": 1200                      // 20m with no commit and no test run
  },
  "landing": {
    "pr": "draft",                         // "draft" | "ready" | "none"
    "reviewers": [],
    "labels": ["autodev"]
  },
  "provider": {
    "kind": "foundry",                     // "foundry" | "apikey"
    "models": {                            // pinned; Foundry has no startup model check
      "opus":   "claude-opus-4-5",
      "sonnet": "claude-sonnet-4-5",
      "haiku":  "claude-haiku-4-5"
    }
  },
  "azure": {
    "resource_group": "rg-autodev",
    "container_group": "autodev-7f3a2c",
    "uami_resource_id": "/subscriptions/.../userAssignedIdentities/uami-autodev",
    "image": "<registry>.azurecr.io/autodev-runner:7",
    "cpu": 4,
    "memory_gb": 16,
    "transcripts": {                       // OPTIONAL; absent = no upload, nothing else required
      "account": "stautodevtx",            // storage account, ^[a-z0-9]{3,24}$
      "container": "autodev-transcripts"   // private blob container, ^[a-z0-9][a-z0-9-]{2,62}$
    }
  },
  "plan": {
    "issue_number": null,                  // filled in by the container once it files the plan
    "planner": "superpowers"               // names planners/<name>.txt in the image; see below
  }
}
```

`plan.issue_number` is null at launch by design. The container files the issue and writes the number
into its own copy of the spec — the laptop discovers it by searching the repo for the run-id label.

### `plan.planner`

The one field whose valid values depend on **which image you launch against**. It names a pair of
files baked into the image:

| File | Contents |
|---|---|
| `/opt/autodev/planners/<name>.txt` | the PLAN-phase prompt block, spliced into the plan prompt verbatim |
| `/opt/autodev/planners/<name>.plugins` | plugin directories that planner requires, one per line, `#` comments allowed |

Defaults to `superpowers`, the only planner the standard image carries. The value is constrained to
`^[a-z0-9-]+$` before it is joined to a path — it arrives from the spec, and `../../etc/shadow` is a
plausible typo even where it is not an attack.

Resolution happens in the first seconds of BOOTSTRAP, not at PLAN. A spec naming a planner the image
does not carry costs 30 seconds and a message listing what the image *does* carry, rather than the
20 minutes the stall watchdog needs to notice a wedged planning call with the container billing
throughout. The build applies the matching assert: every planner in an image must have its plugins in
that image, so an incomplete build fails `docker build` instead of a run.

Adding a planner is therefore additive — drop two files into the build context. The entrypoint,
the rails and the phase machine do not change, which is the point: the planner must never be a reason
to fork the machinery that self-deletes the container.

### `azure.transcripts`

Optional. When set, `launch.sh` signs a user-delegation SAS as the person launching (create+write
on `<run_id>/transcripts.tar.gz` only, HTTPS only, until the wall cap plus 30 minutes) and passes it
as `AUTODEV_TRANSCRIPTS_SAS`; the runner uploads the full session transcripts with it just before it
self-deletes — see [Trace and transcripts](#trace-and-transcripts). Launch refuses to start if it
cannot sign the SAS. The UAMI holds no storage role. When absent nothing is uploaded and nothing new
is required: no storage account, no role, no preflight flags. One-time setup is in
`azure-setup.md` → *Optional: full transcripts*.

## Environment the container receives

Split deliberately. Anything in `--secure-environment-variables` cannot be read back out of the Azure
control plane; anything in `--environment-variables` can be read by anyone with Reader on the RG.

| Variable | Transport | Notes |
|---|---|---|
| `AUTODEV_SPEC` | **secure** (base64) | Unset once decoded into `$STATE/spec.json`; the agent never sees it. |
| `GH_TOKEN` | **secure** | Fine-grained PAT. Never logged, never echoed into the issue. Written to `$STATE/gh_token` (0600) and kept out of the agent's environment: the repo guard's `gh` shim and git credential helper read the file. |
| `AUTODEV_TRANSCRIPTS_SAS` | **secure** | Only with `azure.transcripts`: the upload SAS. Moved into an unexported variable at start; the agent never inherits it. |
| `ANTHROPIC_API_KEY` | **secure** | Only when `provider.kind == "apikey"`. |
| `CLAUDE_CODE_USE_FOUNDRY` | plain | `1` when `provider.kind == "foundry"`. |
| `AZURE_CLIENT_ID` | plain | UAMI client id, for `DefaultAzureCredential`. |
| `ANTHROPIC_DEFAULT_OPUS_MODEL` etc. | plain | Pinned from `provider.models`. |
| `CLAUDE_CONFIG_DIR` | plain | `/home/autodev/.claude`. Keeps config off the bind path. |
| `DISABLE_AUTOUPDATER` | plain | `1` — a mid-run CLI upgrade is an unnecessary variable. |

## Phase state machine

```
BOOTSTRAP ──▶ PLAN ──▶ EXECUTE ──▶ LAND ──▶ DONE
    │           │          │          │
    └───────────┴──────────┴──────────┴───▶ FORCE_LAND ──▶ (self-delete, exit 0)
```

Every phase transition writes `.autodev/status.json` and posts a **milestone comment** to the issue.
Milestones accumulate into a durable timeline — this is what substitutes for a log sink, given ACI
discards all but 16 KB once the container stops.

- **BOOTSTRAP** — repo guard, clone, branch, toolchain detection, provider smoke test.
- **PLAN** — the runner files the GitHub issue first, then Claude runs the planner named by
  `plan.planner` and edits the task list into the issue body. The stock planner is
  `superpowers:brainstorming` to settle an approach, then `superpowers:writing-plans` to decompose it.
  The issue *is* the plan; there is no separate plan file of record. Every planner prompt tells its
  skills that the interview already happened on the laptop, because none of them is written for an
  empty room.
- **EXECUTE** — per task: RED (write a failing test), GREEN (make it pass), REFACTOR, commit. The
  issue checklist is ticked as tasks complete. Plan revisions edit the issue body in place with a
  short "plan changed because…" note, so the history of the plan is visible.
- **LAND** — push, open the PR, final issue comment linking the two.
- **FORCE_LAND** — reachable from any phase. See below.

## Status protocol

Three files under `/home/autodev/state/` — deliberately **outside** the cloned worktree, so that
force-land's `git add -A` cannot sweep runner state into a commit. The entrypoint also adds
`/.autodev/` to `.git/info/exclude` as a second line of defence.

**`status.json`** — current state, rewritten on every transition and every heartbeat tick.

```jsonc
{
  "run_id": "7f3a2c", "phase": "EXECUTE",
  "task": {"index": 4, "total": 9, "title": "narrator guard regression test"},
  "started_at": "2026-08-09T13:20:11Z", "updated_at": "2026-08-09T14:32:07Z",
  "branch": "autodev/cast-overflow-7f3a2c", "commits": 6,
  "tests": {"cmd": "uv run pytest", "pass": 47, "fail": 0, "at": "2026-08-09T14:31:58Z"},
  "spend_usd": 3.10, "tokens": 412000,
  "issue": 61, "pr": null,
  "health": "ok"                          // ok | retrying | stalled | force_landing
}
```

**`events.jsonl`** — append-only, written by a `PostToolUse` hook rather than by Claude choosing to
report. A hook fires whether or not the model remembers to narrate, which is exactly the property an
unattended run needs.

Each event is also copied to the container log as it happens, as a line `EVENT {"t":…,"kind":…,
"summary":…}` (a `tail -F` of `events.stream`, an untrimmed copy, started before BOOTSTRAP). The status comment samples only the last 5
calls a minute, so `scripts/logs.sh` is the only full live record while the run is up. Summaries:
`Bash` → the command, `Read`/`Edit`/`Write` → the path, `Grep`/`Glob` → the pattern, `Agent`/`Task`
→ `<subagent_type>: <description>`, `Skill` → the skill name; a call made inside a subagent is
prefixed `[in <agent_type>] `. All are redacted and cut to 140 chars; the file is capped at 5000
lines.

**`claude-<HHMMSS>-rc<rc>.out`** — a copy of each `claude -p` result (`claude.out` is overwritten by
the next call; a `-N` suffix keeps two results from the same second apart). A call cut off by SIGTERM
is saved by `self_delete` as `rcterm`. The trace reads cost, turns, duration and `modelUsage` from
these.

**`heartbeat.log`** — last N heartbeat results, so a failing heartbeat is itself diagnosable.

`runner/heartbeat.sh` runs every 60s: reads `status.json` + the tail of `events.jsonl`, renders the
status block, and `PATCH`es the pinned issue comment. It never creates a second comment — one comment
edited in place, so the issue stays readable. If the PATCH fails it retries with backoff and records
the failure; it never kills the run, because losing status is not a reason to lose the work.

## GitHub issue layout

```
Title:  [autodev] <goal, trimmed to ~70 chars>
Labels: autodev, autodev:<run_id>

Body:   ## Goal / ## Acceptance criteria / ## Plan (checklist, ticked live)
        ## Plan changes  ← appended when the agent revises, with reasons

Comment 1 (pinned, edited in place)  ← the live status block
Comment 2..n (milestones)            ← phase transitions, test-red events, the post-mortem
```

The `autodev:<run_id>` label is how the laptop finds the issue without being told the number.

## Toolchain detection

`runner/bootstrap-project.sh` writes `.autodev/commands.json`:

```jsonc
{ "install": "uv sync", "test": "uv run pytest", "lint": "uv run ruff check .",
  "typecheck": "uv run mypy src", "detected_from": "CLAUDE.md + pyproject.toml",
  "confidence": "high" }
```

Precedence, highest first — earlier sources are more likely to be *correct* rather than merely
present:

1. `CLAUDE.md` / `AGENTS.md` — an explicit command table beats any inference
2. `Makefile` / `Justfile` targets named test/lint/check
3. Ecosystem manifests: `pyproject.toml`, `package.json` scripts, `go.mod`, `Cargo.toml`, `pom.xml`,
   `build.gradle`, `Gemfile`, `*.csproj`, `mix.exs`
4. CI workflow files — what CI actually runs is ground truth, even when undocumented

When confidence is low the runner does not guess: it marks `"confidence": "low"` and instructs Claude
to establish the commands empirically before writing any code, then rewrite the file. Getting the
test command wrong poisons every TDD cycle downstream, so it is worth a few minutes up front.

## Caps and the watchdog

Three independent rails, because each catches a different runaway:

| Rail | Mechanism | Catches |
|---|---|---|
| Wall clock | background timer → `SIGTERM` → force-land | slow but working |
| Spend | `claude --max-budget-usd` per invocation, plus accumulation across invocations from `total_cost_usd` in `--output-format json` | expensive loop |
| Stall | no new commit **and** no new test run within `stall_sec` | wedged session |

The stall watchdog is the one that earns its keep — time and money caps both let a wedged agent burn
the entire window. On first stall it kills the session and resumes once with an explicit "you appear
stuck, here is what you were doing" recovery prompt. A second stall force-lands.

If `total_cost_usd` is absent or zero — plausible on Foundry, where per-run cost reporting is
unverified — the runner **logs loudly that the spend rail is not enforced** and continues on the
other two. A cap that silently never fires is worse than no cap, because it reads as protection.

## Force-land

Reachable from any phase, and the reason nothing is ever lost:

1. `git add -A && git commit` the work in progress (empty commit is fine; an empty tree is not a
   reason to skip the push)
2. `git push` the branch
3. Open a **draft** PR titled `[autodev][FAILED] <goal>`, body = what worked, what broke, the last
   50 events, and the tail of the session log
4. Post the post-mortem as a final issue comment — **this happens before the container exits**,
   because afterwards only 16 KB of log survives
5. `self_delete`: upload the transcripts if configured, post the `## Trace` comment, then
   `az container delete --yes` via the UAMI — see below
6. **`exit 0`** — never nonzero, or ACI may restart the container and re-run the agent

Step 4 before step 5 is not stylistic. It is the only durable record.

## Trace and transcripts

The transcripts under `$CLAUDE_CONFIG_DIR/projects/` are the only record of what the run's Claude
sessions did — which subagents ran, which skills loaded, which models answered — and they are deleted
with the container. So every path that ends the run (DONE, force-land, SIGTERM/SIGINT via force-land)
goes through `self_delete`, which runs at most once and does, in order:

1. **Transcripts upload**, only when `azure.transcripts` is set: a redacted copy of the projects
   folder, `events.jsonl`, `events.stream`, `session.log` and `claude-*.out` goes into one tar.gz,
   PUT to `<container>/<run_id>/transcripts.tar.gz` with `curl` and the launch's SAS (from a 0600
   curl config, never argv). No login, and never as the managed identity. Invalid names, a missing
   SAS or a failed upload log a `warn:` line and add a note to the trace; they never fail the run.
   Fetch it with `scripts/transcripts.sh --spec <spec.json>`.
2. **Trace comment**: `runner/trace.sh` (under a 120 s timeout, output scrubbed) builds a `## Trace`
   issue comment, posted once. If it fails or times out a one-line fallback `## Trace` is posted.
3. **MI login**, once (`az login --identity`), for the delete.
4. **Delete** — unless `AUTODEV_NO_SELF_DELETE=1` or the MI login failed (warned; the reaper catches
   it).

Nothing in steps 1–3 can stop step 4 or the exit-0 invariant: each failure is a log line.

The `## Trace` comment has these sections:

| Section | From |
|---|---|
| Claude Code version | `claude --version` |
| Transcripts: N main / M subagent files, sidechain messages | `projects/<cwd-slug>/<session>.jsonl` vs `…/<session>/subagents/agent-<id>.jsonl` |
| Agent/Task calls from the main sessions / from inside subagents | `tool_use` blocks named `Agent` (older `Task`): `` `subagent_type`: description `` |
| Skills loaded | `tool_use` blocks named `Skill` |
| Tool calls, main sessions / subagents | counts per tool name |
| Models | `.message.model` counts, main vs subagents |
| Each claude -p call | `claude-<HHMMSS>-rc<rc>.out`: cost, turns, minutes, cost per model |
| Transcripts upload | where the tarball went, or why it did not |

Token shapes (`github_pat_`, `ghp_/ghs_/gho_/ghu_/ghr_`, `sk-ant-`, URL `user:pass@`, the run's own
`GH_TOKEN`) are redacted, and the comment is capped at 60000 chars (GitHub's limit is 65536).
