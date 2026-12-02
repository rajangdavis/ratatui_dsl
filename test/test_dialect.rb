# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "json"
require "ratatui_dsl"
require "r2r_dialect/ratatui"

class TestDialect < Minitest::Test
  def test_registers_tui_dialect_with_r2r_core
    entry = R2rCore::Dialects::Catalog.for_root(:tui)
    assert entry
    assert_equal "ratatui_dsl", entry.gem
    assert_equal :tui, entry.domain

    example = File.expand_path("../examples/counter.rbst", __dir__)
    dialect = R2rCore::Dialects.for_file(example)
    assert_equal "ratatui", dialect.name
    assert_equal :tui, dialect.domain
    assert_equal :tui, dialect.root

    part = dialect.part.call(example)
    assert_kind_of R2rCore::Dialects::Part, part
    assert_includes part.source, "pub fn draw(&self, area: Rect, buf: &mut Buffer)"
    assert_includes part.source, "pub fn run() -> std::process::ExitCode"
  end

  def test_catalog_detects_tui_root_and_fragment
    entries = R2rCore::Dialects::Catalog.detect_in_text('tui "cockpit" do end')
    assert_equal ["ratatui_dsl"], entries.map(&:gem)

    frag = R2rCore::Dialects::Catalog.detect_in_text("fragment dsl: :tui do end")
    assert_equal ["ratatui_dsl"], frag.map(&:gem)
  end

  def test_cli_check_json_and_error_exit
    exe = File.expand_path("../exe/ratatui_dsl", __dir__)
    example = File.expand_path("../examples/runs_demo.rbst", __dir__)
    out, err, st = Open3.capture3("ruby", exe, "check", example, "--format", "json")
    assert st.success?, "check failed: #{err}"
    data = JSON.parse(out)
    assert_equal true, data["ok"]
    assert_equal "runs_demo", data["name"]
    assert_equal 5, data["laws"].size
    assert_equal %w[runs confirm filter], data["scopes"]
  end
end
