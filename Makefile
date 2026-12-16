.PHONY: all build check test lint help

all: build check test

build:
	@bash scripts/build.sh

check:
	@bash scripts/build.sh --check

test:
	@bash scripts/test.sh

lint:
	@command -v shellcheck >/dev/null 2>&1 || { echo "shellcheck not installed"; exit 1; }
	@shellcheck -S warning scripts/build.sh scripts/test.sh
	@shellcheck -S error s.sh

help:
	@echo "Targets:"
	@echo "  make build  - Assemble src/[0-9][0-9]_*.sh into s.sh"
	@echo "  make check  - Verify s.sh is in sync with src/*.sh"
	@echo "  make test   - Run syntax, contract, sync, and sandbox unit tests"
	@echo "  make lint   - Run ShellCheck on scripts and s.sh"
	@echo "  make all    - Run build, check, and test"
