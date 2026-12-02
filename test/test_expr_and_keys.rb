# frozen_string_literal: true

require "minitest/autorun"
require "ratatui_dsl"

class TestExprAndKeys < Minitest::Test
  def compile_src(src)
    RatatuiDsl.compile("test.rbst", text: src)
  end

  def test_keys_scope_requires_string_focus_field
    err = assert_raises(RatatuiDsl::CompileError) do
      compile_src(<<~RBST)
        tui "no_focus" do
          action :ok do
          end
          keys in: :confirm, modal: true do
            key "y", :ok
          end
          view :Main do
            text "hi"
          end
        end
      RBST
    end
    assert_equal "E-TUI-KEY", err.diagnostics.first.code
    assert_includes err.message, "field :focus, :string"
  end

  def test_key_dispatch_emits_always_then_modal_trap_then_top_level
    prog = compile_src(<<~'RBST')
      tui "keys_test" do
        state do
          field :focus, :string, default: "main"
          field :buf, :string, default: ""
        end
        action :quit do
          quit!
        end
        action :yes do
          @focus = "main"
        end
        action :put, ch: :string do
          @buf = "#{@buf}#{ch}"
        end
        key "ctrl-c", :quit, always: true
        key "q", :quit
        keys in: :confirm, modal: true do
          key "y", :yes
        end
        keys in: :input, modal: true do
          typed :put
        end
        view :Main do
          text @buf
        end
      end
    RBST
    rust = RatatuiDsl::Emit.lib_rs(prog, "keys_test.rbst")
    always_pos = rust.index('"ctrl-c" => { self.quit(); return true; }')
    match_focus_pos = rust.index("match self.focus.as_str()")
    confirm_pos = rust.index('"confirm" => {')
    trap_pos = rust.index("return false;", confirm_pos)
    top_q_pos = rust.index('"q" => { self.quit(); return true; }')

    assert always_pos && match_focus_pos && confirm_pos && trap_pos && top_q_pos
    assert always_pos < match_focus_pos, "always: true keys must run before match self.focus"
    assert confirm_pos < trap_pos && trap_pos < top_q_pos, "modal scope must trap before top-level keys"
    assert_includes rust, "self.put(key.to_string());"
  end

  def test_refuses_action_cycle
    err = assert_raises(RatatuiDsl::CompileError) do
      compile_src(<<~RBST)
        tui "cycle" do
          action :a do
            b
          end
          action :b do
            a
          end
          view :Main do
            text "x"
          end
        end
      RBST
    end
    assert_equal "E-TUI-CYCLE", err.diagnostics.first.code
  end

  def test_refuses_typed_with_wrong_arity
    err = assert_raises(RatatuiDsl::CompileError) do
      compile_src(<<~RBST)
        tui "bad_typed" do
          action :noop do
          end
          typed :noop
          view :Main do
            text "x"
          end
        end
      RBST
    end
    assert_equal "E-TUI-KEY", err.diagnostics.first.code
    assert_includes err.message, "one `:string` parameter"
  end

  def test_refuses_writing_derive_or_unknown_state
    err1 = assert_raises(RatatuiDsl::CompileError) do
      compile_src(<<~RBST)
        tui "bad_derive" do
          state do
            field :n, :i64, default: 1
            derive :d, :i64 do
              @n * 2
            end
          end
          action :oops do
            @d = 5
          end
          view :Main do
            text "x"
          end
        end
      RBST
    end
    assert_equal "E-TUI-DERIVE", err1.diagnostics.first.code

    err2 = assert_raises(RatatuiDsl::CompileError) do
      compile_src(<<~RBST)
        tui "bad_state" do
          state do
            field :count, :i64, default: 0
          end
          action :oops do
            @cout = 1
          end
          view :Main do
            text "x"
          end
        end
      RBST
    end
    assert_equal "E-TUI-STATE", err2.diagnostics.first.code
    assert_includes err2.message, "count"
  end

  def test_refuses_invalid_keystroke_modifier
    err = assert_raises(RatatuiDsl::CompileError) do
      compile_src(<<~'RBST')
        tui "bad_key" do
          action :go do
          end
          key "hyper-x", :go
          view :Main do
            text "hi"
          end
        end
      RBST
    end
    assert_equal "E-TUI-KEY", err.diagnostics.first.code
  end

  def test_keystroke_normalization_and_edge_refusals
    prog = compile_src(<<~'RBST')
      tui "norm_keys" do
        action :a do; end
        action :b do; end
        action :c do; end
        action :d do; end
        key "ctrl--", :a
        key "shift-ctrl-k", :b
        key "Enter", :c
        key "G", :d
        view :Main do
          text "ok"
        end
      end
    RBST
    assert_equal %w[ctrl-- ctrl-shift-k enter G], prog.app.keys.map(&:keystroke)

    kitty_prog = compile_src(<<~'RBST')
      tui "kitty_keys" do
        action :a do; end
        action :b do; end
        action :c do; end
        action :d do; end
        action :e do; end
        action :f do; end
        key "cmd-s", :a
        key "shift-cmd-p", :b
        key "cmd-enter", :c
        key "ctrl-enter", :d
        key "shift-ctrl-k", :e
        key "shift-ctrl-cmd-alt-x", :f
        view :Main do
          text "ok"
        end
      end
    RBST
    assert_equal %w[cmd-s cmd-shift-p cmd-enter ctrl-enter ctrl-shift-k alt-cmd-ctrl-shift-x],
                 kitty_prog.app.keys.map(&:keystroke)

    %w[-- ctrl-].each do |bad_stroke|
      err = assert_raises(RatatuiDsl::CompileError) do
        compile_src(<<~RBST)
          tui "bad" do
            action :a do; end
            key "#{bad_stroke}", :a
            view :Main do; text "ok"; end
          end
        RBST
      end
      assert_equal "E-TUI-KEY", err.diagnostics.first.code
    end
  end

  def test_refuses_duplicate_top_level_key_across_always_and_reserved_action_names
    err1 = assert_raises(RatatuiDsl::CompileError) do
      compile_src(<<~'RBST')
        tui "dup_always" do
          action :a do; end
          action :b do; end
          key "ctrl-c", :a, always: true
          key "ctrl-c", :b
          view :Main do; text "ok"; end
        end
      RBST
    end
    assert_equal "E-TUI-KEY", err1.diagnostics.first.code

    err2 = assert_raises(RatatuiDsl::CompileError) do
      compile_src(<<~'RBST')
        tui "reserved" do
          action :draw do; end
          view :Main do; text "ok"; end
        end
      RBST
    end
    assert_equal "E-TUI-NAME", err2.diagnostics.first.code
  end

  def test_readonly_law_disjoint_if_locals_and_empty_modal_scope_codegen
    prog = compile_src(<<~'RBST')
      tui "edge_codegen" do
        state do
          field :flag, :bool, default: true
          field :count, :i64, default: 5
          field :focus, :string, default: "locked"
        end
        action :branch_local do
          if @flag
            x = @count + 1
            @count = x
          else
            x = @count - 1
            @count = x
          end
        end
        keys in: :locked, modal: true do
        end
        view :Main do
          text "#{@count}"
        end
        law :readonly_check do
          n = @count
          n == 5
        end
      end
    RBST
    rust = RatatuiDsl::Emit.lib_rs(prog, "edge_codegen.rbst")
    assert_includes rust, "let st = State::new();"
    refute_includes rust, "let mut st = State::new();"
    assert_includes rust, "let x = rb_add("
    refute_includes rust, "let mut x ="
    assert_includes rust, "let _ = key;"
  end

  def test_each_line_and_string_field_helpers_codegen
    prog = compile_src(<<~'RBST')
      tui "parser_test" do
        model :Row, key: :id do
          field :id, :i64
          field :name, :string
        end
        state do
          list :rows, of: :Row
          field :total_lines, :i64, default: 0
        end
        action :parse, raw: :string do
          @rows.clear
          @total_lines = raw.line_count
          raw.each_line do |line|
            if line.field_count("	") >= 2
              @rows << Row.new(id: line.split_field(0, "	").to_i, name: line.split_field(1, "	"))
            end
          end
        end
        view :Main do
          text "#{@total_lines}"
        end
      end
    RBST
    rust = RatatuiDsl::Emit.lib_rs(prog, "parser_test.rbst")
    assert_includes rust, "rb_line_count(&raw.clone())"
    assert_includes rust, "for line in raw.clone().lines().map(|__s| __s.to_string())"
    assert_includes rust, "rb_field_count(&line.clone(),"
    assert_includes rust, "rb_split_field(&line.clone(),"
  end

  def test_ternary_condition_has_no_unused_parens
    prog = compile_src(<<~'RBST')
      tui "ternary_test" do
        state do
          field :n, :i64, default: 1
        end
        view :Main do
          text (@n > 0 ? "pos" : "nonpos")
        end
      end
    RBST
    rust = RatatuiDsl::Emit.lib_rs(prog, "ternary_test.rbst")
    assert_includes rust, 'if self.n > 0i64 { String::from("pos") } else { String::from("nonpos") }'
  end
end
