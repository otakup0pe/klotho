ROOT_DIR:=$(shell dirname $(realpath $(lastword $(MAKEFILE_LIST))))

.PHONY: all compile docker-compile local-compile \
        test test-locked docker-test docker-test-locked local-test local-eunit local-ct \
        dialyzer docker-dialyzer local-dialyzer \
        shell docker-shell local-shell lint-secrets \
        lint-secrets-staged lint-rebar3-attestation lint-rebar3-pin \
        docker-build prepare-build resolve-checkouts dev-upgrade local-dev-upgrade verify-release-lock clean \
        check-emacs-locks fix-build-volume

REBAR3 ?= rebar3
# Passed to Dockerfile.test so the container runs as the caller rather than
# root, keeping files it writes into the bind-mounted tree owned by the caller.
export HOST_UID ?= $(shell id -u)
export HOST_GID ?= $(shell id -g)
CHECKOUTS_OVERRIDE = docker-compose.checkouts.yml
CHECKOUTS_DIR ?=
COMPOSE_BASE ?= docker compose -f docker-compose.test.yml
COMPOSE ?= $(COMPOSE_BASE) -f $(CHECKOUTS_OVERRIDE)
COMPOSE_LOCKED = $(COMPOSE_BASE) -f docker-compose.locked.yml
GITLEAKS_IMAGE ?= ghcr.io/gitleaks/gitleaks:v8.30.1@sha256:c00b6bd0aeb3071cbcb79009cb16a60dd9e0a7c60e2be9ab65d25e6bc8abbb7f
GITLEAKS_MODE ?= git
GITLEAKS_SOURCE ?= .
# `git` mode reads COMMITS, so it cannot see staged-but-uncommitted content.
# The pre-commit target overrides this with the documented staged invocation.
GITLEAKS_FLAGS ?=
# Keep in step with Dockerfile.test's ARG and ci.yml's env until one source of
# truth exists for it.
export REBAR3_VERSION ?= 3.28.0
REBAR3_URL = https://github.com/erlang/rebar3/releases/download/$(REBAR3_VERSION)/rebar3

export BUILDX_BUILDER ?= default

all: compile

compile: docker-compile
test: docker-test
test-locked: docker-test-locked
dialyzer: docker-dialyzer
shell: docker-shell

resolve-checkouts:
	@sh scripts/resolve-checkouts "$(CHECKOUTS_DIR)" > $(CHECKOUTS_OVERRIDE)

# An unsaved Emacs buffer leaves a `.#name.erl' symlink pointing at
# user@host.pid:boot_time. rebar3 copies the test directory with `cp -RpL',
# which follows symlinks, so a lock whose target does not resolve kills the
# run with "cannot stat '.#name.erl': No such file or directory" -- an error
# naming a file that does not exist. Releases locks whose owning pid is dead
# on this host; refuses to run while any live one remains.
check-emacs-locks:
	@locks=$$( { find src/ -maxdepth 1 -name '.#*'; find test/ -name '.#*'; } 2>/dev/null ); \
	if [ -z "$$locks" ]; then exit 0; fi; \
	myh=$$(hostname); myhf=$$(hostname -f 2>/dev/null || echo "$$myh"); \
	live=""; \
	for lk in $$locks; do \
		tgt=$$(readlink "$$lk" 2>/dev/null); \
		pid=$$(printf '%s' "$$tgt" | sed -n 's/.*\.\([0-9][0-9]*\):[0-9].*/\1/p'); \
		host=$$(printf '%s' "$$tgt" | sed -n 's/^[^@]*@\(.*\)\.[0-9][0-9]*:[0-9].*/\1/p'); \
		if [ -n "$$pid" ] && { [ "$$host" = "$$myh" ] || [ "$$host" = "$$myhf" ]; } && ! kill -0 "$$pid" 2>/dev/null; then \
			echo "check-emacs-locks: releasing stale lock (dead pid $$pid on $$host): $$lk"; \
			rm -f "$$lk"; \
		else \
			live="$$live $$lk"; \
		fi; \
	done; \
	if [ -n "$$live" ]; then \
		echo "ERROR: Emacs lock files in src/ or test/ (live unsaved buffers, or unparseable) -- these break rebar3 builds:"; \
		for lk in $$live; do \
			echo "  $$lk  owner=$$(readlink "$$lk" 2>/dev/null || echo '<unreadable>')"; \
		done; \
		echo "Save or close the unsaved buffers in Emacs, then retry."; \
		echo "owner= is Emacs's user@host.pid:boot_time. On a shared tree that names WHICH session holds the file, so a blocked agent can ask its owner rather than guessing."; \
		exit 1; \
	fi

# The guard in docker-build below tests the HOST _build directory, but the
# root-owned files that actually break `clean' live in the build_cache VOLUME
# mounted over /app/_build -- so that predicate cannot see them and its
# message never prints. This repairs ownership in place, keeping the cache.
# On demand: a one-time artifact of the root -> caller-uid container change,
# not a per-build condition.
fix-build-volume: resolve-checkouts
	@$(COMPOSE) run --rm --no-deps -T --user 0:0 --entrypoint sh test \
		-c 'chown -R $(HOST_UID):$(HOST_GID) /app/_build'

prepare-build:
	@mkdir -p _build
	@if [ ! -w _build ]; then \
		echo "ERROR: _build is not writable by $$(id -u). Clear the stale build directory before retrying." >&2; \
		exit 1; \
	fi

docker-build: resolve-checkouts check-emacs-locks prepare-build
	$(COMPOSE) build

