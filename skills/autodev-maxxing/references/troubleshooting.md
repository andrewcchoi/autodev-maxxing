# Troubleshooting a run

Diagnosis order matters here, because the most common failures are also the cheapest to check and
the platform's own quirks masquerade as agent failures.

## First: where is the evidence?

| Source | Survives container death? | Use for |
|---|---|---|
| GitHub issue — status comment | **yes** | last known phase, task, test state, spend |
| GitHub issue — milestone comments | **yes** | the timeline: what phase was reached, what broke |
| GitHub branch / draft PR | **yes** | what work actually landed |
| GitHub issue — `## Trace` comment | **yes** | posted by every run just before self-delete: subagents (`Agent`/`Task` calls, main vs inside subagents), skills loaded, tool counts, models, cost/turns/minutes per `claude -p` call |
| `transcripts.tar.gz` blob | **yes**, if `azure.transcripts` is set | the full session transcripts, subagents included: `scripts/transcripts.sh --spec <spec>` |
| `az container logs` / `scripts/logs.sh` | **16 KB / 1,000 lines only** | last gasp, if you catch it; while running, an `EVENT {…}` line per tool call |
| `az container show` | until deleted | exit code, restart count, events |

ACI keeps 4 MB of log while running and **16 KB or 1,000 lines** once stopped. Both are hard limits.
If the run is still alive, capture logs *now* — that option disappears the moment it stops.

```bash
az container logs -g rg-autodev -n autodev-<runid> > /tmp/run.log   # do this first
az container show -g rg-autodev -n autodev-<runid> \
  --query '{state:instanceView.state,restarts:containers[0].instanceView.restartCount,
            exit:containers[0].instanceView.currentState.exitCode,
            events:containers[0].instanceView.events[-5:].[message]}' -o json
```

`scripts/logs.sh --spec <spec>` wraps `az container logs` and, when the Windows az CLI crashes on
non-ASCII log text (`UnicodeEncodeError: 'charmap' codec…`), falls back to the ARM REST logs API.
`grep '^EVENT '` on its output gives every tool call so far, which the status comment (5 calls a
minute) never shows.

No `## Trace` comment usually means the container died before `self_delete` (OOM, hard crash). A
trace that says "trace.sh failed or timed out" means the comment was posted but the summary was not
built — check the log for the `warn:` line. "Transcripts upload: upload FAILED" means the SAS was
refused: it expired (the run outlived its wall cap plus 30 minutes) or its signer, the person who
launched, lacks **Storage Blob Data Contributor** on the container; preflight checks the latter.
"skipped — no upload SAS" means the run was launched by a `launch.sh` that predates the SAS.

## Symptom → cause

### The issue was never created

The run died in BOOTSTRAP or PLAN. Almost always one of:

- **clone failed** — PAT lacks `contents:read`, or the repo name in the spec is wrong. Re-run
  preflight; the empty-body probes name the exact missing permission from the
  `X-Accepted-GitHub-Permissions` header.
- **provider smoke test failed** — the entrypoint deliberately refuses to start real work if one
  cheap inference call fails. On Foundry this usually means the pinned model name has no deployment.
  Foundry performs no startup model check, so this is the *designed* place for that to surface.
- **image pull failed** — ACR admin creds disabled, or the tag does not exist.

### Status stopped updating but the container is Running

Distinguish two very different situations:

- **Agent wedged.** The stall watchdog should catch this within `stall_sec` and force-land. If it
  did not, check that `events.jsonl` is being written — if the `PostToolUse` hook is not firing, the
  watchdog is blind. The most likely cause is the runner having been invoked with `--bare`, which
  skips hooks entirely. It must not be.
- **Heartbeat broken, run healthy.** Check `heartbeat.log` in the container. The heartbeat backs off
  to 8 minutes on repeated failure and never kills the run, so a quiet status comment with a growing
  commit count means status broke, not the work.

### Container restarted and the agent ran twice

This is ACI behaviour, not an agent bug: Microsoft documents that the platform **may restart a
container that exits nonzero even under `--restart-policy Never`**. The entrypoint therefore traps
everything and always `exit 0`.

If you see `restartCount > 0`, something bypassed the trap — a `SIGKILL` (OOM) or a hard crash in
bash itself. Check for OOM first:

```bash
az container show -g rg-autodev -n autodev-<runid> \
  --query 'containers[0].instanceView.events[?contains(message,`Killed`)||contains(message,`OOM`)]' -o json
```

Remedy: raise `--memory`. ACI allows up to 240 GB and 31 vCPU; the practical ceiling before needing
a quota increase is 4 vCPU / 16 GB.

### Ran out of disk

ACI gives 50 GB, which is generous — but a monorepo plus `node_modules` plus a Rust `target/` plus a
Gradle cache can still reach it. Check the bootstrap output for which toolchains installed. Remedy is
usually to narrow `scope.allow` so the agent does not build the whole world.

### The agent could not fix CI

`workflows: write` lets it *push* changes to `.github/workflows/`; `actions: read` lets it *see*
whether the run passed. Missing the latter produces an agent that pushes a CI fix and then cannot
tell whether it worked — it will often loop. Preflight warns about this; take the warning seriously.

### `gh` calls rejected with exit 78

That is the repo guard working as designed — something tried to reach a repo other than the one in
the run spec. Check the issue comments for what the agent was attempting. Legitimate causes: a task
that genuinely needs a second repo (re-scope the run), or the agent following a cross-repo link.

### Push rejected / no credentials

The credential helper only emits the PAT for the one allowed repo path, and requires
`credential.useHttpPath=true`. If pushes fail with no credential at all, verify that config survived
— some tooling resets global git config.

### Container will not delete itself

Check the UAMI role assignment first; it is the usual cause and preflight tests for it:

```bash
az role assignment list --assignee <principalId> \
  --scope /subscriptions/<sub>/resourceGroups/rg-autodev -o table
```

Sweep orphans regardless — every group is tagged with an expiry at launch:

```bash
~/.claude/skills/autodev-maxxing/scripts/teardown.sh --reap --rg rg-autodev
```

Consider running that reap on a schedule. Self-delete is the primary path, but a hard crash can kill
the container before it runs, and an orphaned group bills quietly.

### Everything looks fine but the PR is empty

The agent committed nothing. Check `commands.json` in the milestone comments — if
`"confidence": "low"`, detection never found a test command, and a TDD loop with no working test
command spins without producing anything. Fix by putting an explicit command table in the repo's
`CLAUDE.md`; that source has the highest detection precedence for exactly this reason.

## Getting into a live container

`az container exec` exists but is severely limited: **single process, no command arguments, no
chaining.** `sh -c "a && b"` is documented as impossible. So this is a human shell of last resort,
never a scripted control channel:

```bash
az container exec -g rg-autodev -n autodev-<runid> --exec-command /bin/bash
```

Inside, the useful paths are `/home/autodev/state/` (status, events, log, spec) and
`/home/autodev/work/` (the repo).

## When the run was simply wrong

If the agent built the wrong thing, that is a spec problem, not a platform problem. The issue body
holds the plan it committed to and the "Plan changes" section holds every revision with reasons —
read those before blaming execution. Nine times out of ten the goal was under-specified, and the
fix is sharper acceptance criteria at intake rather than anything in this document.
