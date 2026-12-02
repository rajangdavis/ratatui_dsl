# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "ratatui_dsl"

class TestViewAndEmit < Minitest::Test
  def test_emits_forbid_unsafe_and_all_widgets_for_runs_demo
    path = File.expand_path("../examples/runs_demo.rbst", __dir__)
    prog = RatatuiDsl.compile(path)
    files = RatatuiDsl::Emit.files(prog, path)

    assert_equal %w[Cargo.toml src/lib.rs src/main.rs], files.keys.sort
    assert_includes files["Cargo.toml"], 'ratatui-core = "0.1"'
    assert_includes files["Cargo.toml"], 'ratatui-widgets = "0.3"'
    assert_includes files["Cargo.toml"], 'proptest = "1"'

    lib = files["src/lib.rs"]
    assert_includes lib, "#![forbid(unsafe_code)]"
    assert_includes lib, "Direction::Vertical"
    assert_includes lib, "Direction::Horizontal"
    assert_includes lib, "Constraint::Length("
    assert_includes lib, "Constraint::Fill("
    assert_includes lib, "Constraint::Percentage("
    assert_includes lib, "Constraint::Min("
    assert_includes lib, "Block::default()"
    assert_includes lib, "Paragraph::new("
    assert_includes lib, "List::new("
    assert_includes lib, "Table::new("
    assert_includes lib, ".row_highlight_style("
    assert_includes lib, "Tabs::new("
    assert_includes lib, "Clear.render("
    assert_includes lib, "pub struct Screen"
    assert_includes lib, "pub fn draw(&self, area: Rect, buf: &mut Buffer)"
    assert_includes lib, "pub fn run_from("
    assert_includes files["src/main.rs"], "#![forbid(unsafe_code)]"
  end

  def test_refuses_unknown_widget_with_suggestion
    err = assert_raises(RatatuiDsl::CompileError) do
      RatatuiDsl.compile("bad.rbst", text: <<~'RBST')
        tui "bad_view" do
          view :Main do
            vstack do
              tex "hi"
            end
          end
        end
      RBST
    end
    assert_equal "E-TUI-VIEW", err.diagnostics.first.code
    assert_includes err.message, "text"
  end

  def test_refuses_multiple_layout_constraints_on_one_widget
    err = assert_raises(RatatuiDsl::CompileError) do
      RatatuiDsl.compile("bad.rbst", text: <<~RBST)
        tui "bad_layout" do
          view :Main do
            vstack do
              text "hi", len: 1, fill: 1
            end
          end
        end
      RBST
    end
    assert_equal "E-TUI-VIEW", err.diagnostics.first.code
    assert_includes err.message, "at most one layout constraint"
  end

  def test_emit_crate_is_idempotent_on_unchanged_files
    path = File.expand_path("../examples/counter.rbst", __dir__)
    prog = RatatuiDsl.compile(path)
    Dir.mktmpdir do |dir|
      RatatuiDsl.emit_crate(prog, path, dir, require_lock: false)
      lib_path = File.join(dir, "src/lib.rs")
      old_time = Time.now - 60
      File.utime(old_time, old_time, lib_path)
      before_mtime = File.mtime(lib_path)

      RatatuiDsl.emit_crate(prog, path, dir, require_lock: false)
      assert_equal before_mtime, File.mtime(lib_path), "unchanged files must preserve mtime"
    end
  end

  def test_refuses_table_width_and_column_mismatches
    err1 = assert_raises(RatatuiDsl::CompileError) do
      RatatuiDsl.compile("t.rbst", text: <<~'RBST')
        tui "t" do
          model :R, key: :id do; field :id, :i64; end
          state do; list :rs, of: :R; end
          view :Main do
            table items: @rs, widths: [] do |r|
              [r.id.to_s]
            end
          end
        end
      RBST
    end
    assert_equal "E-TUI-VIEW", err1.diagnostics.first.code

    err2 = assert_raises(RatatuiDsl::CompileError) do
      RatatuiDsl.compile("t.rbst", text: <<~'RBST')
        tui "t" do
          model :R, key: :id do; field :id, :i64; end
          state do; list :rs, of: :R; end
          view :Main do
            table items: @rs, headers: ["A", "B"], widths: [len(5)] do |r|
              [r.id.to_s]
            end
          end
        end
      RBST
    end
    assert_equal "E-TUI-VIEW", err2.diagnostics.first.code
    assert_includes err2.message, "headers:"

    err3 = assert_raises(RatatuiDsl::CompileError) do
      RatatuiDsl.compile("t.rbst", text: <<~'RBST')
        tui "t" do
          model :R, key: :id do; field :id, :i64; end
          state do; list :rs, of: :R; end
          view :Main do
            table items: @rs, widths: [len(5), fill(1)] do |r|
              [r.id.to_s]
            end
          end
        end
      RBST
    end
    assert_equal "E-TUI-VIEW", err3.diagnostics.first.code
    assert_includes err3.message, "table row has 1 column"
  end

  def test_empty_pane_popup_and_overlay_only_stack_codegen
    prog = RatatuiDsl.compile("edge.rbst", text: <<~'RBST')
      tui "edge" do
        view :Main do
          vstack do
            pane title: "Empty", len: 3 do
            end
            popup w: 20, h: 6, title: "Fixed" do
            end
          end
        end
      end
    RBST
    rust = RatatuiDsl::Emit.lib_rs(prog, "edge.rbst")
    assert_includes rust, ".max(1).min(area.width as i64)"
    refute_includes rust, ".inner("
  end

  def test_text_scroll_and_wrap_codegen
    prog = RatatuiDsl.compile("scroll.rbst", text: <<~'RBST')
      tui "scroll" do
        state do
          field :offset, :i64, default: 2
        end
        view :Main do
          text "a\nb\nc", wrap: true, scroll: @offset
        end
      end
    RBST
    rust = RatatuiDsl::Emit.lib_rs(prog, "scroll.rbst")
    assert_includes rust, ".wrap(Wrap { trim: false }).scroll((self.offset.clamp(0, u16::MAX as i64) as u16, 0))"
  end

  def test_camel_case_child_view_and_popup_child_view_overlay
    assert_equal "top_bar", RatatuiDsl.snake("TopBar")
    assert_equal "confirm_cancel_modal", RatatuiDsl.snake("ConfirmCancelModal")

    prog = RatatuiDsl.compile("modal_view.rbst", text: <<~'RBST')
      tui "modal_view" do
        state do
          field :open, :bool, default: false
        end
        view :TopBar do
          text "bar"
        end
        view :ConfirmModal do
          popup title: "Confirm" do
            text "sure?"
          end
        end
        view :Main do
          vstack do
            top_bar len: 1
            spacer fill: 1
          end
          if @open
            confirm_modal
          end
        end
      end
    RBST
    rust = RatatuiDsl::Emit.lib_rs(prog, "modal_view.rbst")
    assert_includes rust, "self.render_top_bar("
    # ConfirmModal is recognized as an overlay, so Main renders it over full `area` after vstack (no outer implicit stack).
    assert_includes rust, "if self.open {
            self.render_confirm_modal(area, buf);
        }"
  end

  def test_crossterm_run_terminal_dirty_gated_draw_and_burst_drain
    prog = RatatuiDsl.compile("live_dirty.rbst", text: <<~'RBST')
      tui "live_dirty", backend: :crossterm do
        state do
          field :n, :i64, default: 0
        end
        on_tick every: 250 do
          @n = @n + 1
        end
        action :inc do
          @n = @n + 1
        end
        key "+", :inc
        view :Main do
          text "n=#{@n}"
        end
      end
    RBST
    rust = RatatuiDsl::Emit.lib_rs(prog, "live_dirty.rbst")
    assert_includes rust, "let mut dirty = true;"
    assert_includes rust, "if dirty {\n            terminal.draw(|frame| {"
    assert_includes rust, "dirty = false;"
    assert_includes rust, "state.dispatch_key(&name);\n                            dirty = true;"
    assert_includes rust, "crossterm::event::Event::Resize(_, _) => {\n                        dirty = true;\n                    }"
    assert_includes rust, "if state.__quit || !crossterm::event::poll(std::time::Duration::ZERO)? {\n                    break;\n                }"
    assert_includes rust, "if !state.__quit && last_tick.elapsed() >= tick_dur {\n            last_tick = std::time::Instant::now();\n            state.tick();\n            dirty = true;"
    refute_includes rust, "if received"
  end

  def test_crossterm_emits_kitty_keyboard_protocol_push_and_restore_only_for_crossterm
    ct_prog = RatatuiDsl.compile("live_kitty.rbst", text: <<~'RBST')
      tui "live_kitty", backend: :crossterm do
        action :save do; end
        key "cmd-s", :save
        view :Main do
          text "kitty"
        end
      end
    RBST
    ct_rust = RatatuiDsl::Emit.lib_rs(ct_prog, "live_kitty.rbst")
    assert_includes ct_rust, "static KITTY_ENHANCED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);"
    assert_includes ct_rust, "crossterm::terminal::supports_keyboard_enhancement().unwrap_or(false)"
    assert_includes ct_rust, "crossterm::event::PushKeyboardEnhancementFlags("
    assert_includes ct_rust, "crossterm::event::KeyboardEnhancementFlags::DISAMBIGUATE_ESCAPE_CODES"
    assert_includes ct_rust, "crossterm::event::KeyboardEnhancementFlags::REPORT_EVENT_TYPES"
    assert_includes ct_rust, "crossterm::event::KeyboardEnhancementFlags::REPORT_ALTERNATE_KEYS"
    assert_includes ct_rust, "crossterm::event::PopKeyboardEnhancementFlags"
    assert_includes ct_rust, "KeyModifiers::SUPER"

    restore_idx = ct_rust.index("fn restore_terminal()")
    pop_idx = ct_rust.index("PopKeyboardEnhancementFlags", restore_idx)
    leave_idx = ct_rust.index("LeaveAlternateScreen", restore_idx)
    raw_idx = ct_rust.index("disable_raw_mode", restore_idx)
    assert pop_idx && leave_idx && raw_idx, "expected restore_terminal to contain pop, leave, and disable_raw_mode"
    assert pop_idx < leave_idx && leave_idx < raw_idx,
           "expected PopKeyboardEnhancementFlags before LeaveAlternateScreen and disable_raw_mode"

    buf_prog = RatatuiDsl.compile("headless_kitty.rbst", text: <<~'RBST')
      tui "headless_kitty", backend: :buffer do
        action :save do; end
        key "cmd-s", :save
        view :Main do
          text "headless"
        end
      end
    RBST
    buf_rust = RatatuiDsl::Emit.lib_rs(buf_prog, "headless_kitty.rbst")
    refute_includes buf_rust, "KITTY_ENHANCED"
    refute_includes buf_rust, "supports_keyboard_enhancement"
    refute_includes buf_rust, "PushKeyboardEnhancementFlags"
    refute_includes buf_rust, "PopKeyboardEnhancementFlags"
  end
end
