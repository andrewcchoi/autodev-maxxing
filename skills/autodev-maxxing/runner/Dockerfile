# autodev-maxxing runner image (D2: slim base + runtime bootstrap)
#
# Deliberately NOT devcontainers/universal:2-linux. Measured via `docker manifest inspect`:
#   universal:2-linux  3,837,216,301 B compressed
#   base:ubuntu          336,828,347 B compressed   (11.4x smaller)
# and universal ships no Rust at all (`grep -ic rust` = 0 across its image definition), so it fails
# the project-agnostic requirement it appears to satisfy. The ACR is Basic SKU with ~4.41 GB of
# included storage remaining, which universal would nearly consume on its own.
#
# The trade is that toolchains install at run time and can fail on a bad network. That is accepted:
# bootstrap-project.sh reports what it could not install rather than proceeding on a broken env, and
# Claude is in the loop precisely to handle the cases detection cannot.

FROM mcr.microsoft.com/devcontainers/base:ubuntu

ARG CLAUDE_CODE_VERSION=latest
ENV DEBIAN_FRONTEND=noninteractive \
    CLAUDE_CONFIG_DIR=/home/autodev/.claude \
    DISABLE_AUTOUPDATER=1 \
    CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 \
    PATH=/home/autodev/.local/bin:/usr/local/bin:$PATH

