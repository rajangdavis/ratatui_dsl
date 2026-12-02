# frozen_string_literal: true

# ratatui_dsl in the r2r-core table of dialects (`tui "name" do ... end`, domain: :tui).
unless defined?(R2rCore)
  r2r_core_sibling = File.expand_path("../../../r2r-core/lib", __dir__)
  $LOAD_PATH.unshift(r2r_core_sibling) if File.directory?(r2r_core_sibling)
end

require "rbconfig"
require "r2r_core"
require "ratatui_dsl"

R2rCore::Dialects.register(
  root: :tui,
  name: "ratatui",
  domain: :tui,
  entry: R2rCore::Dialects::Entry.new(fn: "run", async: false, attribute: nil, serves: false, from: "run_from", main_thread: true),
  schema: { "tui" => { takes: :operation, ir: { list: "operations", line: "line" }, types: RatatuiDsl::Connected::TYPES.keys.map(&:to_sym) } },
  read: ->(_file) { { "operations" => [] } },
  part: lambda do |file, connect: nil|
    program = RatatuiDsl.compile(file, connect: connect)
    RatatuiDsl::Emit.part(program, file, composed: true)
  rescue RatatuiDsl::CompileError => e
    raise R2rCore::Dialects::Error, e.message
  end,
  build: lambda do |file, out:, emit_only:, release:|
    RatatuiDsl.build(file, out: out, emit_only: emit_only, release: release)
  rescue RatatuiDsl::CompileError => e
    warn e.render
    false
  end
)

R2rCore::Dialects.register_lsp(
  roots: %i[tui],
  domain: :tui,
  command: [RbConfig.ruby, File.expand_path("../../exe/ratatui_dsl", __dir__), "lsp"]
)
