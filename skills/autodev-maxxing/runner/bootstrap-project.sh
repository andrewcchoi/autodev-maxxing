#!/usr/bin/env bash
# Detects an arbitrary repo's toolchain, installs it, and records the commands.
#
# This is where "project/tech agnostic" is delivered. The image ships version managers rather than
# pinned runtimes, so the stack is resolved against the repo in front of us, not guessed at build.
#
# The TEST command is the one output that must not be wrong. A wrong-but-plausible test command is
# the worst failure this file can produce: if it exits 0 regardless of the code (an installer, a
# formatter, a missing binary swallowed by ||), every RED step "passes", the TDD oracle is green no
# matter what, and the run produces confident garbage. Hence: candidates are filtered to things that
# actually run tests, confidence is only "high" when two sources agree, and anything less tells
# Claude to establish the command empirically before writing code.

set -uo pipefail
readonly REPO_DIR="${1:?repo dir}" STATE="${2:?state dir}"
cd "$REPO_DIR" || exit 1

INSTALL="" TEST="" LINT="" TYPECHECK="" FROM="" CONF="low"
say() { printf '  %s\n' "$*"; }
add_install() { INSTALL="${INSTALL:+$INSTALL && }$1"; }   # accumulate; a polyglot repo needs both

# A test command must actually run tests. Installers exit 0 unconditionally, which is precisely the
# poison case above.
is_test_cmd() {
  local c="${1,,}"
  [[ "$c" =~ ^(pip|pip3|uv[[:space:]]+pip|npm|yarn|pnpm|apt|apt-get|brew|poetry|bundle|gem|dotnet[[:space:]]+restore|go[[:space:]]+get)[[:space:]]+(install|ci|add|sync|update|restore) ]] && return 1
  [[ "$c" =~ ^(echo|cd|export|set) ]] && return 1
  [[ "$c" =~ (pytest|unittest|tox|nox|go[[:space:]]+test|cargo[[:space:]]+test|jest|vitest|mocha|rspec|minitest|dotnet[[:space:]]+test|gradlew|gradle|mvn|npm[[:space:]]+(run[[:space:]]+)?test|yarn[[:space:]]+test|pnpm[[:space:]]+test|make[[:space:]]+[a-z-]*(test|check)|bundle[[:space:]]+exec) ]]
}
echo "bootstrap: detecting toolchain in $REPO_DIR"

# ── 1. explicit instructions beat every inference ──────────────────────────────────────────────
for doc in CLAUDE.md AGENTS.md CONTRIBUTING.md; do
  [[ -f "$doc" ]] || continue
  while IFS= read -r cmd; do
    # Reject things that merely look like commands: `jest.config.js` matches *jest*, `pytest-asyncio`
    # matches *pytest*. Both would be adopted as the test command and fail with command-not-found.
    [[ "$cmd" =~ \.(js|json|ini|toml|cfg|yaml|yml|lock|md|txt)$ ]] && continue
    [[ "$cmd" != *" "* && "$cmd" =~ ^[A-Za-z0-9_.-]+-[A-Za-z0-9_.-]+$ ]] && continue
    if [[ -z "$TEST" ]] && is_test_cmd "$cmd"; then TEST="$cmd"; FROM="$doc"; CONF="medium"; fi
    case "${cmd,,}" in
      *ruff*check*|*eslint*|*golangci-lint*|*"cargo clippy"*|*rubocop*) [[ -z "$LINT" ]] && LINT="$cmd" ;;
      *mypy*|"tsc "*|*pyright*)                                        [[ -z "$TYPECHECK" ]] && TYPECHECK="$cmd" ;;
    esac
  done < <(grep -ohE '`[^`]{3,80}`' "$doc" 2>/dev/null | tr -d '`' | sed 's/^ *//;s/ *$//')
  [[ -n "$TEST" ]] && { say "test command from $doc"; break; }
done

