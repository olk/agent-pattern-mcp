# systemd integration

This directory ships the files that run **agent-pattern-mcp** as a systemd-managed
Docker Compose stack that starts on boot.

| File | Purpose |
|---|---|
| `agent-pattern-mcp.service` | systemd unit template (installed to `/etc/systemd/system/`; `User=graemer` is replaced with the installing user) |
| `docker-compose.yml` | **Production / systemd**: no `build:`, absolute paths, TEI reached over the shared `pattern-tei-shared` network (installed to `/etc/agent-pattern-mcp/`) |
| `docker-compose.cpu.yml` | CPU lane overlay (`EMBEDDER_BATCH_SIZE=4`), selected by `COMPOSE_FILE` in the installed `.env` |

The dev stack (`docker/docker-compose.yml`) runs its own TEI sidecars on port 8821; the
systemd stack uses port 8811 (`MCP_HOST_PORT` in its `.env`) and the shared TEI infra. Don't
edit one expecting the other to pick up the change.

## Install

**Follow [INSTALL.md — Path B](../INSTALL.md#path-b--systemd-stack-persistent-sudo-required).**
It is the only install procedure: B0 shared TEI infra → B1 MCP image pull + retag → B2 files
and `.env` under `/etc/agent-pattern-mcp/` → B3 unit install → B4 verification. This document
explains the result and covers day-2 operations.

## File layout on the host

| Path | Content |
|---|---|
| `/etc/agent-pattern-mcp/docker-compose.yml` | production compose (copy of `systemd/docker-compose.yml`) |
| `/etc/agent-pattern-mcp/docker-compose.cpu.yml` | CPU overlay (CPU-only infra host only, INSTALL.md B2-CPU) |
| `/etc/agent-pattern-mcp/config/config.json` | MCP configuration (copy of the repo's `config/config.json`) |
| `/etc/agent-pattern-mcp/.env` | `MINIMAXAI_API_KEY`, `MCP_HOST_PORT=8811`, `COMPOSE_PROJECT_NAME=agpmcp-systemd`, on CPU-only hosts `COMPOSE_FILE=...` — `root:docker 640` |
| `/etc/systemd/system/agent-pattern-mcp.service` | the unit |
| `/etc/pattern-tei-infra/` | shared TEI compose + `.env` (lane, image names) — written by INSTALL.md B0 |

The unit exports the variables in `.env` to `docker compose`. Keep comments there on lines of
their own: systemd makes a comment after a value part of the value.

`640 root:docker`, not `600 root:root`: the service runs as a non-root member of the `docker`
group, which must be able to read the file.

## Coexisting with the dev stack

The project name `agpmcp-systemd` differs from the dev stack and from the sibling
architecture-pattern-mcp stack (`apmcp-systemd`): with a shared project label, each
`up -d --remove-orphans` would delete the other container as an orphan. Container names and
host ports differ too, so both stacks can run at the same time:

```bash
make docker-up-cpu                      # dev on :8821 (or docker-up-gpu)
sudo systemctl start agent-pattern-mcp  # prod on :8811
```

## Generator LLM

The stack defaults to MiniMax. To use another LiteLLM provider, add these lines to
`/etc/agent-pattern-mcp/.env` and reload the unit. The model must be able to answer with JSON in a given structure; names
follow the [LiteLLM provider list](https://docs.litellm.ai/docs/providers).

```ini
GENERATOR_PROVIDER=openai
GENERATOR_MODEL=openai/MODEL-NAME
GENERATOR_BASE_URL=https://api.openai.com/v1
GENERATOR_API_KEY=sk-...
```

Compose files installed from release v1.2.0 or older don't read these variables; for them, use
the script in [INSTALL.md — Switching the generator LLM](../INSTALL.md#switching-the-generator-llm).

## Verify

`systemctl status` reports `active (exited)` within seconds of boot, but the
MCP container takes **up to ~40 s** to become healthy (`start_period: 40s`);
TEI readiness is owned by `pattern-tei-infra` (`start_period: 120s` there).
The unit does **not** wait for healthchecks.

```bash
systemctl status agent-pattern-mcp                          # service state
journalctl -u agent-pattern-mcp -n 50                     # last 50 log lines
docker compose -p agpmcp-systemd -f /etc/agent-pattern-mcp/docker-compose.yml ps
docker inspect -f '{{.State.Health.Status}}' agent-pattern-mcp  # "healthy" (≤ ~40 s after start)
# Probe the MCP endpoint — must print 200 (GET /health is 404 by design).
curl -s -o /dev/null -w '%{http_code}\n' -X POST "http://localhost:8811/mcp" \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"probe","version":"0.0.0"}},"id":1}'
```

## CPU lane

`LANE=cpu` in INSTALL.md (§0) sets up the shared TEI stack: `/etc/pattern-tei-infra/.env` holds
`COMPOSE_FILE=docker-compose.yml:docker-compose.cpu.yml` and `TEI_IMAGE_CPU` /
`TEI_RERANK_IMAGE_CPU` (the published `-cpu` images). INSTALL.md B2-CPU adds the matching
overlay here.

The overlay only lowers `EMBEDDER_BATCH_SIZE` to 4 (candle-on-CPU cap; the base default 8 assumes the GPU pair) — the server is CPU-only in both lanes, and the embedding-index snapshot is shared, so switching never re-embeds. An explicit `EMBED_CLIENT_BATCH_SIZE` in `.env` overrides the overlay default in both lanes. To switch lanes later, edit these variables on both sides and run `sudo systemctl reload pattern-tei-infra agent-pattern-mcp`.

## Day-to-day commands

```bash
sudo systemctl start agent-pattern-mcp       # start
sudo systemctl stop agent-pattern-mcp        # stop (compose down)
sudo systemctl restart agent-pattern-mcp     # stop + start
sudo systemctl reload agent-pattern-mcp      # recreate containers to pick up
                                               # image / compose / env file changes
journalctl -u agent-pattern-mcp -n 200     # recent logs
docker compose -p agpmcp-systemd -f /etc/agent-pattern-mcp/docker-compose.yml logs -f
```

`restart` stops the stack (SIGTERM, 10 s grace, then SIGKILL via `compose down`)
and brings it back up. `reload` is lighter: it recreates changed containers in
place and is the right tool after editing the compose file or the `.env` file.

## Updating the stack (new release → new container)

```bash
# Published release: re-run INSTALL.md B1 (pull + retag), then
sudo systemctl reload agent-pattern-mcp
# Local build from source:
make docker-build
sudo systemctl reload agent-pattern-mcp
# Changed compose / config templates: re-run INSTALL.md B2, then
sudo systemctl reload agent-pattern-mcp
```

## Restart policy

Container restart policies live in `systemd/docker-compose.yml`
(`on-failure` for the MCP server). TEI restart policies live in the
`pattern-tei-infra` stack. The systemd unit deliberately does **not** set
`Restart=`, so we don't double-manage the stack: containers own their
in-run restarts, the unit only manages the stack's presence at boot.

## Uninstall

Follow [INSTALL.md — Uninstall](../INSTALL.md#uninstall). It also removes the shared TEI infra,
but only when no other pattern server uses it.

## Troubleshooting

- **`pull access denied for agent-pattern-mcp`** → the image isn't there under its local
  name. Re-run INSTALL.md B1, or build it with `make docker-build`.
- **`start request repeated too quickly`** → an earlier start failed. Check
  `journalctl -u agent-pattern-mcp -n 50`, fix the cause, then run
  `systemctl reset-failed agent-pattern-mcp` and start again.
- **`Failed to load environment file`** → `/etc/agent-pattern-mcp/.env`
  is missing or unreadable. Recreate it with INSTALL.md B2 (`root:docker 640`).
- **`active (exited)` but `docker compose ps` shows `Exit`/`Restarting`** → a
  container is crash-looping. Check `docker compose -p agpmcp-systemd logs <svc>`.
- **`active (exited)` but no containers** → `docker compose up -d` failed;
  check `journalctl -u agent-pattern-mcp`.
- **MCP server can't reach TEI at boot** → wait ~2 min for TEI's
  `start_period` to elapse, or check TEI health with `docker compose ps`.
- **`network pattern-tei-shared not found`** → the shared TEI infra stack isn't
  running. Start it first: `sudo systemctl start pattern-tei-infra`.
