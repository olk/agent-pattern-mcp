# INSTALL — deployment runbook for AI agents

Step-by-step instructions for an AI agent (Claude Code, Codex, OpenCode, …)
to install **agent-pattern-mcp** on the Linux host the agent runs on.
All steps are non-interactive: files are written with heredocs or guarded
appends, every step has a verification command with its expected output.
On a fresh host start at §-1; otherwise run commands from the repo root.
Within each fenced block, run all lines in a SINGLE shell in order (later
lines use variables set above).

Human-oriented background: [README.md](README.md) (configuration reference,
MCP client setup) and [systemd/README.md](systemd/README.md) (systemd
deep-dive, troubleshooting).

Name spellings (both correct, do not "fix" either): the GitHub org is `olk`
(`github.com/olk/...`), the Docker Hub org is `olkowa` (`olkowa/...`,
lowercase — the form used in every pull/tag/env line below).

## -1. Fresh-host checkout (skip if this file already exists)

On a server with no prior state, clone first (pinned tag), then work from the
checkout. `v1.2.0` matches `pyproject.toml`; for the newest release run
`git ls-remote --tags https://github.com/olk/agent-pattern-mcp` and substitute
the highest `vX.Y.Z`.

```bash
git clone --branch v1.2.0 https://github.com/olk/agent-pattern-mcp
cd agent-pattern-mcp
git rev-parse HEAD                          # prints the pinned commit SHA
test -f INSTALL.md && test -f docker/docker-compose.yml && echo "repo checkout: OK"
```

## What gets installed

| Component | Image (Docker Hub — public registry) | Role |
|---|---|---|
| MCP server | `olkowa/agent-pattern-mcp` | Tool server, streamable-http on container port 8050 |
| TEI embedder | `olkowa/pattern-tei-embed-gpu` | Qwen3-Embedding-0.6B sidecar; required for retrieval (CUDA, sm_61 minimum) |
| TEI reranker | `olkowa/pattern-tei-rerank-gpu` | Reranker sidecar (`gte-reranker-modernbert-base`); required for retrieval (CUDA, sm_61 minimum) |

Tags: `latest` plus a pinned release tag per image — the same version tag for
all three (`make docker-publish-all` pushes the `-gpu` TEI pair with the MCP
version). Only `-gpu` is published; the `-cpu` pair is a local build (`make
docker-build-tei-cpu`). `-gpu` needs an NVIDIA GPU with sm_61 minimum (sm_60
and below unsupported; sm_61 is the only hardware tested). GHCR mirrors of
these images are not anonymously pullable — use Docker Hub. Images are
**linux/amd64 only**; on arm64 hosts build locally instead: `make docker-build-all`
(builds 5 local images: server + GPU pair + CPU pair, ~30 GB disk).

Pick exactly ONE path:

| | Path A — Compose stack | Path B — systemd stack |
|---|---|---|
| Use when | evaluating / developing; no sudo available | persistent host service, starts at boot |
| Needs root | no (Docker group membership only) | yes (`sudo`, passwordless — checked in §0) |
| Host port | 8821 | 8811 |
| TEI sidecars | own copies inside the compose project | shared `pattern-tei-infra` stack |
| Survives reboot | no (manual `up -d`) | yes (systemd unit) |

Both paths can run concurrently (distinct container names and ports). TEI
sidecars publish no host ports (reached via container DNS only).

## 0. Preconditions (both paths)

```bash
# Tools — fail fast on the first missing one.
for t in docker git curl make python3 ss; do
  command -v "$t" >/dev/null || { echo "missing required tool: $t"; exit 1; }
done
echo "tools: OK"

# Compose plugin ≥ v2.20.
COMPOSE_V=$(docker compose version --short)
printf '%s\n%s\n' "2.20" "$COMPOSE_V" | sort -V | head -1 | grep -qx "2.20" \
  || { echo "need compose ≥ v2.20 (have $COMPOSE_V)"; exit 1; }
echo "compose version: OK ($COMPOSE_V)"

# Docker group. A re-login (or newgrp) is required after any usermod — no
# command here can grant membership mid-session; abort and fix it first.
id -nG | tr ' ' '\n' | grep -qx docker && echo "docker group: OK"

# GPU lane (default `-gpu` TEI pair, CDI reservation, sm_61 minimum; sm_60 and
# below unsupported) vs CPU lane (local-build `-cpu` pair). Exactly one holds:
# - nvidia-smi succeeds → GPU lane (A1/A2/B0/B1 as written).
# - nvidia-smi missing/fails → CPU lane (Path A CPU note after A6, Path B CPU
#   notes after B0 and B2); no NVIDIA driver / container-toolkit needed.
if nvidia-smi -L; then echo "lane: GPU"; else echo "lane: CPU (use the CPU-lane notes)"; fi

# Disk: ≥ 18 GB free on the Docker data-root filesystem
# (MCP ≈ 0.3 GB, TEI GPU pair ≈ 14 GB; `make docker-build-all` needs ~30 GB).
DOCKER_ROOT=/var/lib/docker; [ -d "$DOCKER_ROOT" ] || DOCKER_ROOT=/
FREE_GB=$(df --output=avail -BG "$DOCKER_ROOT" | tail -1 | tr -dc '0-9')
[ "$FREE_GB" -ge 18 ] && echo "disk: ${FREE_GB}G free on $DOCKER_ROOT: OK"

# Ports must be free (check the one your path uses).
! ss -ltn | grep -q ':8821' && echo "port 8821 free: OK"
! ss -ltn | grep -q ':8811' && echo "port 8811 free: OK"

# Generator key: export the REAL key before installing. A2/B2 refuse
# placeholders and fail at write time, not at the first tool call.
test -n "${MINIMAXAI_API_KEY:-}" || { echo "ERROR: export MINIMAXAI_API_KEY=sk-... first"; exit 1; }
case "$MINIMAXAI_API_KEY" in sk-REPLACE-ME|sk-...|"") echo "ERROR: placeholder API key"; exit 1;; esac
echo "generator key present: OK"
```

