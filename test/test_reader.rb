# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "ratatui_dsl"

class TestReader < Minitest::Test
  def compile_src(src, path: "app.rbst")
    RatatuiDsl.compile(path, text: src)
  end

  def test_parses_counter_and_runs_demo_examples
    c = RatatuiDsl.compile(File.expand_path("../examples/counter.rbst", __dir__))
    assert_equal "counter", c.app.name
    assert_equal :buffer, c.app.backend
    assert_equal "Main", c.root_view.name
    assert_equal 5, c.laws.size

    r = RatatuiDsl.compile(File.expand_path("../examples/runs_demo.rbst", __dir__))
    assert_equal "runs_demo", r.app.name
    assert_equal %w[Run], r.app.models.keys
    assert_equal %w[runs confirm filter], r.app.scopes.keys
    assert_equal 5, r.laws.size
  end

  def test_refuses_non_tui_root_with_diagnostic
    err = assert_raises(RatatuiDsl::CompileError) do
      compile_src('ui "wrong" do end')
    end
    assert_equal "E-TUI-ROOT", err.diagnostics.first.code
    assert_equal 1, err.diagnostics.first.line
  end

  def test_refuses_unknown_declaration_with_suggestion
    err = assert_raises(RatatuiDsl::CompileError) do
      compile_src(<<~RBST)
        tui "bad" do
          acton :go do
          end
          view :Main do
            text "hi"
          end
        end
      RBST
    end
    assert_equal "E-TUI-DECL", err.diagnostics.first.code
    assert_includes err.message, "action"
    refute_empty err.diagnostics.first.fixes
  end

  def test_fragment_dsl_tui_via_require_relative
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "views.rbst"), <<~'RBST')
        fragment dsl: :tui do
          view :Main do
            text "Count: #{@count}"
          end
        end
      RBST
      main = File.join(dir, "app.rbst")
      File.write(main, <<~RBST)
        tui "split_app" do
          state do
            field :count, :i64, default: 7
          end
          require_relative "views"
        end
      RBST
      prog = RatatuiDsl.compile(main)
      assert_equal "split_app", prog.app.name
      assert_equal ["Main"], prog.views.keys
    end
  end

  def test_refuses_wrong_fragment_dsl
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "views.rbst"), <<~RBST)
        fragment dsl: :ui do
          view :Main do
            text "nope"
          end
        end
      RBST
      main = File.join(dir, "app.rbst")
      File.write(main, <<~RBST)
        tui "split_app" do
          require_relative "views"
        end
      RBST
      err = assert_raises(RatatuiDsl::CompileError) { RatatuiDsl.compile(main) }
      assert_equal "E-TUI-FRAGMENT", err.diagnostics.first.code
    end
  end

  def test_allows_state_list_declared_before_model
    prog = compile_src(<<~'RBST')
      tui "order_free" do
        state do
          list :items, of: :Item
        end
        model :Item, key: :id do
          field :id, :i64
          field :name, :string
        end
        view :Main do
          list items: @items do |it|
            it.name
          end
        end
      end
    RBST
    assert_equal ["Item"], prog.app.models.keys
    assert_equal ["items"], prog.app.lists.map(&:name)
  end
end