docker-test-locked: LOCKED_COMMAND := make local-test
dev-upgrade: LOCKED_COMMAND := make local-dev-upgrade
dev-upgrade: LOCKED_ENV := -e DEP
dev-upgrade: export DEP := $(DEP)

docker-test-locked: LOCK_MOUNT = -v "$(ROOT_DIR)/rebar.lock:/app/rebar.lock:ro"
docker-test-locked: verify-release-lock

verify-release-lock:
	@sh scripts/verify-erlang-lock

docker-test-locked dev-upgrade: check-emacs-locks prepare-build
	@set -eu; \
	work="$$(mktemp -d "$${TMPDIR:-/tmp}/klotho-locked-XXXXXXXX")"; \
	project="$$(basename "$$work" | tr '[:upper:]' '[:lower:]')"; \
	trap 'status=$$?; $(COMPOSE_LOCKED) -p "$$project" down --volumes --rmi local || status=1; rmdir "$$work" || status=1; exit $$status' EXIT; \
	$(COMPOSE_LOCKED) -p "$$project" run --rm --build -T $(LOCK_MOUNT) $(LOCKED_ENV) test $(LOCKED_COMMAND)

docker-compile: docker-build
	$(COMPOSE) run --rm test make local-compile

docker-test: docker-build
	$(COMPOSE) run --rm test

docker-dialyzer: docker-build
	$(COMPOSE) run --rm test make local-dialyzer

docker-shell: docker-build
	$(COMPOSE) run --rm test make local-shell

local-compile:
	$(REBAR3) compile

local-test: local-eunit local-ct local-dialyzer
	$(REBAR3) cover

local-eunit:
	$(REBAR3) eunit --sys_config conf/klotho-test.config

local-ct:
	$(REBAR3) ct --sys_config conf/klotho-test.config

local-dialyzer:
	$(REBAR3) dialyzer

local-shell:
	$(REBAR3) shell

lint-secrets:
	docker run --rm \
		--user "$$(id -u):$$(id -g)" \
		--network none \
		--read-only \
		--cap-drop=ALL \
		--tmpfs /tmp:rw,noexec,nosuid,size=16m \
		-v "$(ROOT_DIR):/repo:ro" \
		-w /repo \
		$(GITLEAKS_IMAGE) $(GITLEAKS_MODE) $(GITLEAKS_SOURCE) $(GITLEAKS_FLAGS) --redact --no-banner --verbose

lint-secrets-staged: GITLEAKS_FLAGS := --pre-commit --staged
lint-secrets-staged: lint-secrets

lint-rebar3-pin:
	@set -eu; \
	pinned_version="$$(sed -n 's/^ARG REBAR3_VERSION=//p' Dockerfile.test)"; \
	pinned_sha256="$$(sed -n 's/^ARG REBAR3_SHA256=//p' Dockerfile.test)"; \
	attested_sha256="$${ATTESTED_REBAR3_SHA256:-}"; \
	if [ "$$pinned_version" != "$$REBAR3_VERSION" ] || \
		! printf '%s\n' "$$attested_sha256" | grep -Eq '^[0-9a-f]{64}$$' || \
		[ "$$pinned_sha256" != "$$attested_sha256" ]; then \
		echo "ERROR: Dockerfile.test rebar3 pin differs from the attested release." >&2; \
		exit 1; \
	fi; \
	printf 'Verified Dockerfile.test rebar3 %s (%s)\n' "$$pinned_version" "$$pinned_sha256"

lint-rebar3-attestation:
	@set -e; \
	tmp="$$(mktemp -d)"; \
	trap 'rm -rf "$$tmp"' EXIT; \
	curl -fsSL "$(REBAR3_URL)" -o "$$tmp/rebar3"; \
	gh attestation verify "$$tmp/rebar3" \
		--repo erlang/rebar3 \
		--signer-workflow erlang/rebar3/.github/workflows/publish.yml \
		--deny-self-hosted-runners; \
	digest="$$(sha256sum "$$tmp/rebar3")"; \
	$(MAKE) lint-rebar3-pin ATTESTED_REBAR3_SHA256="$${digest%% *}"

# Resolve in the same fresh Compose environment as the locked build, with
# the repository's lockfile writable through the directory mount.
local-dev-upgrade:
	@set -eu; \
	work=$$(mktemp -d _build/rebar-lock.XXXXXXXX); \
	if [ -f rebar.lock ]; then cp -p rebar.lock "$$work/rebar.lock"; fi; \
	cleanup() { \
		status=$$?; \
		if [ "$$status" -ne 0 ]; then \
			if [ -f "$$work/rebar.lock" ]; then \
				cp -p "$$work/rebar.lock" rebar.lock; \
			else \
				rm -f rebar.lock; \
			fi; \
		fi; \
		rm -f "$$work/rebar.lock" "$$work/refs"; \
		rmdir "$$work"; \
		exit "$$status"; \
	}; \
	trap cleanup EXIT; \
	sh scripts/verify-erlang-lock --snapshot > "$$work/refs"; \
	if [ -n "$${DEP:-}" ]; then \
		$(REBAR3) unlock "$$DEP"; \
	else \
		$(REBAR3) unlock --all; \
	fi; \
	$(REBAR3) deps; \
	$(REBAR3) lock; \
	sh scripts/verify-erlang-lock --since "$$work/refs" $${DEP:+"$$DEP"}

clean:
	rm -rf _build $(CHECKOUTS_OVERRIDE)
