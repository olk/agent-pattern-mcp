# agent-pattern-mcp Helm chart

Deploys the **agent-pattern-mcp** MCP server (streamable HTTP transport) into namespace `ai`.

- Image: Docker Hub `docker.io/olkowa/agent-pattern-mcp:1.2.1` (public, no pull secret).
- Shared TEI services from the [`pattern-tei-infra` chart](https://github.com/olk/pattern-tei-infra/tree/main/helm) in namespace `ai`: `pattern-tei-embed:8080` and `pattern-tei-rerank:8080`.
- Generator LLM: **DeepSeek V4.1 Flash** through the OpenCode Go OpenAI-compatible gateway (`https://opencode.ai/inference/go/v1`).
- Exposure: `ClusterIP` Service only (no Ingress, NodePort or LoadBalancer).

| Workload | Service | In-cluster URL (same namespace `ai`) | FQDN |
|---|---|---|---|
| agent-pattern-mcp | `agent-pattern-mcp` (ClusterIP, port `8050`) | `http://agent-pattern-mcp:8050/mcp` | `agent-pattern-mcp.ai.svc.cluster.local:8050` |
| TEI embedder (dependency) | `pattern-tei-embed` (ClusterIP, port `8080`) | `http://pattern-tei-embed:8080` | `pattern-tei-embed.ai.svc.cluster.local:8080` |
| TEI reranker (dependency) | `pattern-tei-rerank` (ClusterIP, port `8080`) | `http://pattern-tei-rerank:8080` | `pattern-tei-rerank.ai.svc.cluster.local:8080` |

## Prerequisites

- A Kubernetes cluster and Helm 3.
- Namespace `ai`:

  ```bash
  kubectl get namespace ai || kubectl create namespace ai
  ```

- The `pattern-tei-infra` chart installed in namespace `ai` with both Deployments Ready (its GPU cold start can take up to ~270 s for the embedder and ~210 s for the reranker). The MCP server performs an embedding probe at startup warmup and exits if `pattern-tei-embed` is unreachable; it calls `pattern-tei-rerank` on every retrieval. If the TEI Services are missing or have no ready endpoints, the pod exits and is restarted until they answer.
- An OpenCode Go API key in the shell variable `OPENCODE_API_KEY` (never commit it or pass it to Helm).
- Network access to Docker Hub to pull `docker.io/olkowa/agent-pattern-mcp:1.2.1`, and from the pod to `opencode.ai` for the LLM calls.

The chart must be installed into namespace `ai`; template guards reject any other namespace, any `service.type` other than `ClusterIP`, an invalid `service.sessionAffinity`, a `replicaCount` below 1, a relative `app.embeddingCache`, and an empty `opencodeApiKey.name`, `llm.baseUrl` or `llm.model`.

## API key Secret

The API key is stored only in a Kubernetes Secret. The chart does **not** create the Secret and never receives the key value, so it is not in `values.yaml` and not stored in Helm release data.

The Deployment reads the key from the pre-existing Secret named by `opencodeApiKey.name` (default `agent-pattern-mcp-opencode-api-key`) at key `opencodeApiKey.key` (default `OPENCODE_API_KEY`) and exposes it to the app as env `GENERATOR_API_KEY`.

Create the Secret before installing, or update it to rotate the key:

```bash
read -rsp "OPENCODE_API_KEY: " OPENCODE_API_KEY; echo; export OPENCODE_API_KEY

kubectl -n ai create secret generic agent-pattern-mcp-opencode-api-key \
  --from-literal=OPENCODE_API_KEY="$OPENCODE_API_KEY" \
  --dry-run=client -o yaml | kubectl apply -f -

unset OPENCODE_API_KEY
```

The key may be shared with the prompt-aneal chart: point `opencodeApiKey.name` at the existing `prompt-aneal-opencode-api-key` Secret (`--set opencodeApiKey.name=prompt-aneal-opencode-api-key`) instead of creating a second copy.

## Install

From a checkout of this repository:

```bash
cd helm

helm install agpm . --namespace ai

kubectl -n ai rollout status deploy/agent-pattern-mcp
kubectl -n ai get pods -l app.kubernetes.io/instance=agpm -o wide
kubectl -n ai logs deploy/agent-pattern-mcp | grep -E "warmup complete|Uvicorn running|ERROR"
```

Expected log lines: `Retrieval warmup complete: 36 domain slugs indexed`, then `Uvicorn running on http://0.0.0.0:8050`.

The release name only affects labels (`app.kubernetes.io/instance`); object names are fixed by `fullnameOverride: agent-pattern-mcp`, so the Service DNS name is independent of the release name. Install only one release of this chart into namespace `ai`.

Lint / render without installing (namespace `ai` is required for both):

```bash
helm lint . --namespace ai
helm template agpm . --namespace ai
```

## Access from other pods

The Service is `ClusterIP` only and reachable from any pod in the cluster:

| Caller | MCP URL |
|---|---|
| Pod in namespace `ai` | `http://agent-pattern-mcp:8050/mcp` |
| Pod in any other namespace | `http://agent-pattern-mcp.ai.svc.cluster.local:8050/mcp` |

The MCP endpoint is streamable HTTP at `/mcp`. `GET /health` returns 404 by design; the probes use a TCP connect on port `8050` (the server binds the port only after startup warmup, so a successful connect means fully ready). An integration probe from a pod in namespace `ai`:

```bash
kubectl -n ai run curl-check --rm -i --restart=Never --image=curlimages/curl -- \
  curl -s -o /dev/null -w '%{http_code}\n' -X POST http://agent-pattern-mcp:8050/mcp \
    -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
    -d '{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"probe","version":"0.0.0"}},"id":1}'
```

Expect HTTP `200`; the response carries an `mcp-session-id` header.

Local access with port-forward:

```bash
kubectl -n ai port-forward svc/agent-pattern-mcp 8050:8050
```

The probe above does not call the LLM. To check the API key and the gateway as well, run the example client from the repository root against the port-forward (one LLM call, a few seconds):

```bash
AGENT_CLIENT_URL=http://localhost:8050/mcp uv run python examples/agent_client.py --tool analyze
```

## Configuration

All defaults are in [`values.yaml`](./values.yaml). The image bakes `config/config.json` whose settings are `{env:VAR:-default}` placeholders; the chart renders the non-secret settings into the ConfigMap `agent-pattern-mcp-config` (consumed by the Deployment via `envFrom`) and reads the API key from the pre-existing Secret as `GENERATOR_API_KEY`. Changing values and running `helm upgrade` updates the ConfigMap and rolls the pod (checksum annotation on the ConfigMap).

### Core values

| Value | Default | Purpose |
|---|---|---|
| `namespace` | `ai` | Required install namespace; the render fails for any other namespace. |
| `fullnameOverride` | `agent-pattern-mcp` | Fixed Deployment/Service/ConfigMap base name and in-cluster DNS. |
| `image.repository` | `docker.io/olkowa/agent-pattern-mcp` | Docker Hub repository. |
| `image.tag` | `1.2.1` | Published Docker Hub tag. |
| `image.pullPolicy` | `IfNotPresent` | Image pull policy. |
| `replicaCount` | `1` | Pods. Keep `1`: MCP sessions and the SQLite job store are pod-local. |
| `containerPort` | `8050` | Container port (`PORT`); must match the image's serving port. |
| `service.type` | `ClusterIP` | Fixed to `ClusterIP` (other values fail the render). |
| `service.port` | `8050` | Service port. |
| `service.sessionAffinity` | `ClientIP` | Pins each client IP to one pod when `replicaCount > 1`; `None` disables. |
| `service.sessionAffinityTimeoutSeconds` | `10800` | ClientIP affinity timeout. |
| `embedder.baseUrl` | `http://pattern-tei-embed:8080/v1` | TEI embedder base URL (OpenAI-compatible `/v1` route) from the `pattern-tei-infra` chart. |
| `embedder.batchSize` | `8` | `EMBEDDER_BATCH_SIZE`; use `4` on the CPU lane (see below). |
| `reranker.baseUrl` | `http://pattern-tei-rerank:8080` | TEI reranker base URL from the `pattern-tei-infra` chart. |
| `llm.provider` | `openai` | LiteLLM provider prefix (`GENERATOR_PROVIDER`). |
| `llm.model` | `openai/deepseek-v4.1-flash` | DeepSeek V4.1 Flash model string (`GENERATOR_MODEL`). |
| `llm.baseUrl` | `https://opencode.ai/inference/go/v1` | OpenCode Go gateway base URL (`GENERATOR_BASE_URL`). |
| `llm.sessionId` | `agent-pattern-mcp` | Sent as the `x-opencode-session` header (`OPENAI_CUSTOM_HEADERS`); required by the gateway. |
| `opencodeApiKey.name` / `.key` | `agent-pattern-mcp-opencode-api-key` / `OPENCODE_API_KEY` | Pre-existing Secret and key for `GENERATOR_API_KEY`. |
| `resources` | requests `100m`/`512Mi`, limits `1`/`1Gi` | Pod resources. |
| `podSecurityContext` / `securityContext` | uid/gid `1000`, non-root, all caps dropped | Matches image user `mcpuser` (1000:1000). |

### LLM settings

The chart defaults configure the generator for OpenCode Go's **DeepSeek V4.1 Flash** model:

- `llm.provider: openai` — LiteLLM OpenAI-compatible provider prefix (`GENERATOR_PROVIDER`)
- `llm.model: openai/deepseek-v4.1-flash` — model string (`GENERATOR_MODEL`)
- `llm.baseUrl: https://opencode.ai/inference/go/v1` — OpenCode Go gateway (`GENERATOR_BASE_URL`)
- `llm.sessionId: agent-pattern-mcp` — value of the `x-opencode-session` header, which the gateway requires. agent-pattern-mcp has no session setting of its own (`GENERATOR_SESSION_ID` is ignored), so the chart renders the header into `OPENAI_CUSTOM_HEADERS`, an environment variable of the OpenAI SDK that LiteLLM uses for the `openai` provider. Set it to `""` for providers that do not need the header; the variable is then omitted.
- `llm.temperature`, `llm.topP`, `llm.topK` — sampling settings (`GENERATOR_TEMPERATURE`, `GENERATOR_TOP_P`, `GENERATOR_TOP_K`), all sent to the provider
- `llm.stream: false` — `GENERATOR_STREAM`

The repository's Docker Compose stacks use MiniMax-M2.7 instead. To run the same generator here, store the MiniMax key in a Secret and switch the provider together with the lean wire schema, which works around malformed JSON from that model:

```bash
helm upgrade agpm . --namespace ai --reset-then-reuse-values \
  --set llm.provider=minimax \
  --set llm.model=minimax/MiniMax-M2.7 \
  --set llm.baseUrl=https://api.minimax.io/v1 \
  --set llm.sessionId="" \
  --set retrieval.useLeanWireSchema=true \
  --set opencodeApiKey.name=<secret-name> \
  --set opencodeApiKey.key=<key-in-secret>
```

### TEI settings

- `embedder.baseUrl: http://pattern-tei-embed:8080/v1` — Service `pattern-tei-embed` (port `8080`) of the `pattern-tei-infra` chart, the OpenAI-compatible `/v1` embeddings route.
- `reranker.baseUrl: http://pattern-tei-rerank:8080` — Service `pattern-tei-rerank` (port `8080`) of the `pattern-tei-infra` chart.
- `reranker.maxBatchSize: "48"` matches the reranker's `MAX_CLIENT_BATCH_SIZE`; `reranker.rerankTopN: "10"` is `RETRIEVAL_RERANK_TOP_N`.
- **CPU lane**: if the `pattern-tei-infra` chart runs `lane: cpu`, set `embedder.batchSize=4` (`--set embedder.batchSize=4` or a values file); the CPU embedder caps client batches at 4. The GPU lane default is `8`.

### Other app tuning and storage

`app.*`, `retrieval.*`, `reasoning.*` and `tasks.*` map 1:1 to the env vars consumed by the baked `config.json` (the exact mapping is in `templates/configmap.yaml`). Defaults follow the production systemd Compose stack, e.g. `reasoning.enabled: "false"`, `retrieval.minFusionScore: "0.015"`, `app.pipelineTimeoutSeconds: "1200"`; the one exception is `retrieval.useLeanWireSchema` (see [LLM settings](#llm-settings)).

The Deployment mounts an `emptyDir` at `app.embeddingCache` (`/var/cache/agent-pattern-mcp/embedding-index`) for the dense retrieval index snapshot. It survives container restarts within a pod and is rebuilt from `pattern-tei-embed` when the pod is replaced (about 1 s cold warmup measured on the GPU lane).

Probes are TCP connects on port `http` (`8050`): startup allows up to 600 s (60 × 10 s), readiness 10 s period, liveness 30 s period. `GET /health` is 404 by design; the port only opens after warmup.

## Update

```bash
helm upgrade agpm . --namespace ai --reset-then-reuse-values
kubectl -n ai rollout status deploy/agent-pattern-mcp
```

`--reset-then-reuse-values` applies the chart defaults, reuses the previous release's overrides, and merges any `--set`/`-f` overrides from this command. No API key is passed through Helm. The rolling update (`maxSurge: 1`, `maxUnavailable: 0`) interrupts in-flight MCP sessions and design jobs; the new pod starts with a fresh embedding-index `emptyDir` and re-embeds the pattern corpus once from `pattern-tei-embed`.

### Rotate the API key

```bash
read -rsp "new OPENCODE_API_KEY: " OPENCODE_API_KEY; echo; export OPENCODE_API_KEY

kubectl -n ai create secret generic agent-pattern-mcp-opencode-api-key \
  --from-literal=OPENCODE_API_KEY="$OPENCODE_API_KEY" --dry-run=client -o yaml | kubectl apply -f -
unset OPENCODE_API_KEY

# Secret env vars load only at container start, so restart the pod
kubectl -n ai rollout restart deploy/agent-pattern-mcp
kubectl -n ai rollout status deploy/agent-pattern-mcp
```

### Change image tag or model

```bash
helm upgrade agpm . --namespace ai --reset-then-reuse-values --set image.tag=1.3.0
# or edit llm.* in values.yaml and run helm upgrade
```

## Troubleshooting

- **Pod `CrashLoopBackOff`, log shows `ERR_011 ... Connection error` at startup** — `pattern-tei-embed` is not reachable. Install the `pattern-tei-infra` chart into namespace `ai` first and wait for its Deployments, then check `kubectl -n ai get svc pattern-tei-embed pattern-tei-rerank`. The server fails fast by design and is restarted until TEI answers.
- **Pod `CreateContainerConfigError`** — the API key Secret is missing. Create it (see "API key Secret") or point `opencodeApiKey.name` at an existing Secret.
- **Tool calls fail with `ERR_009 ... Invalid credential`** — the generator API key is invalid or expired; verify the `opencodeApiKey` Secret and `llm.baseUrl`. The pod is Ready regardless: the key is first used by a tool call, not at startup.
- **Tool calls fail with `ERR_009 ... Request is missing x-opencode-session`** — `llm.sessionId` is empty while `llm.baseUrl` points at the OpenCode Go gateway.
- **Pod stays `NotReady`** — startup warmup is still running (up to the 600 s startup probe budget on a slow CPU lane host); check `kubectl -n ai logs deploy/agent-pattern-mcp`.
- **Second release clashes** — object names are fixed (`fullnameOverride`); only one release of this chart per namespace.
- **Session errors (`Session not found`)** — (re)initialize the MCP session; with more than one replica, keep `service.sessionAffinity: ClientIP` so a client stays on its pod.

## Delete

```bash
helm uninstall agpm --namespace ai

# Helm does not own the external Secret; delete it explicitly if no longer needed
kubectl -n ai delete secret agent-pattern-mcp-opencode-api-key --ignore-not-found

# Verify
helm list -n ai
kubectl -n ai get deploy,svc,configmap,pods 2>/dev/null | grep agent-pattern-mcp || true
```

## Chart files

```text
helm/
├── Chart.yaml
├── README.md
├── values.yaml
├── .helmignore
└── templates/
    ├── _helpers.tpl
    ├── configmap.yaml
    ├── deployment.yaml
    ├── service.yaml
    └── NOTES.txt
```
