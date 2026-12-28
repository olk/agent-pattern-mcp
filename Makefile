# =============================================================================
# Makefile for agent-pattern-mcp
# =============================================================================
# Build automation targets for MCP server implementation
# Uses uv for dependency management
#
# Docker files: Dockerfile, docker/docker-compose.yml
# =============================================================================

.PHONY: help install install-mcps \
	check-lint check-static-typing check-deadcode check-depcheck check-all \
	test-unit test-oracles test-mutations regen-mutmut-baseline \
	verify-fizz verify-fizz-simulation verify-fizz-garden regen-fizz-traces \
	verify-ledger verify-cross-consistency verify-patterns verify-all \
	client-analyze client-design docker-build docker-build-tei \
	docker-build-tei-embed-gpu docker-build-tei-embed-cpu \
	docker-build-tei-rerank-gpu docker-build-tei-rerank-cpu \
	docker-build-tei-cpu docker-build-all docker-publish docker-publish-all \
	docker-up docker-up-gpu docker-up-cpu docker-down docker-logs docker-logs-follow \
	docker-rm clean benchmark-selfcheck benchmark-offline benchmark-live benchmark-analyze \
	benchmark-e2e benchmark-draft benchmark-compare benchmark-sidecars-up benchmark-sidecars-up-cpu

COMPOSE := docker compose -f docker/docker-compose.yml
UV ?= uv

DOCKER_IMAGE    := agent-pattern-mcp
DOCKER_TAG      := $(shell grep -m 1 '^version' pyproject.toml | sed -E 's/.*"([^"]+)".*/\1/')
DOCKER_HUB_REPO := olkowa/agent-pattern-mcp
GHCR_REPO       := ghcr.io/olk/agent-pattern-mcp

# Local TEI image names: the lane is part of the NAME, never the tag. The -gpu
# pair (CUDA) and the -cpu pair both carry :$(DOCKER_TAG) and :latest;
# the compose files default to :latest. Both pairs are published as
# olkowa/pattern-tei-*, under the same $(DOCKER_TAG) as the server, from the
# shared pattern-tei-infra repo.
TEI_EMBED_IMAGE      := agent-pattern-tei-embed-gpu
TEI_RERANK_IMAGE     := agent-pattern-tei-rerank-gpu
TEI_EMBED_IMAGE_CPU  := agent-pattern-tei-embed-cpu
TEI_RERANK_IMAGE_CPU := agent-pattern-tei-rerank-cpu
# Shared registries: the TEI sidecars serve the same models for every pattern
# server, so all repos publish the -gpu pair under the same Hub/GHCR names.
TEI_EMBED_HUB_REPO   := olkowa/pattern-tei-embed-gpu
TEI_EMBED_GHCR_REPO  := ghcr.io/olk/pattern-tei-embed-gpu
TEI_RERANK_HUB_REPO  := olkowa/pattern-tei-rerank-gpu
TEI_RERANK_GHCR_REPO := ghcr.io/olk/pattern-tei-rerank-gpu

EMBED_MODEL_REPO   ?= Qwen/Qwen3-Embedding-0.6B
EMBED_POOLING      ?= last-token
EMBED_DTYPE        ?= float32
EMBED_TEI_BASE     ?= ghcr.io/huggingface/text-embeddings-inference:cuda-1.9
EMBED_TEI_BASE_CPU ?= ghcr.io/huggingface/text-embeddings-inference:cpu-1.9
CUDA_COMPUTE_CAP   ?= 61   # minimum arch served by the -gpu pair (sm >= 61 via PTX JIT)