# ── system deps ────────────────────────────────────────────────────────────────────────────────
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl git jq gnupg unzip build-essential pkg-config \
      python3 python3-venv libssl-dev \
 && rm -rf /var/lib/apt/lists/*

# ── gh CLI ─────────────────────────────────────────────────────────────────────────────────────
RUN curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
      -o /usr/share/keyrings/githubcli.gpg \
 && echo "deb [signed-by=/usr/share/keyrings/githubcli.gpg] https://cli.github.com/packages stable main" \
      > /etc/apt/sources.list.d/github-cli.list \
 && apt-get update && apt-get install -y --no-install-recommends gh \
 && rm -rf /var/lib/apt/lists/*

# ── azure CLI (needed for self-delete via managed identity) ─────────────────────────────────────
RUN curl -sL https://aka.ms/InstallAzureCLIDeb | bash && rm -rf /var/lib/apt/lists/*

# ── non-root user ──────────────────────────────────────────────────────────────────────────────
# --dangerously-skip-permissions is rejected when Claude Code runs as root, so this is required,
# not hygiene.
RUN useradd -m -s /bin/bash -u 1001 autodev \
 && mkdir -p /home/autodev/{state,work,.claude} /opt/autodev/plugins \
 && chown -R autodev:autodev /home/autodev /opt/autodev

# ── node + claude code ─────────────────────────────────────────────────────────────────────────
RUN curl -fsSL https://deb.nodesource.com/setup_22.x | bash - \
 && apt-get install -y --no-install-recommends nodejs && rm -rf /var/lib/apt/lists/* \
 && npm install -g "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" \
 && npm cache clean --force

USER autodev
WORKDIR /home/autodev

# ── version managers (the "agnostic" half of the strategy) ─────────────────────────────────────
RUN curl -fsSL https://astral.sh/uv/install.sh | sh \
 && curl -fsSL https://mise.run | sh \
 && curl -fsSL https://sh.rustup.rs | sh -s -- -y --profile minimal --no-modify-path
ENV PATH=/home/autodev/.local/bin:/home/autodev/.cargo/bin:/home/autodev/.local/share/mise/shims:$PATH

# ── required plugin ────────────────────────────────────────────────────────────────────────────
# superpowers is baked in rather than marketplace-installed at run time: a network fetch during
# container start is exactly the unattended failure mode this design exists to remove. ~1.3 MB — a
# rounding error against the base image.
#
#   brainstorming                  PLAN pass 1 — settles the approach
#   writing-plans                  PLAN pass 2 — decomposes it into bite-sized test-first tasks
#   test-driven-development        the EXECUTE loop
#   systematic-debugging           self-recovery when nobody can help
#   verification-before-completion so "done" means verified rather than asserted
#
# It is the runner's ONLY plugin dependency, and deliberately so: it is on a public marketplace
# (obra/superpowers-marketplace), so anyone can build this image. A planner that lives only on one
# laptop makes the whole skill unshippable.
#
# Every skill the runner names by name is asserted here, not just the plugin manifest — a superpowers
# release that renames or drops one must fail the build rather than a 3am run.
# Both directories are copied wholesale: the BUILD CONTEXT decides which planners and plugins this
# image carries. The shareable build drops in superpowers + planners/superpowers.*; a private build
# adds its own planner file and the plugin that planner needs. Same Dockerfile, same entrypoint, two
# images — so the risky machinery (self-delete, force-land, repo guard) is never forked to vary the
# planner.
COPY --chown=autodev:autodev plugins/  /opt/autodev/plugins/
COPY --chown=autodev:autodev planners/ /opt/autodev/planners/

# The image advertises which planners it carries so preflight can catch a spec/image mismatch on the
# laptop, for free, instead of 30 seconds into a billed container. A LABEL cannot read the build
# context, so the list arrives as a build arg — and assert (3) below fails the build if it disagrees
# with the files actually copied in. A label that could drift from reality would be worse than none,
# because preflight would report PASS on an image that cannot run the spec.
ARG AUTODEV_PLANNERS=superpowers
LABEL autodev.planners="${AUTODEV_PLANNERS}"

# Three build-time asserts, all preserving the same rule: a misconfigured image must fail the BUILD,
# never the 3am run.
#   1. every superpowers skill the runner names by name exists
#   2. every planner in the image has a .plugins manifest, and every plugin it lists is present
#   3. the advertised planner list matches the planners actually present
# (2) is what stops a private build that forgot to copy its planner's plugin from shipping an image
# that dies at PLAN, an hour in, with the container already billing.
RUN set -e; \
    test -f /opt/autodev/plugins/superpowers/.claude-plugin/plugin.json \
      || { echo "FATAL: superpowers plugin.json missing from build context"; exit 1; }; \
    for s in brainstorming writing-plans test-driven-development systematic-debugging \
             verification-before-completion; do \
      test -f "/opt/autodev/plugins/superpowers/skills/$s/SKILL.md" \
        || { echo "FATAL: superpowers skill '$s' missing — the runner names it explicitly"; exit 1; }; \
    done; \
    ls /opt/autodev/planners/*.txt >/dev/null 2>&1 \
      || { echo "FATAL: no planner in build context — planners/<name>.txt is required"; exit 1; }; \
    for f in /opt/autodev/planners/*.txt; do \
      n=$(basename "$f" .txt); \
      test -f "/opt/autodev/planners/$n.plugins" \
        || { echo "FATAL: planner '$n' has no planners/$n.plugins manifest"; exit 1; }; \
      while read -r p || [ -n "$p" ]; do \
        case "$p" in ''|\#*) continue ;; esac; \
        test -f "/opt/autodev/plugins/$p/.claude-plugin/plugin.json" \
          || { echo "FATAL: planner '$n' needs plugin '$p', absent from build context"; exit 1; }; \
      done <"/opt/autodev/planners/$n.plugins"; \
      echo "planner ok: $n"; \
    done; \
    actual=$(cd /opt/autodev/planners && ls *.txt | sed 's/\.txt$//' | sort | tr '\n' ' '); \
    declared=$(printf '%s\n' $AUTODEV_PLANNERS | sort | tr '\n' ' '); \
    [ "$actual" = "$declared" ] || { \
      echo "FATAL: --build-arg AUTODEV_PLANNERS='$AUTODEV_PLANNERS' disagrees with planners/ ($actual)"; \
      echo "       the autodev.planners label would lie and preflight would clear a broken launch"; \
      exit 1; }; \
    echo "advertising planners: $actual"

# ── runner ─────────────────────────────────────────────────────────────────────────────────────
COPY --chown=autodev:autodev entrypoint.sh bootstrap-project.sh heartbeat.sh repo-guard.sh trace.sh \
     claude-settings.json /opt/autodev/
COPY --chown=autodev:autodev hooks/ /opt/autodev/hooks/
# trace.sh is asserted because self_delete only logs a warning when it is missing: a build that
# dropped it would ship runs that silently leave no trace.
RUN chmod 0755 /opt/autodev/*.sh /opt/autodev/hooks/*.sh \
 && test -x /opt/autodev/trace.sh

HEALTHCHECK --interval=60s --timeout=10s --start-period=120s \
  CMD test -f /home/autodev/state/status.json || exit 1

ENTRYPOINT ["/opt/autodev/entrypoint.sh"]
