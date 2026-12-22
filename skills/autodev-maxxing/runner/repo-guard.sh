#!/usr/bin/env bash
# Confines the run to exactly one repository.
#
# The fine-grained PAT is scoped to "All repositories" — GitHub has no API to mint a PAT and caps
# accounts at 50, so per-repo tokens cannot scale to arbitrary targets. This closes the gap in the
# container instead, via three chokepoints:
#
#   1. a git credential helper that hands the token to exactly one repo path
#   2. a `gh` wrapper that rejects API calls naming any other repo
#   3. a pre-commit hook enforcing the run spec's deny globs
#
# HONEST LIMITATION: Claude runs as the same uid that owns these files, and can read the token file
# ($STATE/gh_token) that the helper and the shim use. A deliberate agent can therefore defeat all three. What this genuinely stops is the
# realistic threat — an agent that follows a cross-repo link, a prompt-injected instruction in repo
# content, or a plain mistake. Real containment would need egress filtering, which ACI cannot do
# (--add-capabilities is silently ignored outside --sku Confidential), or a repo-scoped token, which
# GitHub's 50-PAT cap makes unworkable. Do not oversell this to the user as a sandbox.
#
# FAILS CLOSED. If any chokepoint cannot be installed this exits nonzero and the entrypoint aborts
# the run — previously it printed "confined" and proceeded completely unguarded.

set -uo pipefail
readonly STATE=/home/autodev/state
readonly SPEC="$STATE/spec.json"

# /usr/local/bin is root-owned 0755 in the base image and we run as uid 1001, so writing there fails
# silently. ~/.local/bin is autodev-owned and already ahead of /usr/bin on PATH, so the shim still
# shadows the real gh.
readonly BIN=/home/autodev/.local/bin
mkdir -p "$BIN" || { echo "repo-guard: cannot create $BIN" >&2; exit 1; }

ALLOWED_REPO=$(jq -r '.repo.full_name' "$SPEC" 2>/dev/null)
[[ -n "$ALLOWED_REPO" && "$ALLOWED_REPO" != null ]] || { echo "repo-guard: no repo in spec" >&2; exit 1; }
echo "$ALLOWED_REPO" >"$STATE/allowed_repo"

# ── 1. credential helper ───────────────────────────────────────────────────────────────────────
cat >"$BIN/autodev-cred" <<'HELPER'
#!/usr/bin/env bash
# Emits the PAT only for the one allowed repository. Anything else gets silence, which git treats as
# "no credential" — the push fails rather than succeeding against the wrong repo.
set -uo pipefail
[[ "${1:-}" == "get" ]] || exit 0
allowed=$(cat /home/autodev/state/allowed_repo 2>/dev/null) || exit 0
declare -A q
while IFS='=' read -r k v; do [[ -n "$k" ]] && q[$k]="$v"; done
[[ "${q[host]:-}" == "github.com" ]] || exit 0
p="${q[path]:-}"; p="${p%.git}"
[[ "${p,,}" == "${allowed,,}" ]] || {
  echo "autodev repo-guard: refusing credentials for '${q[path]:-?}' (allowed: $allowed)" >&2; exit 0; }
# The agent's environment has no GH_TOKEN (entrypoint run_claude), so read the run's token file.
printf 'username=x-access-token\npassword=%s\n' "${GH_TOKEN:-$(cat /home/autodev/state/gh_token 2>/dev/null)}"
HELPER
chmod 0755 "$BIN/autodev-cred"
[[ -x "$BIN/autodev-cred" ]] || { echo "repo-guard: cred helper not installed" >&2; exit 1; }

git config --global credential.helper "$BIN/autodev-cred"
git config --global credential.useHttpPath true   # without this git never sends path= to the helper

# ── 2. gh wrapper ──────────────────────────────────────────────────────────────────────────────
REAL_GH=$(command -v gh || true)
[[ -x "$REAL_GH" && "$REAL_GH" != "$BIN/gh" ]] \
  || { echo "repo-guard: no real gh on PATH (found: '${REAL_GH:-none}')" >&2; exit 1; }

