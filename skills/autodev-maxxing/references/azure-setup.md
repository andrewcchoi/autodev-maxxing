# One-time Azure setup

Run once per subscription. Everything here is idempotent — re-running is safe.

Verified end to end on 2026-08-09 against a Basic-SKU ACR in `eastus2`.

## Contents

- [1. Resource group](#1-resource-group)
- [2. Managed identity (the self-delete path)](#2-managed-identity-the-self-delete-path)
- [3. Container registry](#3-container-registry)
- [4. Build and push the runner image](#4-build-and-push-the-runner-image)
- [5. Model provider](#5-model-provider)
- [6. GitHub token](#6-github-token)
- [7. Verify](#7-verify)
- [Optional: full transcripts](#optional-full-transcripts)

## 1. Resource group

Keep autodev in its own RG. The reaper (`teardown.sh --reap`) deletes container groups by tag inside
one RG, and giving it a dedicated blast radius means a bug there cannot touch production resources.

```bash
RG=rg-autodev
LOC=eastus2          # not westus2 — it offers zero Anthropic models (verified)
az group create -n "$RG" -l "$LOC" -o none
```

## 2. Managed identity (the self-delete path)

This is the most consequential step. Without it the container cannot delete itself, and a run that
crashes bills until a human notices.

```bash
SUB=$(az account show --query id -o tsv | tr -d '\r')
az identity create -g "$RG" -n uami-autodev -o none

UAMI_ID=$(az identity show -g "$RG" -n uami-autodev --query id -o tsv | tr -d '\r')
PRINCIPAL=$(az identity show -g "$RG" -n uami-autodev --query principalId -o tsv | tr -d '\r')

# Scoped to the RG only — enough to delete its own container group, nothing wider.
az role assignment create --assignee "$PRINCIPAL" --role Contributor \
  --scope "/subscriptions/$SUB/resourceGroups/$RG" -o none

echo "$UAMI_ID"    # goes in the run spec as azure.uami_resource_id
```

Role assignments take up to a minute to propagate. If preflight reports the assignment missing right
after creating it, wait and re-run before assuming it failed.

## 3. Container registry

An existing ACR works. **Watch capacity.** Basic SKU includes 10 GB and the built runner image is
~2.8 GB uncompressed; one image is comfortable, a long tag history is not. Overage on Basic bills
silently, which is why preflight warns past 85% full — heed that warning rather than pushing through
it. Retagging costs nothing, since a rebuild that only changes the planner or runner files reuses
every base layer.

Prune old tags with `az acr repository delete -n "$ACR" --image autodev-runner:<tag>` once no spec
references them. This is part of why the runner uses a slim base rather than `universal:2-linux`,
which is 3.84 GB compressed on its own.

```bash
ACR=<your-registry-name>            # or: az acr create -g "$RG" -n <name> --sku Basic
az acr show -n "$ACR" --query loginServer -o tsv
az acr update -n "$ACR" --admin-enabled true -o none   # launch.sh uses admin creds to pull
```

## 4. Build and push the runner image

One plugin must be copied into the build context first. It is **required** — the entrypoint aborts
the run if it is missing, and the Dockerfile fails the build, so a misconfigured image can never
reach a 3am run.

| Plugin | Supplies | Why it is baked in |
|---|---|---|
| `superpowers` ≥ 4.2.0 | `brainstorming` + `writing-plans` (the two PLAN passes), `test-driven-development` (the EXECUTE loop), `systematic-debugging`, `verification-before-completion` | On a marketplace, but fetching at container start adds a network failure mode to an unattended run |

It is the *only* plugin dependency, and that is deliberate. It installs from the public
`obra/superpowers-marketplace`, so anyone holding this skill can build the image. A planner that
exists only on one laptop would make the whole skill unshippable.

If it is not installed yet: `/plugin marketplace add obra/superpowers-marketplace` then
`/plugin install superpowers@superpowers-marketplace`.

```bash
SKILL=~/.claude/skills/autodev-maxxing
BUILD=$(mktemp -d)
cp -r "$SKILL/runner/." "$BUILD/"
mkdir -p "$BUILD/plugins"

# Resolve the installed copy rather than pinning a version path — superpowers moves.
SP=$(jq -r '.plugins["superpowers@superpowers-marketplace"][0].installPath' \
       ~/.claude/plugins/installed_plugins.json)
[ -f "$SP/.claude-plugin/plugin.json" ] \
  || { echo "superpowers not installed — see above"; exit 1; }
cp -r "$SP" "$BUILD/plugins/superpowers"

docker build -t "$ACR.azurecr.io/autodev-runner:1" "$BUILD"
az acr login -n "$ACR"
docker push "$ACR.azurecr.io/autodev-runner:1"
rm -rf "$BUILD"
```

Build locally and push rather than using `az acr build`. `az acr build` uploads the context from the
filesystem `az` itself sees, which breaks when `az` is a Windows binary invoked from WSL — it cannot
pack a WSL-side build context. Building locally works on every platform, so it is the default here.

## 5. Model provider

### Foundry (preferred — no secret at rest)

The container authenticates with its managed identity, so no API key is stored anywhere. Two
verified constraints shape this:

- **westus2 offers zero Anthropic models; eastus2 offers 30.** The region is forced.
- Any pre-existing Foundry resource in another tenant is unusable — managed-identity RBAC does not
  cross tenants.

```bash
az cognitiveservices account create -g "$RG" -n aif-autodev-eus2 \
  -l "$LOC" --kind AIServices --sku S0 --custom-domain aif-autodev-eus2 -o none

# Deploy version 1 ("Hosted on Anthropic"). Version 2 returns 400 for structured outputs,
# server-side tools, and Agent Skills — all of which Claude Code uses.
for m in claude-opus-4-5 claude-sonnet-4-5 claude-haiku-4-5; do
  az cognitiveservices account deployment create -g "$RG" -n aif-autodev-eus2 \
    --deployment-name "$m" --model-name "$m" --model-version 1 --model-format Anthropic \
    --sku-capacity 1 --sku-name GlobalStandard -o none
done

az role assignment create --assignee "$PRINCIPAL" --role "Azure AI User" \
  --scope "$(az cognitiveservices account show -g "$RG" -n aif-autodev-eus2 --query id -o tsv | tr -d '\r')" -o none
```

Foundry performs **no startup model check** — a wrong alias fails at first inference, not at launch.
The run spec pins all three model names explicitly and the entrypoint smoke-tests one cheap call
during BOOTSTRAP so a misconfiguration surfaces in the first minute rather than the fortieth.

### API key (fallback)

Anthropic has **no API to mint keys** — Console only — so per-run keys are not implementable. Use one
key, stored in Key Vault, referenced rather than pasted:

```bash
az keyvault create -g "$RG" -n kv-autodev -l "$LOC" -o none
az keyvault secret set --vault-name kv-autodev -n anthropic-api-key --value "sk-ant-api03-…" -o none
az role assignment create --assignee "$PRINCIPAL" --role "Key Vault Secrets User" \
  --scope "$(az keyvault show -n kv-autodev --query id -o tsv | tr -d '\r')" -o none
```

Do **not** put the key in a plain ACI environment variable — those are readable by anyone with Reader
on the RG. `launch.sh` passes it as a secure variable, which is write-only.

## 6. GitHub token

A fine-grained PAT, resource owner = your account. Per-repo scoping does not scale: GitHub has no API
to mint a PAT and caps accounts at 50, so pointing autodev at a new repo would mean a manual browser
round-trip every time. **All repositories** plus the in-container repo guard is the working trade.

Required permissions:

| Permission | Why |
|---|---|
| `Contents: Read and write` | clone, branch, commit, push |
| `Issues: Read and write` | file the plan, edit the status comment |
| `Pull requests: Read and write` | open the PR |
| `Workflows: Read and write` | let the agent fix its own CI |
| `Actions: Read` | let the agent *see* whether CI passed |
| `Metadata: Read` | mandatory implicit dependency |

Store it where the laptop can read it, e.g. `.claude/settings.local.json` under `env` — verify that
path is gitignored first.

## 7. Verify

```bash
~/.claude/skills/autodev-maxxing/scripts/preflight.sh \
  --repo <owner/name> --rg rg-autodev \
  --image "$ACR.azurecr.io/autodev-runner:1" --uami "$UAMI_ID" --location eastus2
```

Everything must be PASS before the first launch. The self-delete identity check in particular is not
optional — it is the difference between a run that costs cents and one that costs until you notice.

If you set up transcripts (below), add `--transcripts-account "$ST" --transcripts-container
autodev-transcripts` to that command.

## Optional: full transcripts

Every run posts a `## Trace` comment on its issue — a summary of subagents, skills, tool calls,
models and cost per `claude -p` call. The transcripts it is built from are deleted with the container.
To keep them, give runs a private blob container and set `azure.transcripts` in the spec:

```jsonc
"azure": { …, "transcripts": { "account": "<storage account>", "container": "autodev-transcripts" } }
```

The runner then uploads one redacted `transcripts.tar.gz` per run to `<container>/<run_id>/`, just
before it self-deletes. Leave the field out and nothing is uploaded and none of this is needed. A
failed upload is a warning plus a note in the trace, never a failed run.

**Who writes, and why not the UAMI.** `launch.sh` signs a user-delegation SAS **as you** that can
only create and write that one blob, over HTTPS, until the run's wall cap plus 30 minutes, and
passes it to the container as a secure variable. The runner uploads with it. The UAMI gets **no
storage role**: it is shared by every run, so a role on it would let any run (a prompt-injected agent
can use the identity too) read or rewrite every other run's transcripts. A SAS can never do more
than its signer, so it is your account that needs write on the container.

```bash
ST=stautodevtx$RANDOM   # globally unique, 3-24 lowercase letters/digits
az storage account create -n "$ST" -g "$RG" -l "$LOC" --sku Standard_LRS --kind StorageV2 \
  --allow-blob-public-access false --min-tls-version TLS1_2 -o none
# Created through the control plane, so it works before anyone holds a data role.
az storage container-rm create --storage-account "$ST" -g "$RG" -n autodev-transcripts \
  --public-access off -o none

SCOPE="$(az storage account show -n "$ST" -g "$RG" --query id -o tsv | tr -d '\r')/blobServices/default/containers/autodev-transcripts"
# YOU sign each run's upload SAS (write) and read transcripts back (scripts/transcripts.sh), so you
# hold the data role. Owner/Contributor grant no blob access under --auth-mode login. Contributor
# includes the right to get the user delegation key that signs the SAS. The UAMI gets nothing here.
az role assignment create --assignee "$(az ad signed-in-user show --query id -o tsv | tr -d '\r')" \
  --role "Storage Blob Data Contributor" --scope "$SCOPE" -o none

# Transcripts hold every command and file the run read; do not keep them forever.
cat >/tmp/autodev-lifecycle.json <<'JSON'
{ "rules": [ { "enabled": true, "name": "expire-autodev-transcripts", "type": "Lifecycle",
  "definition": {
    "filters": { "blobTypes": ["blockBlob"], "prefixMatch": ["autodev-transcripts/"] },
    "actions": { "baseBlob": { "delete": { "daysAfterModificationGreaterThan": 30 } } } } } ] }
JSON
az storage account management-policy create --account-name "$ST" -g "$RG" \
  --policy @/tmp/autodev-lifecycle.json -o none
```

Role assignments take a few minutes to reach the data plane. Preflight with `--transcripts-account`
/ `--transcripts-container` checks that you hold the role at container scope (inherited assignments
count) and can sign the SAS, and warns if the UAMI still holds a blob role there (an earlier version
of this setup gave it one: remove it). Launch refuses to start a run whose SAS it cannot sign.

Optionally, a container-level time-based retention policy (immutable storage) stops anyone,
including a later run that somehow got the SAS, from rewriting a finished run's blob before it
expires. The SAS already confines a run to its own blob.
After a run, fetch and unpack its transcripts with:

```bash
scripts/transcripts.sh --spec ~/.autodev/runs/<runid>/spec.json    # → <spec dir>/transcripts-<runid>/
```
