# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "json"
require "stringio"
require "tmpdir"
require "ratatui_dsl"
require "r2r_dialect/ratatui"

class TestLspAndRbi < Minitest::Test
  def frame(hash)
    body = JSON.generate(hash)
    "Content-Length: #{body.bytesize}\r\n\r\n#{body}"
  end

  def read_frames(raw)
    io = StringIO.new(raw)
    msgs = []
    while (header = io.gets("\r\n\r\n"))
      len = header[/Content-Length:\s*(\d+)/i, 1].to_i
      msgs << JSON.parse(io.read(len))
    end
    msgs
  end

  def test_r2r_dialect_registers_tui_lsp_command
    cmd = R2rCore::Dialects.lsp_for(:tui)
    assert cmd, "expected :tui LSP command to be registered"
    assert_equal "lsp", cmd.last
    assert_equal cmd, R2rCore::Dialects.lsp_for_dsl(:tui)
  end

  def test_lsp_server_publishes_diagnostics_quick_fixes_and_clears_on_fix
    uri = "file:///tmp/demo_tui.rbst"
    bad_src = <<~'RBST'
      tui "demo" do
        acton :go do
        end
        view :Main do
          text "hi"
        end
      end
    RBST
    good_src = <<~'RBST'
      tui "demo" do
        action :go do
        end
        view :Main do
          text "hi"
        end
      end
    RBST

    input = StringIO.new(
      frame(jsonrpc: "2.0", id: 1, method: "initialize", params: {}) +
      frame(jsonrpc: "2.0", method: "textDocument/didOpen", params: { textDocument: { uri: uri, languageId: "ruby", version: 1, text: bad_src } }) +
      frame(jsonrpc: "2.0", id: 2, method: "textDocument/codeAction", params: {
              textDocument: { uri: uri },
              range: { start: { line: 1, character: 0 }, end: { line: 1, character: 20 } },
              context: { diagnostics: [] }
            }) +
      frame(jsonrpc: "2.0", method: "textDocument/didChange", params: {
              textDocument: { uri: uri, version: 2 },
              contentChanges: [{ text: good_src }]
            }) +
      frame(jsonrpc: "2.0", id: 3, method: "shutdown", params: nil) +
      frame(jsonrpc: "2.0", method: "exit", params: nil)
    )
    output = StringIO.new
    RatatuiDsl::Lsp::Server.new(input, output).run
    msgs = read_frames(output.string)

    init_resp = msgs.find { |m| m["id"] == 1 }
    assert_equal "ratatui_dsl", init_resp.dig("result", "serverInfo", "name")

    pubs = msgs.select { |m| m["method"] == "textDocument/publishDiagnostics" }
    assert_equal 2, pubs.size
    first_diags = pubs[0].dig("params", "diagnostics")
    assert_equal 1, first_diags.size
    assert_equal "E-TUI-DECL", first_diags[0]["code"]
    assert_includes first_diags[0]["message"], "action"

    actions_resp = msgs.find { |m| m["id"] == 2 }
    actions = actions_resp["result"]
    refute_empty actions
    assert_includes actions[0]["title"], "action"

    second_diags = pubs[1].dig("params", "diagnostics")
    assert_empty second_diags
  end

  def test_lsp_multi_file_unsaved_fragment_resolves_correct_enclosing_tui
    Dir.mktmpdir do |dir|
      # Two tui files in the same directory; only second.rbst requires the fragment.
      File.write(File.join(dir, "alpha.rbst"), <<~'RBST')
        tui "alpha" do
          view :Main do
            text "alpha"
          end
        end
      RBST
      second = File.join(dir, "zeta.rbst")
      File.write(second, <<~'RBST')
        tui "zeta" do
          state do
            field :label, :string, default: "ok"
          end
          require_relative "views_part"
        end
      RBST
      frag = File.join(dir, "views_part.rbst")
      File.write(frag, <<~'RBST')
        fragment dsl: :tui do
          view :Main do
            text @label
          end
        end
      RBST

      frag_uri = R2rCore::Lsp::Uri.of(frag)
      broken_frag = <<~'RBST'
        fragment dsl: :tui do
          view :Main do
            text @missing_slot
          end
        end
      RBST

      input = StringIO.new(
        frame(jsonrpc: "2.0", id: 1, method: "initialize", params: {}) +
        frame(jsonrpc: "2.0", method: "textDocument/didOpen", params: { textDocument: { uri: frag_uri, languageId: "ruby", version: 1, text: broken_frag } }) +
        frame(jsonrpc: "2.0", method: "textDocument/didChange", params: {
                textDocument: { uri: frag_uri, version: 2 },
                contentChanges: [{ text: File.read(frag) }]
              }) +
        frame(jsonrpc: "2.0", id: 2, method: "shutdown", params: nil) +
        frame(jsonrpc: "2.0", method: "exit", params: nil)
      )
      output = StringIO.new
      RatatuiDsl::Lsp::Server.new(input, output).run
      msgs = read_frames(output.string)
      pubs = msgs.select { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == frag_uri }
      assert_equal 2, pubs.size
      assert_equal "E-TUI-STATE", pubs[0].dig("params", "diagnostics", 0, "code")
      assert_includes pubs[0].dig("params", "diagnostics", 0, "message"), "missing_slot"
      assert_empty pubs[1].dig("params", "diagnostics")
    end
  end

  def test_rbi_generates_valid_ruby_for_models_actions_views_and_connected_ops
    static_rbi = File.expand_path("../rbi/dsl.rbi", __dir__)
    assert File.file?(static_rbi), "rbi/dsl.rbi must exist"
    static_src = File.read(static_rbi)
    assert_includes static_src, "def tui("
    assert_empty Prism.parse(static_src).errors, "rbi/dsl.rbi must parse cleanly with Prism"

    exe = File.expand_path("../exe/ratatui_dsl", __dir__)
    example = File.expand_path("../examples/runs_demo.rbst", __dir__)
    out, err, st = Open3.capture3("ruby", exe, "rbi", example)
    assert st.success?, "ratatui_dsl rbi failed:\n#{err}"
    assert_empty Prism.parse(out).errors, "generated RBI for runs_demo must parse cleanly"
    assert_includes out, "# typed: strict"
    assert_includes out, "class Run"
    assert_includes out, "def next_run; end"
    assert_includes out, "def header(title:, count:"

    rmcp_lib = File.expand_path("../../rmcp_dsl/lib", __dir__)
    if File.directory?(rmcp_lib)
      board = File.expand_path("fixtures/connect/board.rbst", __dir__)
      bout, berr, bst = Open3.capture3("ruby", "-I", rmcp_lib, exe, "rbi", board)
      assert bst.success?, "ratatui_dsl rbi on connected board failed:\n#{berr}"
      assert_empty Prism.parse(bout).errors, "generated RBI for connected board must parse cleanly"
      assert_includes bout, "module Notes"
      assert_includes bout, "def self.greet(name, times, **kwargs); end"
      assert_includes bout, "def self.ping(**kwargs); end"
      assert_includes bout, "def self.runs(run_id = nil, project = nil, **kwargs); end"
    end
  end
end
