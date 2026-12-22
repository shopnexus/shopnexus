# The two stacks of docker-compose.yml and the server's test stack;
# README.md, Development, has the details and the URLs.
.PHONY: dev prod test down hooks trace trace-rename schema i18n

SERVER_TESTS := docker compose -f server/docker-compose.test.yml

# Everything with live reload, behind http://localhost:56481, detached.
dev:
	docker compose --profile dev up -d --build

# The images the cluster runs, behind http://localhost:56480.
prod:
	docker compose --profile prod up -d --build

# The server's Go tests in a container, on the stack server/make test uses.
# While migrations wait to be released, both builds a rollout overlaps run
# on the schema between: the new code without the contract, the running
# server's with the new expand files.
test:
	$(MAKE) -C server test-stack
	$(SERVER_TESTS) run --rm --build tests
	TEST_IN_DOCKER=1 sh server/migrations/rollout-test.sh

# Stops every stack and keeps its data; down -v by hand deletes it. The test
# stack's data is in tmpfs and goes.
down:
	docker compose --profile dev --profile prod down
	$(SERVER_TESTS) down

# Turns on the pre-push hook (.githooks/pre-push) here and in every submodule:
# gitleaks and CI's static checks on the pushed commit.
hooks:
	git config core.hooksPath .githooks
	git submodule foreach --quiet 'git config core.hooksPath .githooks'

# Checks that server code, tests, OpenAPI and the docs name only IDs from
# docs/registry/requirements.yaml, then writes docs/registry/trace.json for
# the report and the docs site. Errors exit 1; warnings list what is missing.
TRACE := bun docs/scripts/trace/main.ts --server server --docs docs

trace:
	$(TRACE) build
	$(TRACE) openapi

# make trace-rename FROM=UC-DEAL-02 TO=UC-DEAL-07 renames one ID everywhere;
# make trace-rename FROM_WAS=1 replaces every old ID by its current one.
trace-rename:
	$(if $(FROM_WAS),$(TRACE) rename --from-was,$(TRACE) rename $(FROM) $(TO))

# Migrates a throwaway Postgres (needs docker and go) and writes the
# docs site's Database schema page data, docs/web/src/data/schema.json.
schema:
	bun docs/scripts/schema/main.ts --server server --docs docs

# Checks the products' words: the format cases each repo tests against match
# docs/i18n/format-cases.json, and the UI text follows docs/i18n/glossary.yaml.
i18n:
	docs/i18n/sync.sh --check
	bun docs/i18n/glossary.ts
