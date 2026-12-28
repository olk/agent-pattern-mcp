# Agent Pattern MCP Server

A catalog of 68 patterns for building AI agents: ReAct, supervisor-worker, reflexion, agentic RAG, guardrails, human-in-the-loop and more. It works with Claude Code, Codex, OpenCode, VS Code and other MCP clients.

Your agent can:

- **Look up a pattern:** what it gives you, what it costs, and when to avoid it. This needs no API key.
- **Get a recommendation:** your coding agent describes the task, and the server returns a topology and matching patterns with scores.
- **Get a complete design:** agents, their relationships, tool contracts and state, scored for qualities such as reliability, cost and safety.

## What an answer looks like

Ask your agent:

> Look up the react pattern in agent-pattern. What does it cost me, and when should I avoid it?

The catalog entry says, among other things:

**What it costs**

- Sequential tool execution (no parallelism)
- More LLM calls than plan-first patterns such as REWOO
- Can loop without careful iteration control

**When to avoid it**

- No tools needed
- Parallel execution is more efficient
- Cost is the primary concern

**Common mistakes**

- Unbounded iteration
- Trusting tool observations without sanitization (prompt injection vector)
- No per-tool timeout definitions

## Start it

You need Docker with Compose 2.20 or newer on 64-bit x86 Linux, and about 5 GB of free disk space.

```bash
git clone https://github.com/olk/agent-pattern-mcp.git && cd agent-pattern-mcp
cp docker/.env.example docker/.env     # put your LLM provider's API key into docker/.env
make docker-up-cpu                     # downloads 2.1 GB
```

The clone is only for the Compose files; the images come ready-made from Docker Hub. The first start takes a minute or two after the download. Then the server answers at `http://localhost:8821/mcp`. Stop it with `make docker-down`.

**With an NVIDIA GPU,** run `make docker-up-gpu` instead. It downloads 6.2 GB and needs 18 GB of free disk space, a GTX 10 series card or newer, the NVIDIA Container Toolkit 1.18 or newer, and Docker 28.3 or newer. `nvidia-ctk cdi list` must show `nvidia.com/gpu=all`.

**Or let your coding agent install it.** Give it this:

```text
Install agent-pattern-mcp by following Path A of
https://raw.githubusercontent.com/olk/agent-pattern-mcp/main/INSTALL.md
The API key is in the environment variable MINIMAXAI_API_KEY.
```

## Connect your agent

```bash
# Claude Code
claude mcp add --scope user --transport http agent-pattern http://localhost:8821/mcp

# Codex
codex mcp add agent-pattern --url http://localhost:8821/mcp

# OpenCode
opencode mcp add agent-pattern --global --url http://localhost:8821/mcp
```

For VS Code, save this as `.mcp.json` in your project folder:

```json
{
  "mcpServers": {
    "agent-pattern": {
      "type": "http",
      "url": "http://localhost:8821/mcp",
      "tools": ["*"]
    }
  }
}
```

Codex stops a call after 60 seconds, which is too short for a complete design. Raise the limit in `~/.codex/config.toml`:

```toml
[mcp_servers.agent-pattern]
url = "http://localhost:8821/mcp"
tool_timeout_sec = 1200
```

## Tools

| Tool | What you get | Takes |
|---|---|---|
| `list_agent_patterns` | The patterns, all of them or by category and domain | under a second |
| `get_agent_pattern` | One pattern in full | under a second |
| `analyze_agent_system` | A topology and matching patterns for your task | up to a minute |
| `design_agent_system` | A complete design with a review | 5 to 10 minutes |
| `generate_agent_system` | A design from patterns you choose | minutes |
| `evaluate_agent_system` | A review of an existing design | minutes |
| `submit_agent_design_job`, `get_agent_design_status`, `cancel_agent_design` | The complete design as a background job | 5 to 10 minutes |

The first two need no LLM. The background job is for clients that stop long calls, such as Cursor and Claude Desktop.

## Choose the LLM

Lookups work without an LLM. Recommendations and designs need one. The settings file is prepared for MiniMax M2.7: put a key from [platform.minimax.io](https://platform.minimax.io) into `MINIMAXAI_API_KEY`.

To use another provider, set these four lines in `docker/.env` instead:

```ini
GENERATOR_PROVIDER=openai
GENERATOR_MODEL=openai/MODEL-NAME
GENERATOR_BASE_URL=https://api.openai.com/v1
GENERATOR_API_KEY=sk-...
```

Any provider [LiteLLM](https://docs.litellm.ai/docs/providers) supports will do. The model must be able to answer with JSON in a given structure. Run the `make` command again to apply the change.

## If something goes wrong

- **`ERR_009`:** the call to the LLM provider failed. Check the key and the model in `docker/.env`.
- **HTTP 410 or `ModelDeprecated`:** the provider retired the model. Set a current one with `GENERATOR_MODEL`.
- **Your agent doesn't see the tools:** `docker ps` must show the three containers as `healthy`, and the address must end in `/mcp`.
- **404 on `/health`:** that's normal. The server only answers on `/mcp`.

The README has a longer [troubleshooting list](https://github.com/olk/agent-pattern-mcp#troubleshooting).

## Images

Compose starts three containers:

| Image | What it does |
|---|---|
| `olkowa/agent-pattern-mcp` | The MCP server |
| `olkowa/pattern-tei-embed` [`-cpu`](https://hub.docker.com/r/olkowa/pattern-tei-embed-cpu) or [`-gpu`](https://hub.docker.com/r/olkowa/pattern-tei-embed-gpu) | Finds patterns that could fit your requirements |
| `olkowa/pattern-tei-rerank` [`-cpu`](https://hub.docker.com/r/olkowa/pattern-tei-rerank-cpu) or [`-gpu`](https://hub.docker.com/r/olkowa/pattern-tei-rerank-gpu) | Sorts them by how well they fit |

All images are built for linux/amd64. Each has the tag `latest` and one tag per release. All four pattern servers use the same two search images, so you download those only once.

## More

- [Source code, documentation and issues](https://github.com/olk/agent-pattern-mcp)
- [Installation guide](https://github.com/olk/agent-pattern-mcp/blob/main/INSTALL.md), which also covers running the server permanently with systemd
- The other pattern servers: [architecture-pattern-mcp](https://hub.docker.com/r/olkowa/architecture-pattern-mcp) (128 patterns for splitting up a system), [design-pattern-mcp](https://hub.docker.com/r/olkowa/design-pattern-mcp) (486 patterns for the code inside a component), [blockchain-pattern-mcp](https://hub.docker.com/r/olkowa/blockchain-pattern-mcp) (109 patterns for on-chain protocols)
- License: [MIT](https://github.com/olk/agent-pattern-mcp/blob/main/LICENSE)