# Only arguments that genuinely denote a repo are checked. An earlier version also matched any bare
# slash-containing argument, which blocked the run's OWN branch — branches here are named
# autodev/<slug>-<runid> — so `gh pr create --head autodev/foo-123` was rejected as a foreign repo.
cat >"$BIN/gh" <<HELPER
#!/usr/bin/env bash
set -uo pipefail
allowed="\$(cat /home/autodev/state/allowed_repo 2>/dev/null)"
deny() { echo "autodev repo-guard: blocked gh call referencing '\$1' (allowed: \$allowed)" >&2; exit 78; }

# gh reads GH_REPO from the environment, which never appears in argv.
[[ -n "\${GH_REPO:-}" && "\${GH_REPO,,}" != "\${allowed,,}" ]] && deny "\$GH_REPO"

norm() {
  local n="\$1"
  n="\${n#https://api.github.com}"; n="\${n#https://github.com}"
  n="\${n#--repo=}"; n="\${n#-R=}"; n="\${n#/}"; n="\${n%.git}"
  printf '%s' "\${n,,}"
}
check() { [[ "\$(norm "\$1")" == "\${allowed,,}" ]] || deny "\$1"; }

expect_repo=0; prev=""
for a in "\$@"; do
  # graphql can name any repo inside the query body; argv inspection cannot see it.
  [[ "\$a" == "graphql" && "\$prev" == "api" ]] && deny "graphql (unauditable)"
  if (( expect_repo )); then check "\$a"; expect_repo=0; prev="\$a"; continue; fi
  case "\$a" in
    --repo|-R)      expect_repo=1 ;;
    --repo=*|-R=*)  check "\$a" ;;
    *)
      n="\$(norm "\$a")"
      # api paths: repos/owner/name/...
      [[ "\$n" =~ ^repos/([^/]+/[^/]+) ]] && { [[ "\${BASH_REMATCH[1]}" == "\${allowed,,}" ]] || deny "\${BASH_REMATCH[1]}"; }
      # 'gh repo clone|view|fork owner/name'
      [[ "\$prev" =~ ^(clone|view|fork|sync)\$ && "\$n" =~ ^[a-z0-9_.-]+/[a-z0-9_.-]+\$ ]] && check "\$a"
      ;;
  esac
  prev="\$a"
done
# The agent's environment has no GH_TOKEN (entrypoint run_claude), so gh gets the run's token here.
[[ -n "\${GH_TOKEN:-}" ]] || { GH_TOKEN="\$(cat /home/autodev/state/gh_token 2>/dev/null)"; export GH_TOKEN; }
exec "$REAL_GH" "\$@"
HELPER
chmod 0755 "$BIN/gh"
[[ -x "$BIN/gh" && "$(command -v gh)" == "$BIN/gh" ]] \
  || { echo "repo-guard: gh shim not on PATH ahead of the real gh" >&2; exit 1; }

# Positive self-test: prove the shim actually blocks, rather than trusting that it was written.
if "$BIN/gh" issue list --repo zzz-not-allowed/nope >/dev/null 2>&1; then
  echo "repo-guard: SELF-TEST FAILED — shim allowed a foreign repo" >&2; exit 1
fi

# ── 3. deny-glob pre-commit hook ───────────────────────────────────────────────────────────────
mkdir -p /home/autodev/.git-template/hooks
DENY=$(jq -r '.scope.deny // [] | join(" ")' "$SPEC" 2>/dev/null)
cat >/home/autodev/.git-template/hooks/pre-commit <<HOOK
#!/usr/bin/env bash
# Rejects staged paths the run spec declared off-limits.
set -uo pipefail
set -f   # critical: without noglob, deny=($DENY) pathname-expands at hook time and the patterns
         # silently become the very files they were meant to protect, matching nothing.
deny=($DENY)
[[ \${#deny[@]} -eq 0 ]] && exit 0
staged=\$(git diff --cached --name-only)
for pat in "\${deny[@]}"; do
  while IFS= read -r f; do
    [[ -z "\$f" ]] && continue
    case "\$f" in
      \$pat) echo "autodev repo-guard: '\$f' matches deny pattern '\$pat' — refusing commit" >&2; exit 1 ;;
    esac
  done <<<"\$staged"
done
exit 0
HOOK
chmod 0755 /home/autodev/.git-template/hooks/pre-commit
[[ -x /home/autodev/.git-template/hooks/pre-commit ]] || { echo "repo-guard: hook not installed" >&2; exit 1; }
git config --global init.templateDir /home/autodev/.git-template

echo "repo-guard: confined to $ALLOWED_REPO (cred helper + gh shim self-tested + deny hook)"
