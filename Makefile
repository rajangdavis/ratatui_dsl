.PHONY: test test-ruby test-fast test-cargo test-jiff-cargo test-compose check check-fast check-build vet-lock audit

# Sibling folders the exec-runner copies beside this project on projected runs.
RUNNER_SIBLINGS = ../r2r-core ../r2r-laws ../rmcp_dsl

# Share one Cargo target dir so ratatui-core, ratatui-widgets, crossterm and proptest compile once.
# Respect exec-runner's CARGO_TARGET_DIR when set; default to $(CURDIR)/target locally.
CARGO_TARGET_DIR ?= $(CURDIR)/target
export CARGO_TARGET_DIR
# Generated crates must build warning-free under both cargo build and cargo test.
RUSTFLAGS ?= -Dwarnings
export RUSTFLAGS

# Ruby-only unit, compiler, refusal, dialect, and codegen tests.
test-ruby:
	ruby -Ilib -Itest -e 'Dir.glob("test/test_*.rb").sort.each { |f| require "./#{f}" }'

test-fast: test-ruby

# Emits examples, pins Cargo.lock against vetted lock, runs cargo test --locked (laws) & --shot WxH.
test-cargo:
	RATATUI_CARGO=1 ruby -Ilib -Itest test/test_e2e.rb

# Compiles and runs the shared jiff_ui binding (all 15 functions, 21 binding_examples tests, and laws) under -Dwarnings.
test-jiff-cargo:
	RATATUI_CARGO=1 ruby -Ilib -Itest test/test_jiff_cargo.rb

# Composes a tui part connected to an rmcp_dsl server over :mcp via r2r build.
test-compose:
	RATATUI_CARGO=1 ruby -Ilib -Itest test/test_compose.rb

# Re-resolve the vetted dependency set (lib/ratatui_dsl/vetted/Cargo.lock), then audit it.
vet-lock:
	ruby bin/vet_lock
	@if cargo audit --version >/dev/null 2>&1; then $(MAKE) audit; else \
		echo "vet-lock: lock written, but cargo-audit is not installed (cargo install cargo-audit --locked)"; fi

audit:
	@cargo audit --version >/dev/null 2>&1 || { \
		echo "audit: cargo-audit is not installed: cargo install cargo-audit --locked"; exit 1; }
	cargo audit --file lib/ratatui_dsl/vetted/Cargo.lock

# Hook target names used by raj-dev (dsl-check / dsl-make-projected).
check-fast: test-ruby

check-build: test-cargo

check: test-ruby test-cargo test-compose audit

test: check