# HF Hub token for authenticated model downloads (higher rate limits, gated repos).
# File holds the raw token only, no key=value. Empty/missing file = anonymous
# download (fine for the pinned public repos, just the huggingface_hub warning).
# Every HF-fetching Dockerfile (tei-embed, tei-rerank) reads it via
# `RUN --mount=type=secret,id=hf_token`; the secret is mounted per-RUN, never baked
# into a layer.
comma := ,
HF_TOKEN_FILE ?= $(HOME)/.cache/hf_token
# Resolve to --secret when the file exists and is non-empty. A missing default
# is fine (anonymous download); but an explicitly-set missing path is a typo,
# so fail instead of silently going anonymous. Recursive (=, not :=) so the
# error fires only when a docker-build recipe expands HF_SECRET_ARG.
HF_SECRET_ARG = $(if $(shell test -s "$(HF_TOKEN_FILE)" && echo yes),--secret id=hf_token$(comma)src=$(HF_TOKEN_FILE),$(if $(filter-out file,$(origin HF_TOKEN_FILE)),$(error HF_TOKEN_FILE="$(HF_TOKEN_FILE)" is missing or empty)))

.DEFAULT_GOAL := help

help: ## Show this help
	@awk 'BEGIN {FS = ":.*##"; printf "\nUsage:\n  make \033[36m<target>\033[0m\n"} /^[a-zA-Z_-]+:.*?##/ { printf "  \033[36m%-25s\033[0m %s\n", $$1, $$2 } /^##@/ { printf "\n\033[1m%s\033[0m\n", substr($$0, 5) } ' $(MAKEFILE_LIST)

install: ## Sync dependencies into .venv (dev group included by default)
	$(UV) sync

install-mcps: ## Install reasoning MCP servers globally (local dev; Docker embeds them at build time)
	npm install -g server-shannon-thinking@0.1.1 @mettamatt/code-reasoning@0.8.1

##@ Quality
check-lint: ## Run ruff check
	$(UV) run ruff check .

# mypy strict check on src/. --strict is redundant with [tool.mypy] strict=true —
# kept explicit so the gate survives future config edits.
check-static-typing: install ## Run mypy --strict static type check on src/
	$(UV) run mypy --strict

# Decorators that register callables with a framework (llama-index Workflow,
# pydantic validation, FastMCP resources/prompts): the decorated symbol is
# live even without a static call site. Keep in sync with whitelist.py.
VULTURE_IGNORE_DECORATORS := "@step,@field_validator,@model_validator,@*.resource,@*.prompt"

check-deadcode: ## Run vulture dead-code scan on src/ and examples/
	$(UV) run vulture src examples whitelist.py --min-confidence 80 \
		--ignore-decorators $(VULTURE_IGNORE_DECORATORS)

check-depcheck: ## Run deptry dependency-hygiene scan
	$(UV) run deptry .

# Side-effect-free gate aggregator — auto-fix/format targets must never join:
# a gate must not mutate the working tree. Run `uv run ruff check --fix .` /
# `uv run ruff format .` directly when wanted.
# Steps echo a banner and run strictly sequentially, fail-fast by cost.
check-all: ## Run every check-* gate (CI entry point)
	@echo "==> [1/4] check-lint";          $(MAKE) --no-print-directory check-lint
	@echo "==> [2/4] check-static-typing"; $(MAKE) --no-print-directory check-static-typing
	@echo "==> [3/4] check-deadcode";      $(MAKE) --no-print-directory check-deadcode
	@echo "==> [4/4] check-depcheck";      $(MAKE) --no-print-directory check-depcheck

##@ Tests
# Coverage flags are an agent-pattern-mcp local-dev requirement (review
# amendment D1): the [tool.coverage] fail_under=85 ratchet must stay enforceable
# from the developer entry point, not only from CI's direct pytest invocation.
test-unit: install ## Run unit tests with coverage (tests/unit/)
	$(UV) run pytest tests/unit/ -v --cov=src --cov-branch --cov-report=term-missing

test-oracles: install ## Run executable oracles (tests/verification/): L1 canary, L2 PBT oracles, trace replay
	$(UV) run pytest tests/verification/ -v