# ── 2. task runners ────────────────────────────────────────────────────────────────────────────
if [[ -z "$TEST" ]]; then
  if [[ -f Makefile ]] && grep -qE '^test:' Makefile; then
    TEST="make test"; FROM="Makefile"; CONF="high"
    grep -qE '^lint:' Makefile && LINT="make lint"
    t=$(grep -oE '^(install|deps|setup):' Makefile | head -1 | tr -d ':')   # note the colon: without
    [[ -n "$t" ]] && add_install "make $t"                                  # it, a variable named
  elif [[ -f Justfile || -f justfile ]]; then                               # install_deps matched
    command -v just >/dev/null || mise use -g just >/dev/null 2>&1
    if command -v just >/dev/null && just --list 2>/dev/null | awk '{print $1}' | grep -qx test; then
      TEST="just test"; FROM="Justfile"; CONF="high"
    else
      say "Justfile present but 'just' unavailable — not used for detection"
    fi
  fi
fi

# ── 3. ecosystem manifests ─────────────────────────────────────────────────────────────────────
if [[ -f pyproject.toml || -f requirements.txt || -f setup.py ]]; then
  say "python detected"
  if [[ -f uv.lock ]] || grep -qiE '^\[tool\.uv\]|^\[project\]|^\[tool\.poetry\]' pyproject.toml 2>/dev/null; then
    add_install "uv sync"
    uv sync >/dev/null 2>&1 || uv sync --no-dev >/dev/null 2>&1 || say "uv sync failed"
    [[ -z "$TEST" ]] && { TEST="uv run pytest"; FROM="${FROM:-pyproject.toml}"; CONF="medium"; }
    [[ -z "$LINT" ]] && grep -qi ruff pyproject.toml 2>/dev/null && LINT="uv run ruff check ."
    [[ -z "$TYPECHECK" ]] && grep -qi mypy pyproject.toml 2>/dev/null && TYPECHECK="uv run mypy src"
  else
    # uv, not pip: python3-pip is not in the image, so `pip install` would be command-not-found.
    add_install "uv pip install --system -r requirements.txt"
    uv pip install --system -r requirements.txt >/dev/null 2>&1 || say "requirements install failed"
    [[ -z "$TEST" ]] && { TEST="python3 -m pytest"; FROM="${FROM:-requirements.txt}"; CONF="medium"; }
  fi
fi

if [[ -f package.json ]]; then
  say "node detected"
  command -v node >/dev/null || mise use -g node@lts >/dev/null 2>&1
  if   [[ -f pnpm-lock.yaml ]]; then ni="pnpm install --frozen-lockfile"
  elif [[ -f yarn.lock      ]]; then ni="yarn install --frozen-lockfile"
  else                               ni="npm ci"; fi
  # Executed literally, never via the shared INSTALL slot — otherwise a polyglot repo re-runs the
  # python installer here, it succeeds, the `||` fallback never fires, and node_modules is absent.
  eval "$ni" >/dev/null 2>&1 || { say "$ni failed; retrying without lockfile"; npm install >/dev/null 2>&1; }
  add_install "$ni"
  if [[ -z "$TEST" ]] && jq -e '.scripts.test' package.json >/dev/null 2>&1; then
    TEST="npm test"; FROM="${FROM:-package.json}"; CONF="medium"
  fi
  [[ -z "$LINT" ]] && jq -e '.scripts.lint' package.json >/dev/null 2>&1 && LINT="npm run lint"
  [[ -z "$TYPECHECK" ]] && jq -e '.scripts.typecheck // .scripts["type-check"]' package.json >/dev/null 2>&1 \
    && TYPECHECK="npm run typecheck"
fi

if [[ -f go.mod ]]; then
  say "go detected"; command -v go >/dev/null || mise use -g go@latest >/dev/null 2>&1
  go mod download >/dev/null 2>&1 || say "go mod download failed"; add_install "go mod download"
  [[ -z "$TEST" ]] && { TEST="go test ./..."; FROM="${FROM:-go.mod}"; CONF=high; }
  [[ -z "$LINT" ]] && command -v golangci-lint >/dev/null && LINT="golangci-lint run"
fi

if [[ -f Cargo.toml ]]; then
  say "rust detected"; command -v cargo >/dev/null || rustup toolchain install stable >/dev/null 2>&1
  cargo fetch >/dev/null 2>&1 || say "cargo fetch failed"; add_install "cargo fetch"
  [[ -z "$TEST" ]] && { TEST="cargo test"; FROM="${FROM:-Cargo.toml}"; CONF=high; }
  # rustup is installed with --profile minimal, which has no clippy component.
  [[ -z "$LINT" ]] && { rustup component add clippy >/dev/null 2>&1 && LINT="cargo clippy -- -D warnings" \
                        || say "clippy unavailable — no rust lint recorded"; }