For Path B additionally:

```bash
systemctl is-system-running                 # expect "running" or "degraded"
sudo -n true                                # passwordless sudo: must exit 0 with no prompt
echo "sudo non-interactive: OK"
```

The deployed stack defaults to **MiniMax** as generator LLM. To use another
provider (OpenAI, DeepSeek, Ollama, …) see
[Switching the generator LLM](#switching-the-generator-llm) — the install
steps below stay the same, and the key check above applies to that provider's
key variable instead.

## Path A — Compose stack (repo clone, no build, no root)

`docker/docker-compose.yml` has no `build:` sections; images are parameterized
(`${MCP_IMAGE}`, `${TEI_IMAGE}`, `${TEI_RERANK_IMAGE}`, `${MINIMAXAI_API_KEY}`)
and resolved from an env file. Run A1–A6 in one shell (tags carry over).

```bash
# A1. Resolve the MCP release version and pull the images. The TEI images
#     carry the same version tag as the MCP server; each pull falls back to
#     :latest when the version tag was never published.
VERSION=$(grep -m 1 '^version' pyproject.toml | sed -E 's/.*"([^"]+)".*/\1/')
test -n "$VERSION" || { echo "ERROR: could not parse version from pyproject.toml"; exit 1; }
echo "VERSION=$VERSION"
resolve_tag() { # $1 = Hub repo → prints the tag that pulled
  if docker pull "$1:${VERSION}" >/dev/null; then echo "$VERSION";
  else echo "tag ${VERSION} missing for $1 — using latest" >&2
    docker pull "$1:latest" >/dev/null; echo "latest"; fi
}
MCP_TAG=$(resolve_tag olkowa/agent-pattern-mcp)
TEI_TAG=$(resolve_tag olkowa/pattern-tei-embed-gpu)
RERANK_TAG=$(resolve_tag olkowa/pattern-tei-rerank-gpu)
echo "tags: MCP=$MCP_TAG TEI=$TEI_TAG RERANK=$RERANK_TAG"
docker image inspect "olkowa/agent-pattern-mcp:${MCP_TAG}" >/dev/null || { echo "ERROR: MCP pull failed"; exit 1; }
docker image inspect "olkowa/pattern-tei-embed-gpu:${TEI_TAG}" >/dev/null || { echo "ERROR: TEI embed pull failed"; exit 1; }
docker image inspect "olkowa/pattern-tei-rerank-gpu:${RERANK_TAG}" >/dev/null || { echo "ERROR: TEI rerank pull failed"; exit 1; }
echo "images: OK"
# No published release at all (even :latest 404s — confirm at
# https://hub.docker.com/r/olkowa/agent-pattern-mcp/tags)? Build locally
# instead (~30 GB disk, ~15 GB first download, tens of minutes):
#   make docker-build-all   # server + GPU pair + CPU pair, all :latest
# then set MCP_TAG=TEI_TAG=RERANK_TAG=latest and use the local build names
# in A2: MCP_IMAGE=agent-pattern-mcp:latest,
# TEI_IMAGE=agent-pattern-tei-embed-gpu:latest,
# TEI_RERANK_IMAGE=agent-pattern-tei-rerank-gpu:latest.

# A2. Write the env file next to the compose file (compose interpolation
#     source; docker/.env is gitignored). Refuses placeholder keys; backs up
#     any existing file under /tmp (outside the repo, mode 600) so re-runs
#     never silently destroy a real key or leak it into a commit.
case "${MINIMAXAI_API_KEY:-}" in ""|sk-REPLACE-ME|sk-...) echo "ERROR: export a real MINIMAXAI_API_KEY first"; exit 1;; esac
[ -f docker/.env ] && BAK="/tmp/agent-pattern-mcp-docker.env.bak-$(date +%Y%m%d-%H%M%S)" && cp -a docker/.env "$BAK" && chmod 600 "$BAK" && echo "backed up existing docker/.env to $BAK (outside the repo)"
cat > docker/.env <<EOF
MCP_IMAGE=olkowa/agent-pattern-mcp:${MCP_TAG}
TEI_IMAGE=olkowa/pattern-tei-embed-gpu:${TEI_TAG}
TEI_RERANK_IMAGE=olkowa/pattern-tei-rerank-gpu:${RERANK_TAG}
MINIMAXAI_API_KEY=${MINIMAXAI_API_KEY}
EOF
chmod 600 docker/.env
grep -E '^(MCP|TEI|TEI_RERANK)_IMAGE=' docker/.env
! grep -q 'sk-REPLACE-ME' docker/.env && echo "env file: OK (600, real key)"

# A3. Sanity check: interpolation resolved all three images (no empty refs).
IMAGES=$(docker compose --env-file docker/.env -f docker/docker-compose.yml config | grep 'image:')
echo "$IMAGES"
[ "$(printf '%s\n' "$IMAGES" | grep -c 'image:')" -eq 3 ] || { echo "ERROR: expected 3 image lines"; exit 1; }
printf '%s\n' "$IMAGES" | grep -q 'image: *$' && { echo "ERROR: unresolved image interpolation"; exit 1; }
echo "interpolation: OK (3 images resolved)"

# A4. Start. TEI sidecars cold-start model weights; first start takes ~2 min.
docker compose --env-file docker/.env -f docker/docker-compose.yml up -d
docker ps --format '{{.Names}} {{.Status}}' | grep -E 'agent-pattern-(mcp|tei)-dev' || { echo "ERROR: stack containers missing"; exit 1; }

# A5. Wait until all three report "healthy" (TEI cold start up to ~2 min;
#     start_period 120 s embed / 60 s rerank / 40 s MCP). Aborts after 4 min.
timeout 240 bash -c 'until [ "$(docker inspect -f "{{.State.Health.Status}}" agent-pattern-tei-embed-dev 2>/dev/null)" = healthy ] && [ "$(docker inspect -f "{{.State.Health.Status}}" agent-pattern-tei-rerank-dev 2>/dev/null)" = healthy ] && [ "$(docker inspect -f "{{.State.Health.Status}}" agent-pattern-mcp-dev 2>/dev/null)" = healthy ]; do sleep 5; done' \
  && echo "health: OK (3/3 healthy)" \
  || { echo "health TIMEOUT — diagnosing:"; docker inspect -f '{{.Name}} {{.State.Health.Status}}' agent-pattern-tei-embed-dev agent-pattern-tei-rerank-dev agent-pattern-mcp-dev; docker logs --tail=30 agent-pattern-mcp-dev; exit 1; }

# A6. Probe the MCP endpoint — must print 200 within 2 min.
#     (GET /health is 404 by design; the JSON-RPC initialize POST is the probe.)
timeout 120 bash -c 'until [ "$(curl -s -o /dev/null -w "%{http_code}" -X POST "http://localhost:8821/mcp" -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream" -d "{\"jsonrpc\":\"2.0\",\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{},\"clientInfo\":{\"name\":\"probe\",\"version\":\"0.0.0\"}},\"id\":1}")" = 200 ]; do sleep 5; done' \
  && echo "probe: 200 OK" \
  || { echo "probe TIMEOUT"; docker logs --tail=30 agent-pattern-mcp-dev; exit 1; }
```

CPU-only hosts (lane selected in §0): build the `-cpu` pair once, then run
A3/A4/`down` with the CPU overlay as the SECOND `-f` flag (order matters —
the overlay's `deploy: !reset {}` drops the GPU reservation). The overlay
reads `TEI_IMAGE_CPU`/`TEI_RERANK_IMAGE_CPU` (defaults: local `-cpu:latest`)
and ignores the `-gpu` `TEI_IMAGE`/`TEI_RERANK_IMAGE` values from A2.

```bash
make docker-build-tei-cpu
docker image inspect agent-pattern-tei-embed-cpu:latest >/dev/null || { echo "ERROR: cpu embed build missing"; exit 1; }
docker image inspect agent-pattern-tei-rerank-cpu:latest >/dev/null || { echo "ERROR: cpu rerank build missing"; exit 1; }
echo "cpu images: OK"
# Then use this -f pair for A3, A4, and down:
#   docker compose --env-file docker/.env -f docker/docker-compose.yml -f docker/docker-compose.cpu.yml <config|up -d|down>
# `make docker-up-cpu` from the repo root is equivalent to the `up -d` form
# (same -f pair plus a no-op --build; docker/.env auto-loads).
```

Same models, shared embedding-index snapshot: switching lanes never forces a
re-embed. A5/A6 are unchanged (same container names and port).

Installed endpoint: `http://localhost:8821/mcp` (streamable-http).

Stop / remove the stack:

```bash
# GPU lane:
docker compose --env-file docker/.env -f docker/docker-compose.yml down
# CPU lane: add the overlay as second -f before `down`:
# docker compose --env-file docker/.env -f docker/docker-compose.yml -f docker/docker-compose.cpu.yml down
# KEEP docker/.env (gitignored, mode 600) for the next `up -d`; delete it only on uninstall.
```

Config in Path A is the repo file `config/config.json` (mounted at
`/app/config`). Validate and restart to apply:

```bash
python3 -m json.tool config/config.json >/dev/null && echo "config JSON: OK"
docker compose --env-file docker/.env -f docker/docker-compose.yml restart agent-pattern-mcp
# (CPU lane: add `-f docker/docker-compose.cpu.yml` before `restart`.)
```

## Path B — systemd stack (persistent, sudo required)

Layout on the host:

| Path | Content |
|---|---|
| `/etc/pattern-tei-infra/` | TEI compose (from the `pattern-tei-infra` repo) |
| `/etc/systemd/system/pattern-tei-infra.service` | TEI stack unit |
| `/etc/agent-pattern-mcp/` | MCP compose + `.env` |
| `/etc/agent-pattern-mcp/config/config.json` | MCP configuration |
| `/etc/agent-pattern-mcp/docker-compose.cpu.yml` | CPU-lane overlay (CPU-only infra host only, §B2-CPU) |
| `/etc/systemd/system/agent-pattern-mcp.service` | MCP stack unit |

Run all steps as the user that will own the services (must be in the `docker`
group). Both unit templates hardcode `User=graemer` (the author's username) —
derive the real service user with the snippet below and verify each
substitution. Every fence that needs it re-derives `SERVICE_USER`, so fences
stay self-contained for block-by-block executors:

```bash
SERVICE_USER="${SUDO_USER:-$USER}"
test -n "$SERVICE_USER" || { echo "ERROR: cannot determine service user"; exit 1; }
id -nG "$SERVICE_USER" | tr ' ' '\n' | grep -qx docker || { echo "ERROR: $SERVICE_USER not in docker group"; exit 1; }
echo "SERVICE_USER=$SERVICE_USER"
```

### B0 — shared TEI infra (prerequisite, once)

```bash
# B0.0 — skip detection (mechanical): if the shared infra is already active
# AND its network exists, skip the rest of B0 entirely and jump to B1.
if systemctl is-active -q pattern-tei-infra.service && docker network inspect pattern-tei-shared >/dev/null 2>&1; then
  echo "pattern-tei-infra already active — skipping rest of B0"
else
  echo "pattern-tei-infra not active — running B0.1–B0.5 below"
fi
```

If it printed "skipping rest of B0", jump to B1. Otherwise run:

```bash
# B0.1 — version + Hub pulls with :latest fallback (TEI images carry the MCP
# release tag; GitHub org `olk` vs Hub org `olkowa` are distinct and correct).
VERSION=$(grep -m 1 '^version' pyproject.toml | sed -E 's/.*"([^"]+)".*/\1/')
test -n "$VERSION" || { echo "ERROR: could not parse version from pyproject.toml"; exit 1; }
echo "VERSION=$VERSION"
resolve_tag() { # $1 = Hub repo → prints the tag that pulled
  if docker pull "$1:${VERSION}" >/dev/null; then echo "$VERSION";
  else echo "tag ${VERSION} missing for $1 — using latest" >&2
    docker pull "$1:latest" >/dev/null; echo "latest"; fi
}
TEI_TAG=$(resolve_tag olkowa/pattern-tei-embed-gpu)
RERANK_TAG=$(resolve_tag olkowa/pattern-tei-rerank-gpu)
echo "tags: TEI=$TEI_TAG RERANK=$RERANK_TAG"

# B0.2 — retag onto the local names the infra compose expects, then verify.
docker tag "olkowa/pattern-tei-embed-gpu:${TEI_TAG}" pattern-tei-embed:latest
docker tag "olkowa/pattern-tei-rerank-gpu:${RERANK_TAG}" pattern-tei-rerank:latest
docker image inspect pattern-tei-embed:latest >/dev/null || { echo "ERROR: embed image missing after pull+retag"; exit 1; }
docker image inspect pattern-tei-rerank:latest >/dev/null || { echo "ERROR: rerank image missing after pull+retag"; exit 1; }
echo "infra images: OK"

# B0.3 — fetch the infra repo (idempotent: wipes any stale /tmp clone first).
# Pinned to a verified commit — no release tags exist upstream. This SHA was
# checked to contain docker-compose.yml (pattern-tei-embed/rerank containers,
# pattern-tei-shared network) and pattern-tei-infra.service (User=graemer
# template). To refresh: `git ls-remote https://github.com/olk/pattern-tei-infra HEAD`.
rm -rf /tmp/pattern-tei-infra
git clone https://github.com/olk/pattern-tei-infra /tmp/pattern-tei-infra
git -C /tmp/pattern-tei-infra checkout -q 0768b239f8ff2359ab84cf89cfe0546324881522
test "$(git -C /tmp/pattern-tei-infra rev-parse HEAD)" = 0768b239f8ff2359ab84cf89cfe0546324881522 || { echo "ERROR: infra pin mismatch"; exit 1; }
test -f /tmp/pattern-tei-infra/docker-compose.yml || { echo "ERROR: infra compose missing"; exit 1; }
test -f /tmp/pattern-tei-infra/pattern-tei-infra.service || { echo "ERROR: infra unit missing"; exit 1; }
echo "infra repo: OK (pinned 0768b23)"

# B0.4 — install compose + unit (re-derives SERVICE_USER + group check).
SERVICE_USER="${SUDO_USER:-$USER}"; test -n "$SERVICE_USER" || { echo "ERROR: cannot determine service user"; exit 1; }
id -nG "$SERVICE_USER" | tr ' ' '\n' | grep -qx docker || { echo "ERROR: $SERVICE_USER not in docker group"; exit 1; }
sudo install -d /etc/pattern-tei-infra
[ -f /etc/pattern-tei-infra/docker-compose.yml ] && sudo cp -a /etc/pattern-tei-infra/docker-compose.yml "/etc/pattern-tei-infra/docker-compose.yml.bak-$(date +%Y%m%d-%H%M%S)" && echo "backed up infra compose"
sudo install -m 644 /tmp/pattern-tei-infra/docker-compose.yml /etc/pattern-tei-infra/
sed "s/^User=graemer$/User=${SERVICE_USER}/" /tmp/pattern-tei-infra/pattern-tei-infra.service \
  | sudo tee /etc/systemd/system/pattern-tei-infra.service > /dev/null
sudo chmod 644 /etc/systemd/system/pattern-tei-infra.service
grep -qx "User=${SERVICE_USER}" /etc/systemd/system/pattern-tei-infra.service || { echo "ERROR: User= substitution failed (template drift?)"; exit 1; }
echo "infra unit User=$SERVICE_USER: OK"
sudo systemctl daemon-reload
sudo systemctl reset-failed pattern-tei-infra.service 2>/dev/null || true
sudo systemctl enable --now pattern-tei-infra.service

# B0.5 — verify: both containers must reach "healthy" within 4 min.
timeout 240 bash -c 'until [ "$(docker inspect -f "{{.State.Health.Status}}" pattern-tei-embed 2>/dev/null)" = healthy ] && [ "$(docker inspect -f "{{.State.Health.Status}}" pattern-tei-rerank 2>/dev/null)" = healthy ]; do sleep 5; done' \
  && echo "infra health: OK (2/2 healthy)" \
  || { echo "infra health TIMEOUT — diagnosing:"; docker ps --format '{{.Names}} {{.Status}}'; docker inspect -f '{{.Name}} {{.State.Health.Status}}' pattern-tei-embed pattern-tei-rerank; exit 1; }
```

Note: this stack is shared with the sibling `architecture-pattern-mcp`,
`design-pattern-mcp`, and `blockchain-pattern-mcp` servers. The B0.0 check
above is the detector — if it printed "skipping rest of B0", another server
already installed it.

CPU-only infra host: run the `-cpu` TEI pair instead — replace B0.1/B0.2 with
this (no Hub pulls), then continue at B0.3:

```bash
make docker-build-tei-cpu
docker image inspect agent-pattern-tei-embed-cpu:latest >/dev/null || { echo "ERROR: cpu embed build missing"; exit 1; }
docker image inspect agent-pattern-tei-rerank-cpu:latest >/dev/null || { echo "ERROR: cpu rerank build missing"; exit 1; }
docker tag agent-pattern-tei-embed-cpu:latest pattern-tei-embed:latest
docker tag agent-pattern-tei-rerank-cpu:latest pattern-tei-rerank:latest
echo "infra images (CPU): OK"
# Then B0.3–B0.5 as written (or `sudo systemctl restart pattern-tei-infra`
# when the unit is already installed), plus the MCP-side overlay in §B2-CPU.
```

Same models, shared embedding-index snapshot: switching lanes never forces a
re-embed.

### B1 — MCP image under the local name the unit checks

```bash
VERSION=$(grep -m 1 '^version' pyproject.toml | sed -E 's/.*"([^"]+)".*/\1/')
test -n "$VERSION" || { echo "ERROR: could not parse version from pyproject.toml"; exit 1; }
MCP_TAG="$VERSION"
docker pull "olkowa/agent-pattern-mcp:${MCP_TAG}" || { echo "tag ${MCP_TAG} missing — using latest"; MCP_TAG=latest; docker pull "olkowa/agent-pattern-mcp:latest"; }
docker tag "olkowa/agent-pattern-mcp:${MCP_TAG}" agent-pattern-mcp:latest
docker image inspect agent-pattern-mcp:latest >/dev/null || { echo "ERROR: MCP image missing after pull+retag"; exit 1; }
echo "MCP image agent-pattern-mcp:latest (tag $MCP_TAG): OK"
```

(`agent-pattern-mcp.service` runs `ExecStartPre=docker image inspect
agent-pattern-mcp:latest` — the retag is what makes that pass.)

### B2 — configuration files under `/etc/agent-pattern-mcp/`

```bash
# B2.1 — compose + config. Backs up existing files first: re-runs never
# silently wipe GENERATOR_* customizations — diff the .bak files and re-apply.
sudo install -d /etc/agent-pattern-mcp/config
for f in /etc/agent-pattern-mcp/docker-compose.yml /etc/agent-pattern-mcp/config/config.json; do
  [ -e "$f" ] && sudo cp -a "$f" "$f.bak-$(date +%Y%m%d-%H%M%S)" && echo "backed up $f"
done
sudo install -m 644 systemd/docker-compose.yml /etc/agent-pattern-mcp/
# The repo config is the canonical template ({env:VAR:-default} expansion;
# compose-provided env vars override it — variable groups listed in B2.2).
sudo install -m 644 config/config.json /etc/agent-pattern-mcp/config/
python3 -m json.tool /etc/agent-pattern-mcp/config/config.json >/dev/null && echo "config JSON: OK"

# B2.2 — .env: read by the unit (EnvironmentFile) and by compose interpolation.
# root:docker 640: the service runs as a non-root docker-group user, which
# must be able to read the file; the docker group is effectively privileged.
# With MINIMAXAI_API_KEY exported the exported value wins (placeholder refused,
# existing file backed up, CPU-lane COMPOSE_FILE line preserved). Without it,
# an existing file holding a real key is kept; otherwise this fails loudly.
if [ -n "${MINIMAXAI_API_KEY:-}" ]; then
  case "$MINIMAXAI_API_KEY" in sk-REPLACE-ME|sk-...) echo "ERROR: placeholder API key"; exit 1;; esac
  [ -f /etc/agent-pattern-mcp/.env ] && sudo cp -a /etc/agent-pattern-mcp/.env "/etc/agent-pattern-mcp/.env.bak-$(date +%Y%m%d-%H%M%S)" && echo "backed up .env"
  CPU_LINE="$(grep '^COMPOSE_FILE=' /etc/agent-pattern-mcp/.env 2>/dev/null || true)"
  sudo tee /etc/agent-pattern-mcp/.env > /dev/null <<EOF
MINIMAXAI_API_KEY=${MINIMAXAI_API_KEY}
COMPOSE_PROJECT_NAME=agpmcp-systemd
EOF
  [ -n "$CPU_LINE" ] && echo "$CPU_LINE" | sudo tee -a /etc/agent-pattern-mcp/.env > /dev/null && echo "preserved $CPU_LINE"
elif [ -f /etc/agent-pattern-mcp/.env ] && ! grep -q 'sk-REPLACE-ME' /etc/agent-pattern-mcp/.env; then
  echo "keeping existing .env (key not exported, real key present)"
else
  echo "ERROR: export a real MINIMAXAI_API_KEY first"; exit 1
fi
sudo chown root:docker /etc/agent-pattern-mcp/.env
sudo chmod 640 /etc/agent-pattern-mcp/.env
SERVICE_USER="${SUDO_USER:-$USER}"
sudo -u "$SERVICE_USER" test -r /etc/agent-pattern-mcp/.env || { echo "ERROR: $SERVICE_USER cannot read /etc/agent-pattern-mcp/.env"; exit 1; }
echo ".env readable by $SERVICE_USER: OK"
! grep -q 'sk-REPLACE-ME' /etc/agent-pattern-mcp/.env && echo ".env: OK (root:docker 640, real key)"
```

Env vars the compose file provides (these override the `{env:...}` defaults
in `config.json`; the compose file is authoritative for values):

| Group | Variables |
|---|---|
| Generator (MiniMax defaults; see Switching section) | `GENERATOR_PROVIDER/MODEL/BASE_URL/API_KEY/TEMPERATURE/TOP_P/TOP_K` |
| Embedder / reranker | `EMBEDDER_PROVIDER/BASE_URL/BATCH_SIZE/API_KEY`, `RERANKER_BASE_URL/TIMEOUT` |
| Retrieval tuning | `RETRIEVAL_BM25_TOP_K/DENSE_TOP_K/TOP_K_PATTERNS/DENSE_WEIGHT/BM25_WEIGHT/MIN_FUSION_SCORE/RERANK_TOP_N/USE_LEAN_WIRE_SCHEMA/TOPOLOGY_SCORE_THRESHOLD/ANALYSIS_BLEND_WEIGHT/FUSION_BLEND_WEIGHT/WEIGHT_SMOOTHING_ALPHA/VERBOSE_TIMING`, `EMBED_CLIENT_BATCH_SIZE` |
| Runtime | `PIPELINE_TIMEOUT_SECONDS`, `REASONING_ENABLED/SPAWN_TIMEOUT_SECONDS/STEP_TIMEOUT_SECONDS/MAX_TOTAL_STEPS/QUIET_STDERR/FAIL_FAST`, `TASKS_HEARTBEAT_ENABLED/INTERVAL_SECONDS`, `EMBEDDING_CACHE`, `PATTERN_DIRECTORY`, `TRANSPORT/HOST/PORT`, `LOGGING_LEVEL/FORMAT`, `LITELLM_LOG_LEVEL` |

### B2-CPU — CPU lane overlay for the MCP stack (CPU-only infra host only)

The MCP container itself is CPU-only in both lanes; the overlay only lowers
`EMBEDDER_BATCH_SIZE` from 8 to 4 (candle-on-CPU cap). Run right after B2
(before B3), or `reload` an existing install afterwards:

```bash
sudo install -m 644 systemd/docker-compose.cpu.yml /etc/agent-pattern-mcp/
if grep -q '^COMPOSE_FILE=' /etc/agent-pattern-mcp/.env 2>/dev/null; then
  sudo sed -i 's/^COMPOSE_FILE=.*/COMPOSE_FILE=docker-compose.yml:docker-compose.cpu.yml/' /etc/agent-pattern-mcp/.env
else
  echo 'COMPOSE_FILE=docker-compose.yml:docker-compose.cpu.yml' | sudo tee -a /etc/agent-pattern-mcp/.env > /dev/null
fi
sudo chown root:docker /etc/agent-pattern-mcp/.env   # sed -i recreates the file; restore ownership
sudo chmod 640 /etc/agent-pattern-mcp/.env
grep -qx 'COMPOSE_FILE=docker-compose.yml:docker-compose.cpu.yml' /etc/agent-pattern-mcp/.env && echo "CPU overlay: OK"
# Apply: continue with B3, or on an existing install:
#   sudo systemctl reload agent-pattern-mcp
```

Switch back by deleting the `COMPOSE_FILE` line, retagging the `-gpu` images
onto `pattern-tei-*:latest`, and reloading both units. An explicit
`EMBED_CLIENT_BATCH_SIZE` in `.env` overrides the overlay default in both
lanes — lower it when switching lanes.

### B3 — install and enable the unit

```bash
SERVICE_USER="${SUDO_USER:-$USER}"; test -n "$SERVICE_USER" || { echo "ERROR: cannot determine service user"; exit 1; }
id -nG "$SERVICE_USER" | tr ' ' '\n' | grep -qx docker || { echo "ERROR: $SERVICE_USER not in docker group"; exit 1; }
sed "s/^User=graemer$/User=${SERVICE_USER}/" systemd/agent-pattern-mcp.service \
  | sudo tee /etc/systemd/system/agent-pattern-mcp.service > /dev/null
sudo chmod 644 /etc/systemd/system/agent-pattern-mcp.service
grep -qx "User=${SERVICE_USER}" /etc/systemd/system/agent-pattern-mcp.service || { echo "ERROR: User= substitution failed (template drift?)"; exit 1; }
! grep -qx 'User=graemer' /etc/systemd/system/agent-pattern-mcp.service && echo "unit User=$SERVICE_USER: OK"
sudo systemd-analyze verify agent-pattern-mcp.service || echo "verify reported issues — review output above (non-fatal)"
sudo systemctl daemon-reload
sudo systemctl reset-failed agent-pattern-mcp.service 2>/dev/null || true
sudo systemctl enable --now agent-pattern-mcp.service
systemctl is-active -q agent-pattern-mcp && echo "unit active: OK"
```

### B4 — verify

```bash
# Unit state: is-active prints "active"; show clarifies the oneshot sub-state
# (RemainAfterExit=yes → SubState=exited is CORRECT, not a failure).
systemctl is-active agent-pattern-mcp              # expect: active
systemctl show -p ActiveState -p SubState agent-pattern-mcp  # ActiveState=active SubState=exited

# Container health within 2 min (start_period 40 s; TEI cold start lives in B0).
timeout 120 bash -c 'until [ "$(docker inspect -f "{{.State.Health.Status}}" agent-pattern-mcp 2>/dev/null)" = healthy ]; do sleep 5; done' \
  && echo "MCP health: OK" \
  || { echo "health TIMEOUT — diagnosing:"; docker ps --format '{{.Names}} {{.Status}}'; docker logs --tail=30 agent-pattern-mcp; exit 1; }

# MCP probe within 2 min (GET /health is 404 by design).
timeout 120 bash -c 'until [ "$(curl -s -o /dev/null -w "%{http_code}" -X POST "http://localhost:8811/mcp" -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream" -d "{\"jsonrpc\":\"2.0\",\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{},\"clientInfo\":{\"name\":\"probe\",\"version\":\"0.0.0\"}},\"id\":1}")" = 200 ]; do sleep 5; done' \
  && echo "probe: 200 OK" \
  || { echo "probe TIMEOUT"; docker logs --tail=30 agent-pattern-mcp; exit 1; }

# TEI reachability from inside the MCP container (retried; TEI may still warm).
timeout 120 bash -c 'until [ "$(docker exec agent-pattern-mcp python -c "import urllib.request; print(urllib.request.urlopen(\"http://pattern-tei-embed:8080/health\", timeout=5).status)" 2>/dev/null)" = 200 ]; do sleep 5; done' \
  && echo "TEI reachable: OK" \
  || { echo "TEI reachability TIMEOUT"; exit 1; }
```

Installed endpoint: `http://localhost:8811/mcp` (streamable-http).

### B5 — day-2 operations

```bash
sudo systemctl stop     agent-pattern-mcp   # compose down
sudo systemctl start    agent-pattern-mcp   # compose up -d
sudo systemctl reload   agent-pattern-mcp   # recreate containers after editing
                                            # /etc/agent-pattern-mcp/ compose or .env (ExecReload; lighter than restart)
sudo systemctl restart  agent-pattern-mcp   # full stop + start (heavier; use when reload is not enough)
# Update to a newer release: check out the new tag in the repo, re-run B1
# pull+retag, then
sudo systemctl reload agent-pattern-mcp
# Logs (one-shot, never hanging):
journalctl -u agent-pattern-mcp -n 50
docker compose -p agpmcp-systemd -f /etc/agent-pattern-mcp/docker-compose.yml logs --tail=100 agent-pattern-mcp
# Follow live with a bound (30 s cap for agents):
timeout 30 docker compose -p agpmcp-systemd -f /etc/agent-pattern-mcp/docker-compose.yml logs -f agent-pattern-mcp
```

`reload` recreates changed containers in place and is the tool after editing
the compose file, the `.env` file, or swapping images; `restart` stops the
stack fully first. Both are provided by the unit (`ExecReload` /
stop+start).

## Switching the generator LLM

Both compose files set the MiniMax generator env block. The image reads these
7 variables (`config.json` additionally supports `{env:GENERATOR_STREAM}`):

| Variable | MiniMax default | Notes |
|---|---|---|
| `GENERATOR_PROVIDER` | `minimax` | LiteLLM provider id |
| `GENERATOR_MODEL` | `minimax/MiniMax-M2.7` | LiteLLM syntax: `provider/model` |
| `GENERATOR_BASE_URL` | `https://api.minimax.io/v1` | provider endpoint |
| `GENERATOR_API_KEY` | `${MINIMAXAI_API_KEY}` | must match the provider; key lives in the env file |
| `GENERATOR_TEMPERATURE` | `0.1` | keep unless retuning |
| `GENERATOR_TOP_P` | `1.0` | keep unless retuning |
| `GENERATOR_TOP_K` | `20` | keep unless retuning |

Non-interactive swap to another LiteLLM provider (OpenAI shown; keep
`TEMPERATURE/TOP_P/TOP_K` unless retuning). The script aborts when any of the
four lines is not found (template drift) instead of half-editing:

```bash
FILE=docker/docker-compose.yml
# FILE=/etc/agent-pattern-mcp/docker-compose.yml   # Path B: use this line instead
case "$FILE" in /etc/*) SUDO=sudo;; *) SUDO=;; esac
$SUDO cp -a "$FILE" "$FILE.bak-$(date +%Y%m%d-%H%M%S)" && echo "backed up $FILE"
$SUDO python3 - "$FILE" <<'PY'
import sys
path = sys.argv[1]
new = {
    "GENERATOR_PROVIDER": "openai",
    "GENERATOR_MODEL": "openai/gpt-4o-mini",  # LiteLLM syntax: provider/model
    "GENERATOR_BASE_URL": "https://api.openai.com/v1",
    "GENERATOR_API_KEY": "${OPENAI_API_KEY}",
}
lines, changed = [], set()
for line in open(path):
    for k, v in new.items():
        if f"- {k}=" in line:
            line = f"      - {k}={v}\n"
            changed.add(k)
    lines.append(line)
missing = set(new) - changed
if missing:
    sys.exit(f"ERROR: lines not found: {sorted(missing)}")
open(path, "w").write("".join(lines))
print(f"swapped GENERATOR_* block in {path}")
PY
grep -nE 'GENERATOR_(PROVIDER|MODEL|BASE_URL|API_KEY)=' "$FILE"
```

Then point the new key variable at a real key and apply:

```bash
# Path A:
grep -q '^OPENAI_API_KEY=' docker/.env 2>/dev/null || echo "OPENAI_API_KEY=${OPENAI_API_KEY:?export OPENAI_API_KEY first}" >> docker/.env
# Path B (append preserving root:docker 640):
# grep -q '^OPENAI_API_KEY=' /etc/agent-pattern-mcp/.env || echo "OPENAI_API_KEY=${OPENAI_API_KEY:?export OPENAI_API_KEY first}" | sudo tee -a /etc/agent-pattern-mcp/.env > /dev/null
```

Apply: Path A `down` + `up -d` (same `-f` pair as A4); Path B `sudo systemctl
reload agent-pattern-mcp` (full `restart` also works). Re-verify with the
A6/B4 probe. Full provider list:
[LiteLLM providers](https://docs.litellm.ai/docs/providers). Note: B2 re-runs
overwrite the compose file — re-apply this swap afterwards (the `.bak` copy
shows what changed).

## Troubleshooting

| Symptom | Cause → fix |
|---|---|
| `GET /health` returns 404 | Expected — FastMCP streamable-http exposes no GET /health. Probe `POST /mcp` (A6/B4). |
| `/var/cache/agent-pattern-mcp` missing on the host although the log shows a cache hit | Expected — the logged path is the *in-container* view of the named volume. Host data lives at `docker volume inspect --format '{{.Mountpoint}}' agent-pattern-mcp-dev-embedding-index` (Path A) or `agent-pattern-mcp-systemd-embedding-index` (Path B) — fixed `name:` fields, immune to `COMPOSE_PROJECT_NAME`/`-p` renames; list it without sudo via `docker exec <container> ls /var/cache/agent-pattern-mcp/embedding-index`. Verify the mount with `docker inspect -f '{{json .Mounts}}' <container>`. |
| `docker image inspect agent-pattern-mcp:latest` failed (unit start) | B1 retag step missed or used a different tag. |
| `network pattern-tei-shared not found` | TEI infra not running: `sudo systemctl start pattern-tei-infra.service`. |
| MCP container unhealthy; logs show TEI connection errors | TEI still cold-starting (start_period 120 s) — the A5/B0.5/B4 loops already retry past this; if they timed out, verify B0. |
| Container healthy but tool calls fail with 401/502 | Generator API key wrong/missing in the env file, placeholder left in place, or provider env block mismatched — see generator section. |
| Unit fails reading environment file | `/etc/agent-pattern-mcp/.env` missing or unreadable: recreate per B2 (`root:docker 640`, service user in `docker` group — the B2 readability check proves it). |
| `start request repeated too quickly` | Earlier start failed; install runs `reset-failed` before each `enable --now`, but on a manual retry run `systemctl reset-failed agent-pattern-mcp` first. Inspect `journalctl -u agent-pattern-mcp -n 50`, fix, then start again. |
| Image pull fails even for `latest` | No published release (A1/B0.1/B1 already fall back automatically); check `https://hub.docker.com/r/olkowa/agent-pattern-mcp/tags` and build locally per the A1 comment. |

## Uninstall

```bash
# Path B (keeps images, named volumes, and /tmp/pattern-tei-infra — see
# "optional full cleanup" below for complete removal).
sudo systemctl disable --now agent-pattern-mcp.service
sudo rm /etc/systemd/system/agent-pattern-mcp.service
sudo rm -rf /etc/agent-pattern-mcp
# TEI infra — ONLY if no other pattern MCP server on this host uses it
# (stop MCP stacks first: removing it breaks their TEI connectivity).
if [ -f /etc/systemd/system/pattern-tei-infra.service ]; then
  sudo systemctl disable --now pattern-tei-infra.service
  sudo rm /etc/systemd/system/pattern-tei-infra.service
  sudo rm -rf /etc/pattern-tei-infra
else
  echo "no shared infra installed — skipping"
fi
# Remove the shared network only when no container still uses it:
NET_N=$(docker network inspect -f '{{len .Containers}}' pattern-tei-shared 2>/dev/null || echo missing)
if [ "$NET_N" = "missing" ]; then echo "network already gone"
elif [ "$NET_N" = "0" ]; then docker network rm pattern-tei-shared
else echo "pattern-tei-shared still has $NET_N container(s) — leaving it"; fi
sudo systemctl daemon-reload

# Path A (keeps images and the embedding-index volume):
docker compose --env-file docker/.env -f docker/docker-compose.yml down
# CPU lane: add `-f docker/docker-compose.cpu.yml` before `down`.
rm docker/.env   # uninstall deletes the key file (day-to-day stop keeps it)

# Optional full cleanup (both paths) — explicit data loss, run only if meant:
# docker volume rm agent-pattern-mcp-dev-embedding-index agent-pattern-mcp-systemd-embedding-index
# docker image rm agent-pattern-mcp:latest pattern-tei-embed:latest pattern-tei-rerank:latest
# rm -rf /tmp/pattern-tei-infra
```

## Embedding-index cache

The server embeds every catalogue domain slug once at startup (`_build_retrievers`:
one text per unique slug through the configured embedder). It snapshots that
dense index to disk and reloads it on the next start, so a restart costs one probe
embedding instead of a full corpus embedding pass. Confirm behavior after any
start with:

```bash
docker logs agent-pattern-mcp-dev 2>&1 | grep 'Embedding index cache'   # Path A (hit / miss / snapshot-written line)
# Path B: docker logs agent-pattern-mcp 2>&1 | grep 'Embedding index cache'
```

- **Path**: `EMBEDDING_CACHE`. The image bakes the default
  `/var/cache/agent-pattern-mcp/embedding-index` (host runs use
  `~/.config/agent-pattern-mcp/embedding-index`); `0` (or
  `false`/`off`/`no`) disables the cache entirely and restores the
  embed-every-start behaviour. Set it in the compose `environment:` block
  (both compose files pin the default explicitly) or via `.env` expansion.
- **Contents**: `manifest.json` (commit marker) plus `docstore.json`,
  `index_store.json`, `default__vector_store.json` and two empty placeholders.
  A directory without `manifest.json` is ignored and rebuilt.
- **Survives image upgrades**: both compose files mount a NAMED volume with a
  fixed `name:` field (`agent-pattern-mcp-dev-embedding-index` /
  `agent-pattern-mcp-systemd-embedding-index`, immune to
  `COMPOSE_PROJECT_NAME`/`-p` renames) at that path, so a rebuilt
  or re-pulled image, `docker compose down`/`up`, and a `docker compose down -v`
  of any other stack all keep the snapshot. It is deliberately not inside the
  config mount: `git clean` / a fresh clone / a config re-install can no longer
  take it with them.
  `docker compose down -v` (or `docker volume rm <name>`) is the explicit reset —
  the next start re-embeds the corpus.
  A bare `docker run` gets no volume: pass
  `-v agent-pattern-mcp-embedding-index:/var/cache/agent-pattern-mcp/embedding-index`
  if you want the cache to outlive that container.
- **Invalidated automatically** by a changed embedding function (provider,
  `base_url`, resolved model name, query/text instruction prefixes), a changed slug
  corpus, or a probe-vector mismatch (a redeployed TEI sidecar serving a different
  model behind an unchanged config). Log lines: `Embedding index cache hit: N slugs,
  0 corpus embed calls (snapshot <cache-dir>)`, `Embedding index cache miss
  (<reason>); embedding corpus`, `Embedding index snapshot written: N slugs (path
  <cache-dir>)` (emitted immediately after the embedding pass, before any other
  startup step) and `Embedding index cache disabled; embedding corpus` when the
  cache is switched off — that case is never reported as a miss.
- **Writability**: the image creates the directory as `1000:1000` before
  `USER 1000:1000`, and Docker copies that ownership into a fresh volume — so a
  new named volume is writable without a chown step. A root-owned read-only
  directory instead logs `Embedding index cache write failed (...)` and the
  server runs cacheless — never failing the start.
- **Single writer**: no locking; run one server process per cache directory
  (the deployment model here — dev and systemd stacks use separate paths).
- **Upgrading from a pre-cache image**: an older container image has no snapshot
  support at all — it re-embeds the corpus every start and logs neither line.
  Refresh the image: `make docker-build` rebuilds the server image only (fast —
  the right scope for a cache upgrade), while `make docker-build-all` additionally
  rebuilds both TEI pairs (only needed when the pulls fail or no release is
  published, per the A1 fallback). Then re-install the compose file for your path
  (B2 for systemd — the volume mount lives there, so skipping B2 leaves the new
  image on a container-layer cache; B2 backs up first, so diff the `.bak` files
  and re-apply any `GENERATOR_*` customizations), then recreate the container
  (`docker compose up -d` / `sudo systemctl reload agent-pattern-mcp`).
  The first start re-embeds the corpus once and writes the snapshot; later
  restarts are warm.