# Hypothesis isolation: the gate re-runs the same tests under many executors;
# a per-run database keeps the shared repo database free of foreign executors.
#
# mutmut is version-pinned (mutmut==3.7.*) in lockstep with the source-string
# guards in verify/mutmut/mutmut_compat.py (TCB discipline): the shim fails
# loudly when the guarded upstream code changes, so a version bump must update
# the shim and this pin in the same change.
#
# Pytest tmp isolation: every pytest process under this gate pins its own
# per-PID --basetemp under MUTMUT_PYTEST_TMP (consumed by
# verify/mutmut/mutmut_compat.py's pytest_configure; same EXIT-trap lifecycle
# as HYPO_DIR) so parallel children never race the shared tmp root.
#
# Enforcement: `mutmut run` exits 0 even with survivors, so the gate only
# means something because of the final step — scripts/mutmut_baseline.py
# distills mutants/ (gitignored scratch) into verify/mutmut-baseline.json and
# FAILS on a survivor/kill-ratio regression against the committed baseline
# (ratchet: refresh deliberately via `make regen-mutmut-baseline`).
MUTMUT_PIN := 'mutmut==3.7.*'
test-mutations: ## L3: mutmut over the Tier A scope + gardens (manual/nightly; ephemeral install via uv)
	@bash -o pipefail -c '\
	HYPO_DIR=$$(mktemp -d); \
	export HYPOTHESIS_STORAGE_DIRECTORY="$$HYPO_DIR"; \
	export MUTMUT_PYTEST_TMP="$$HYPO_DIR/pytest-tmp"; \
	mkdir -p "$$MUTMUT_PYTEST_TMP"; \
	trap '"'"'rm -rf "$$HYPO_DIR"'"'"' EXIT; \
	$(UV) run --with $(MUTMUT_PIN) python -c "import verify.mutmut.mutmut_compat as compat; compat.apply(); from mutmut.__main__ import cli; raise SystemExit(cli())" run || exit 1; \
	$(UV) run --with $(MUTMUT_PIN) mutmut results || exit 1; \
	$(UV) run python scripts/mutmut_baseline.py --gate'

# Deliberate baseline refresh: records the CURRENT mutation run as the new
# ratchet floor. Only run after inspecting the survivor list — a new survivor
# is either a test-suite gap to fix or a documented equivalent
# (verify/mutmut-equivalents.md) to acknowledge.
regen-mutmut-baseline: ## L3: rewrite verify/mutmut-baseline.json from the last test-mutations run
	$(UV) run python scripts/mutmut_baseline.py --write verify/mutmut-baseline.json

# fizz v0.5.3 exits 0 even on invariant failure (only panics exit non-zero),
# so `|| exit 1` alone is a vacuous gate — every run must also print the
# PASSED line. Both conditions are checked per spec.
#
# Isolation: each spec runs through scripts/fizz-check.sh, which copies the
# spec directory into a private temp dir (compiled .json ASTs and out/ graphs
# are written there and discarded), so concurrent gate runs can never clobber
# each other's compiled artifacts and an aborted run can never leave stale
# state behind.
FIZZ ?= fizz
FIZZ_CHECK := scripts/fizz-check.sh
SPEC_DIR := verify/fizz