fi

if [[ -f pom.xml ]]; then
  say "maven detected"; command -v mvn >/dev/null || mise use -g java@temurin-21 maven@latest >/dev/null 2>&1
  mvn -q -B dependency:go-offline >/dev/null 2>&1 || say "maven offline prep failed"
  add_install "mvn -q -B dependency:go-offline"
  [[ -z "$TEST" ]] && { TEST="mvn -q -B test"; FROM="${FROM:-pom.xml}"; CONF=high; }
elif [[ -f build.gradle || -f build.gradle.kts ]]; then
  say "gradle detected"; command -v java >/dev/null || mise use -g java@temurin-21 >/dev/null 2>&1
  if [[ -x ./gradlew ]]; then
    [[ -z "$TEST" ]] && { TEST="./gradlew test"; FROM="${FROM:-build.gradle}"; CONF=high; }
  else
    command -v gradle >/dev/null || mise use -g gradle@latest >/dev/null 2>&1
    if command -v gradle >/dev/null; then
      [[ -z "$TEST" ]] && { TEST="gradle test"; FROM="${FROM:-build.gradle}"; CONF=medium; }
    else say "gradle project with no wrapper and no gradle binary — Claude must bootstrap it"; fi
  fi
fi

# Ruby and .NET are not in the image and are too heavy to install at run time. Record honestly and
# leave confidence low, so the empirical escape hatch stays armed rather than promising a command
# that will be command-not-found on the first RED step.
if [[ -f Gemfile ]]; then
  if command -v bundle >/dev/null; then
    bundle install >/dev/null 2>&1 || say "bundle install failed"; add_install "bundle install"
    [[ -z "$TEST" ]] && { TEST="bundle exec rspec"; FROM="${FROM:-Gemfile}"; CONF="medium"; }
  else say "Gemfile found but no ruby/bundler in image — Claude must bootstrap it"; fi
fi
if compgen -G "*.sln" >/dev/null 2>&1 || compgen -G "*.csproj" >/dev/null 2>&1 \
   || [[ -n $(find . -maxdepth 3 -name '*.csproj' -not -path './node_modules/*' -print -quit 2>/dev/null) ]]; then
  if command -v dotnet >/dev/null; then
    dotnet restore >/dev/null 2>&1 || say "dotnet restore failed"; add_install "dotnet restore"
    [[ -z "$TEST" ]] && { TEST="dotnet test"; FROM="${FROM:-csproj}"; CONF=high; }
  else say ".NET project found but no SDK in image — Claude must bootstrap it"; fi
fi

# ── 4. CI corroborates; it does not launder ────────────────────────────────────────────────────
if [[ -d .github/workflows ]]; then
  ci_test=$(grep -rhoE '^[[:space:]]+run:[[:space:]]+.*' .github/workflows 2>/dev/null \
            | sed 's/^[[:space:]]*run:[[:space:]]*//' | while IFS= read -r l; do
                is_test_cmd "$l" && { printf '%s\n' "$l"; break; }; done)
  if [[ -n "$ci_test" ]]; then
    say "CI runs: $ci_test"
    if [[ -z "$TEST" ]]; then
      TEST="$ci_test"; FROM="CI workflow"; CONF=high
    elif [[ "$ci_test" == *"$TEST"* || "$TEST" == *"$ci_test"* ]]; then
      FROM="${FROM:+$FROM + }CI workflow"; CONF=high        # two sources agree → trustworthy
    else
      FROM="${FROM:+$FROM + }CI workflow(differs: $ci_test)"  # disagreement is NOT confirmation
    fi
  fi
fi

[[ -z "$TEST" ]] && CONF="low"

jq -n --arg i "$INSTALL" --arg t "$TEST" --arg l "$LINT" --arg y "$TYPECHECK" \
      --arg f "${FROM:-none}" --arg c "$CONF" \
  '{install:$i,test:$t,lint:$l,typecheck:$y,detected_from:$f,confidence:$c}' >"$STATE/commands.json"

echo "bootstrap: test='${TEST:-UNKNOWN}' confidence=$CONF from=${FROM:-none}"
if [[ "$CONF" != "high" ]]; then
  echo "bootstrap: NOTE — test command is not corroborated. Claude must verify it empirically"
  echo "bootstrap:        (run it, confirm it actually executes tests) before writing any code."
fi
exit 0
