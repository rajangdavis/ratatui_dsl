# ratatui_dsl

Write terminal UIs as strict Ruby (`.rbst`), with scoped modal keys and headless buffer laws, and compile them to `#![forbid(unsafe_code)]` Rust binaries built on `ratatui-core` + `ratatui-widgets` + `crossterm`.

## Quick start

```bash
ruby -Ilib exe/ratatui_dsl check examples/counter.rbst --format json
ruby -Ilib exe/ratatui_dsl emit  examples/counter.rbst -o build/counter
ruby -Ilib exe/ratatui_dsl build examples/counter.rbst
ruby -Ilib exe/ratatui_dsl test  examples/counter.rbst
ruby -Ilib exe/ratatui_dsl shot  examples/counter.rbst --size 60x12
ruby -Ilib exe/ratatui_dsl run   examples/counter.rbst
ruby -Ilib exe/ratatui_dsl rbi   examples/counter.rbst
ruby -Ilib exe/ratatui_dsl lsp
```

## DSL overview

- Root keyword: `tui "name" do ... end` (`domain: :tui`, `fragment dsl: :tui`).
- State & models: `model :Run, key: :id`, `state { field ...; list ...; derive ... }`, `theme { color ... }`.
- Lifecycle & actions: `on_start`, `on_tick every: 250`, `action :name, arg: :i64`.
- 4A key dispatch:
  - `key "q", :quit` (top-level; active unless a `modal: true` scope is focused)
  - `key "ctrl-c", :quit, always: true` (runs even when a modal scope is open)
  - `keys in: :confirm, modal: true do ... end` (traps non-modal keys by construction)
  - `typed :insert_char` (printable character handler, top-level or inside `keys in:`)
- Views & widgets: `vstack`, `hstack` (`len:`, `fill:`, `pct:`, `min:`, `max:`, `gap:`), `pane` (`Block`), `text` (`Paragraph`), `spacer`, `list`, `table`, `tabs`, `popup` (`Clear` + centered overlay), child views with `props:`.
- Headless verification: `law` blocks with `press`, `tick`, `render(w, h)`, `screen.row(y)`, `screen.at(x, y)`, `screen.contains?(s)`, plus `--shot WxH [--press KEY]` CLI dumps.

## Vetting & tests

Generated crates pin `Cargo.lock` against the vetted lockfile at `lib/ratatui_dsl/vetted/Cargo.lock` and build with `cargo --locked` under `RUSTFLAGS=-Dwarnings`.

```bash
make test-ruby       # Ruby unit, compiler, refusal, dialect, and codegen tests (alias: make test-fast)
make test-cargo      # Emit examples, pin Cargo.lock, run cargo test --locked (laws) and --shot WxH
make test-jiff-cargo # Compile and run the shared jiff_ui binding tests and laws under -Dwarnings
make test-compose    # Compose a tui part connected to an rmcp_dsl server over :mcp via r2r build
make vet-lock        # Re-resolve lib/ratatui_dsl/vetted/Cargo.lock and audit it
make audit           # cargo audit against lib/ratatui_dsl/vetted/Cargo.lock
```

## r2r Ecosystem

- **Kernel & Guides:** [`r2r-core`](https://github.com/rajangdavis/r2r-core) ([Architecture](https://github.com/rajangdavis/r2r-core/blob/main/docs/architecture.md) · [Composition](https://github.com/rajangdavis/r2r-core/blob/main/docs/compose.md) · [Body & Bindings](https://github.com/rajangdavis/r2r-core/blob/main/docs/body-and-bindings.md) · [LSP & Dialects](https://github.com/rajangdavis/r2r-core/blob/main/docs/lsp-and-dialects.md))
- **Property Testing:** [`r2r-laws`](https://github.com/rajangdavis/r2r-laws)
- **Sibling Dialects:** [`axum_dsl` (`:web`)](https://github.com/rajangdavis/axum_dsl) · [`rmcp_dsl` (`:mcp`)](https://github.com/rajangdavis/rmcp_dsl) · [`clap_dsl` (`:cli`)](https://github.com/rajangdavis/clap_dsl) · [`gpui_dsl` (`:ui`)](https://github.com/rajangdavis/gpui_dsl) · [`jiff_dsl` (`:temporal`)](https://github.com/rajangdavis/jiff_dsl)

## License

GNU Affero General Public License, version 3 only (`AGPL-3.0-only`). The full text is in `LICENSE`.