verify-fizz: ## L4: exhaustive FizzBee model checks over verify/fizz/
	@if ! command -v $(FIZZ) >/dev/null 2>&1; then \
		echo "fizz binary not found: brew install fizzbee, or set FIZZ=scripts/fizz-docker.sh"; exit 1; \
	fi
	@set -e; for spec in $(SPEC_DIR)/*.fizz; do \
		echo ">> $$(date +%H:%M:%S) exhaustive check: $$spec"; \
		FIZZ_BIN=$(FIZZ) $(FIZZ_CHECK) "$$spec" exhaustive; \
	done; \
	echo "verify-fizz: all specs green (exhaustive, bounds per fizz.yaml)"

verify-fizz-simulation: ## L4: seeded parallel FizzBee simulation (nightly relief valve)
	@if ! command -v $(FIZZ) >/dev/null 2>&1; then \
		echo "fizz binary not found: brew install fizzbee, or set FIZZ=scripts/fizz-docker.sh"; exit 1; \
	fi
	@set -e; seed=$$(date +%s); workers=$$(nproc); \
	echo ">> seeded simulation seed=$$seed workers=$$workers"; \
	for spec in $(SPEC_DIR)/*.fizz; do \
		echo ">> $$(date +%H:%M:%S) simulation: $$spec"; \
		FIZZ_BIN=$(FIZZ) $(FIZZ_CHECK) "$$spec" simulation -x --seed $$seed --parallel $$workers; \
	done

# Mechanical revalidation of the .fizz spec garden (verify/fizz/garden.toml
# <-> the README garden table): every FG-* mutation is applied to a hermetic
# temp copy and must produce its documented outcome — an expect-fail mutant
# that survives is a vacuous assertion, a budget-stopped run is inconclusive
# (both fail the gate). Mutations never touch the working tree. The
# toolchain-free subset (consistency, AGENTS.md assertion coverage, anchor
# health, classifier) rides every `make test-oracles` pass via
# tests/verification/test_fizz_garden.py.
verify-fizz-garden: ## L3/L4: re-run the FG-* spec garden against the fizz toolchain
	@if ! command -v $(FIZZ) >/dev/null 2>&1; then \
		echo "fizz binary not found: brew install fizzbee, or set FIZZ=scripts/fizz-docker.sh"; exit 1; \
	fi
	@$(UV) run python scripts/fizz_garden.py --specs $(SPEC_DIR) --fizz-bin $(FIZZ)

# Specs covered by the L4 conformance corpus (tests/verification/fizz_corpus/).
# A spec change must regenerate its corpus in the same PR; the conformance
# tests fail on a stale corpus (edge-coverage assertion) rather than silently
# replaying an outdated graph.
CONFORMANCE_SPECS := jobs_protocol tei_fallback retrieval_fusion

regen-fizz-traces: ## L4: regenerate the conformance corpora (requires the fizz toolchain)
	@if ! command -v $(FIZZ) >/dev/null 2>&1; then \
		echo "fizz binary not found: brew install fizzbee, or set FIZZ=scripts/fizz-docker.sh"; exit 1; \
	fi
	@set -e; for spec in $(CONFORMANCE_SPECS); do \
		echo ">> extracting state graph: $$spec"; \
		$(UV) run python scripts/fizz_traces.py $(SPEC_DIR)/$$spec.fizz \
			--out tests/verification/fizz_corpus/$$spec.json --fizz-bin $(FIZZ); \
	done; \
	echo "regen-fizz-traces: corpora up to date"

verify-ledger: ## L8: property-ID ledger consistency (verify/fizz/README.md <-> artifacts)
	@$(UV) run python scripts/verify_ledger.py

# Advisory NL-Doc cross-consistency gate (mechanical subset; the LLM
# comparison activates via AGENT_CONSISTENCY_MODEL, checker identity pinned
# per run — E3). Findings are leads to triage, not failures.
verify-cross-consistency: ## L8: NL-Doc/docstring consistency over the decision modules (advisory)
	@$(UV) run python scripts/cross_consistency.py

# ajv-cli is an npm toolchain (not uv-managed): needs `npm install -g ajv-cli`.
verify-patterns: ## Verify pattern/*.json against docs/pattern-schema.json via ajv-cli
	bash scripts/verify-patterns.sh

# Nightly aggregator over the formal/audit verify-* targets. verify-fizz /
# verify-fizz-simulation / verify-fizz-garden self-skip when their toolchain
# is missing — safe on toolchain-less boxes. test-oracles is a test-*, not a
# verify-*.
verify-all: ## Run every verify-* target (nightly entry point)
	@echo "==> [1/5] verify-fizz";              $(MAKE) --no-print-directory verify-fizz
	@echo "==> [2/5] verify-fizz-simulation";   $(MAKE) --no-print-directory verify-fizz-simulation
	@echo "==> [3/5] verify-fizz-garden";       $(MAKE) --no-print-directory verify-fizz-garden
	@echo "==> [4/5] verify-ledger";            $(MAKE) --no-print-directory verify-ledger
	@echo "==> [5/5] verify-cross-consistency"; $(MAKE) --no-print-directory verify-cross-consistency
	@echo "==> [6/6] verify-patterns";          $(MAKE) --no-print-directory verify-patterns

# Fast-path aggregator: unit + oracles only. test-mutations is deliberately
# outside — mutmut is a manual/nightly gate (ephemeral toolchain, long runtime).
test-all: ## Run the fast test gates (PR-time; test-mutations is nightly-only)
	@echo "==> [1/2] test-unit";    $(MAKE) --no-print-directory test-unit
	@echo "==> [2/2] test-oracles"; $(MAKE) --no-print-directory test-oracles

##@ Demo
client-analyze: ## Run the analyze_agent_system MCP client demo (synchronous)
	@AGENT_CLIENT_URL=http://localhost:8821/mcp uv run python examples/agent_client.py --tool analyze

client-design: ## Run the design_agent_system MCP client demo (synchronous, long-running)
	@AGENT_CLIENT_URL=http://localhost:8821/mcp uv run python examples/agent_client.py --tool design

client-async: ## Run the async job trio demo (submit_agent_design_job + get_agent_design_status + cancel_agent_design)
	@AGENT_CLIENT_URL=http://localhost:8821/mcp uv run python examples/agent_client_async.py

##@ Docker
docker-build: ## Build MCP server Docker image with dev dependencies
	docker build --target production -f Dockerfile -t $(DOCKER_IMAGE):$(DOCKER_TAG) .
	docker build --target production -f Dockerfile -t $(DOCKER_IMAGE):latest .

docker-build-tei-embed-gpu: ## Build the GPU TEI embed sidecar image (agent-pattern-tei-embed-gpu)
	docker build -f docker/Dockerfile.tei-embed-gpu $(HF_SECRET_ARG) \
		--build-arg EMBED_MODEL_REPO=$(EMBED_MODEL_REPO) \
		--build-arg EMBED_POOLING=$(EMBED_POOLING) \
		--build-arg EMBED_DTYPE=$(EMBED_DTYPE) \
		--build-arg TEI_BASE_IMAGE=$(EMBED_TEI_BASE) \
		--build-arg CUDA_COMPUTE_CAP=$(CUDA_COMPUTE_CAP) \
		-t $(TEI_EMBED_IMAGE):$(DOCKER_TAG) -t $(TEI_EMBED_IMAGE):latest .

docker-build-tei-embed-cpu: ## Build the CPU TEI embed sidecar image (agent-pattern-tei-embed-cpu; same model repo, shared cache)
	docker build -f docker/Dockerfile.tei-embed-cpu $(HF_SECRET_ARG) \
		--build-arg EMBED_MODEL_REPO=$(EMBED_MODEL_REPO) \
		--build-arg EMBED_POOLING=$(EMBED_POOLING) \
		--build-arg EMBED_DTYPE=$(EMBED_DTYPE) \
		--build-arg TEI_BASE_IMAGE=$(EMBED_TEI_BASE_CPU) \
		-t $(TEI_EMBED_IMAGE_CPU):$(DOCKER_TAG) -t $(TEI_EMBED_IMAGE_CPU):latest .

docker-build-tei-rerank-gpu: ## Build the GPU TEI rerank sidecar image (agent-pattern-tei-rerank-gpu)
	docker build -f docker/Dockerfile.tei-rerank-gpu $(HF_SECRET_ARG) \
		--build-arg TEI_BASE_IMAGE=$(EMBED_TEI_BASE) \
		--build-arg CUDA_COMPUTE_CAP=$(CUDA_COMPUTE_CAP) \
		-t $(TEI_RERANK_IMAGE):$(DOCKER_TAG) -t $(TEI_RERANK_IMAGE):latest .

docker-build-tei-rerank-cpu: ## Build the CPU TEI rerank sidecar image (agent-pattern-tei-rerank-cpu)
	docker build -f docker/Dockerfile.tei-rerank-cpu $(HF_SECRET_ARG) \
		--build-arg TEI_BASE_IMAGE=$(EMBED_TEI_BASE_CPU) \
		-t $(TEI_RERANK_IMAGE_CPU):$(DOCKER_TAG) -t $(TEI_RERANK_IMAGE_CPU):latest .

docker-build-tei: docker-build-tei-embed-gpu docker-build-tei-rerank-gpu ## Build both TEI sidecar images (CUDA pair, the default)

docker-build-tei-cpu: docker-build-tei-embed-cpu docker-build-tei-rerank-cpu ## Build both CPU TEI sidecar images (agent-pattern-tei-embed-cpu, agent-pattern-tei-rerank-cpu)

docker-build-all: docker-build docker-build-tei docker-build-tei-cpu ## Build every image: server, GPU TEI pair, CPU TEI pair

# Tag and push a local image to both Docker Hub and GHCR.
# Args: local_image hub_repo ghcr_repo
# Usage: $(call publish-image,$(DOCKER_IMAGE),$(DOCKER_HUB_REPO),$(GHCR_REPO))
publish-image = \
	docker tag $(1):$(DOCKER_TAG) $(2):$(DOCKER_TAG) && \
	docker tag $(1):latest $(2):latest && \
	docker tag $(1):$(DOCKER_TAG) $(3):$(DOCKER_TAG) && \
	docker tag $(1):latest $(3):latest && \
	docker push $(2):$(DOCKER_TAG) && \
	docker push $(2):latest && \
	docker push $(3):$(DOCKER_TAG) && \
	docker push $(3):latest

docker-publish: docker-build ## Push MCP server image to Docker Hub + GHCR + git tag v$(DOCKER_TAG)
	@if [ -n "$$(git status --porcelain)" ]; then \
		echo "ERROR: uncommitted changes - commit before publishing:"; \
		git status --short; exit 1; \
	fi
	docker login -u olkowa
	docker login ghcr.io -u olk
	$(call publish-image,$(DOCKER_IMAGE),$(DOCKER_HUB_REPO),$(GHCR_REPO))
	@echo "MCP image published. Logging out of ghcr.io."
	docker logout ghcr.io
	@if git rev-parse -q --verify "refs/tags/v$(DOCKER_TAG)" >/dev/null; then \
		echo "git tag v$(DOCKER_TAG) already exists - skipping creation"; \
	else \
		echo "Creating annotated git tag v$(DOCKER_TAG)"; \
		git tag -a "v$(DOCKER_TAG)" -m "Release v$(DOCKER_TAG)"; \
	fi
	git push origin "v$(DOCKER_TAG)"
	mcp-publisher validate server.json
	mcp-publisher login github
	mcp-publisher publish

docker-publish-all: docker-publish ## Build and push the MCP server image (TEI tags ship from pattern-tei-infra)

docker-up-gpu: ## Start the dev stack on the GPU pair (images: docker/.env, or make docker-build-all)
	$(COMPOSE) up -d --build

docker-up: docker-up-gpu ## Start the dev stack (GPU lane; alias of docker-up-gpu)

docker-up-cpu: ## Start the dev stack on the CPU pair (-cpu images, no GPU needed)
	$(COMPOSE) -f docker/docker-compose.cpu.yml up -d --build

docker-down: ## Stop services with docker compose
	$(COMPOSE) down

docker-logs: ## Show docker compose logs (one-time)
	$(COMPOSE) logs agent-pattern-mcp

docker-logs-follow: ## Show and follow docker compose logs
	$(COMPOSE) logs -f

docker-rm: ## Remove Docker image
	docker rmi $(DOCKER_IMAGE):$(DOCKER_TAG)

##@ Benchmark (Stage-0 selection instrument)
# The harness lives in tests/benchmark/harness/ (no pytest collection) and never edits src/.
# Provider defaults: DeepSeek V4.1 Flash via its OpenAI-compatible endpoint (key from
# DEEPSEEK_API_KEY in the environment). MiniMax M2.7 produced malformed-JSON generation faults
# on the fat AgentSystemDesignResponse during live Stage-0 arms (2026-09-27), inflating exactly
# the llm.* stage times this instrument measures. Any GENERATOR_* value already in the
# environment wins; CONFIG_PATH pins the repo config (live wiring reads it exactly like
# src/server.py does). docker/docker-compose.yml still wires the dev stack to MiniMax — align
# it separately if desired.
#
# Reasoning servers: the config defaults resolve via REASONING_*_CMD, which point at the
# Docker-embedded entry points that do not exist on a workstation, so the benchmark-live recipe
# points them at the globally installed npm packages when present (make install-mcps). Without
# them the pipeline degrades per call (visible as reasoning_health in the run manifest).
# Discovery runs inside the recipe's shell, so no other make invocation pays for `npm root -g`.

# Bench ports are overridable so a workstation where another stack already
# publishes 18081/18082 (e.g. the architecture-pattern-mcp dev stack) can run
# the bench sidecars elsewhere: make benchmark-sidecars-up BENCH_EMBED_PORT=28081
# BENCH_RERANK_PORT=28082 — compose publishes there and the benchmark recipes
# aim there. Defaults are unchanged.
BENCH_EMBED_PORT   ?= 18081
BENCH_RERANK_PORT  ?= 18082
BENCH_EMBED_URL    ?= http://127.0.0.1:$(BENCH_EMBED_PORT)/v1
BENCH_RERANK_URL   ?= http://127.0.0.1:$(BENCH_RERANK_PORT)
BENCH_COMPOSE      := docker compose -f docker/docker-compose.yml -f docker/docker-compose.benchmark.yml
# Shared run knobs: SPLIT (all|train|holdout), REPEAT, LOG_LEVEL, FAIL_FAST,
# NO_WARMUP. The harness records every scenario failure and continues by
# default — one provider fault must not burn a live arm; FAIL_FAST=1 restores
# abort-on-first-failure (aborted.json, and compare then refuses the run).
BENCH_COMMON_ARGS   := $(if $(SPLIT),--split $(SPLIT),) $(if $(LOG_LEVEL),--log-level $(LOG_LEVEL),) \
	$(if $(FAIL_FAST),--fail-fast,)
BENCH_RUN_ARGS      := $(if $(OUTPUT_ROOT),--output-root $(OUTPUT_ROOT),) \
	$(if $(OUT),--out $(OUT),) $(if $(FORCE),--force,)
# `benchmark-analyze` reuses the live env bootstrap with the mode swapped.
BENCH_MODE          ?= live

benchmark-selfcheck: ## Run benchmark harness self-checks
	$(UV) run python -m tests.benchmark.harness.selfcheck

benchmark-offline: ## Offline scripted benchmark (LIMIT=n scenarios, FLIP=1 decoy arm, SPLIT=holdout)
	$(UV) run python -m tests.benchmark.harness.main run --mode offline \
		$(if $(LIMIT),--limit $(LIMIT)) $(if $(FLIP),--flip) $(if $(REPEAT),--repeat $(REPEAT),) \
		$(BENCH_COMMON_ARGS)

benchmark-live: ## Live in-process benchmark (LIMIT=n; sidecars up + MINIMAXAI_API_KEY; GENERATOR_PROVIDER=deepseek to switch; OUT=dir FORCE=1)
	@sh -c 'root=$$(npm root -g 2>/dev/null); \
		if [ -n "$$root" ] && [ -f "$$root/server-shannon-thinking/dist/index.js" ]; then \
			export REASONING_SHANNONTHINKING_CMD="[\"node\", \"$$root/server-shannon-thinking/dist/index.js\"]"; \
		fi; \
		if [ -n "$$root" ] && [ -f "$$root/@mettamatt/code-reasoning/dist/index.js" ]; then \
			export REASONING_CODE_REASONING_CMD="[\"node\", \"$$root/@mettamatt/code-reasoning/dist/index.js\"]"; \
		fi; \
		export CONFIG_PATH="$(CURDIR)/config/config.json"; \
		export GENERATOR_PROVIDER="$${GENERATOR_PROVIDER:-minimax}"; \
		case "$$GENERATOR_PROVIDER" in \
		minimax) export GENERATOR_MODEL="$${GENERATOR_MODEL:-minimax/MiniMax-M2.7}"; \
			export GENERATOR_BASE_URL="$${GENERATOR_BASE_URL:-https://api.minimax.io/v1}"; \
			export GENERATOR_API_KEY="$${GENERATOR_API_KEY:-$${MINIMAXAI_API_KEY:-}}"; \
			export RETRIEVAL_USE_LEAN_WIRE_SCHEMA="$${RETRIEVAL_USE_LEAN_WIRE_SCHEMA:-true}";; \
		deepseek) export GENERATOR_MODEL="$${GENERATOR_MODEL:-deepseek-flash}"; \
			export GENERATOR_BASE_URL="$${GENERATOR_BASE_URL:-https://api.deepseek.com/v1}"; \
			export GENERATOR_API_KEY="$${GENERATOR_API_KEY:-$${DEEPSEEK_API_KEY:-}}";; \
		esac; \
		export EMBEDDER_BASE_URL="$(BENCH_EMBED_URL)"; \
		export EMBEDDER_API_KEY="$${EMBEDDER_API_KEY:-tei-noauth}"; \
		export RERANKER_BASE_URL="$(BENCH_RERANK_URL)"; \
		exec $(UV) run python -m tests.benchmark.harness.main run --mode $(BENCH_MODE) \
			$(if $(LIMIT),--limit $(LIMIT),) $(if $(REPEAT),--repeat $(REPEAT),) $(if $(NO_WARMUP),--no-warmup,) \
			$(BENCH_COMMON_ARGS) $(BENCH_RUN_ARGS)'

benchmark-analyze: BENCH_MODE := analyze
benchmark-analyze: benchmark-live ## Analyze-only live arm (same env as benchmark-live; LIMIT=n SPLIT=holdout OUT=dir)

benchmark-draft: ## Draft new scenarios from run evidence (RUN_DIR=<dir> [RUN_DIR2=…])
	$(UV) run python -m tests.benchmark.harness.main draft --run-dir $(RUN_DIR) \
		$(if $(RUN_DIR2),--run-dir $(RUN_DIR2)) $(if $(RUN_DIR3),--run-dir $(RUN_DIR3))

benchmark-e2e: ## Wire-mode benchmark via MCP client (CALL_TIMEOUT=s, MCP_URL=, SPLIT=holdout)
	$(UV) run python -m tests.benchmark.harness.main run --mode e2e $(if $(LIMIT),--limit $(LIMIT)) \
		$(if $(CALL_TIMEOUT),--call-timeout $(CALL_TIMEOUT)) $(if $(MCP_URL),--mcp-url $(MCP_URL)) \
		$(if $(REPEAT),--repeat $(REPEAT),) $(BENCH_COMMON_ARGS)

benchmark-compare: ## A/B compare two runs (A=<dir> B=<dir> [ALLOW_MISMATCH=1])
	$(UV) run python -m tests.benchmark.harness.main compare $(A) $(B) \
		$(if $(ALLOW_MISMATCH),--allow-mismatch)

benchmark-sidecars-up: ## Publish the TEI sidecars on loopback (additive compose override)
	$(BENCH_COMPOSE) up -d pattern-tei-embed pattern-tei-rerank

benchmark-sidecars-up-cpu: ## Publish the CPU TEI sidecars on loopback (no GPU needed)
	$(BENCH_COMPOSE) -f docker/docker-compose.cpu.yml up -d pattern-tei-embed pattern-tei-rerank

##@ Maintenance
clean: ## Remove caches and build artifacts
	rm -rf .pytest_cache .ruff_cache dist build
	find . -type d -name __pycache__ -not -path "./.venv/*" -exec rm -rf {} +
