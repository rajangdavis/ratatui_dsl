# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "tmpdir"
require "ratatui_dsl"

class TestE2e < Minitest::Test
  def run_cargo_test(example_rel, shot_args:, expected_lines:)
    skip "set RATATUI_CARGO=1 (make test-cargo) to run Cargo compilation and law tests" unless ENV["RATATUI_CARGO"] == "1"

    example = File.expand_path("../examples/#{example_rel}", __dir__)
    prog = RatatuiDsl.compile(example)
    Dir.mktmpdir do |dir|
      locked = RatatuiDsl.emit_crate(prog, example, dir, require_lock: true)
      assert_equal ["--locked"], locked, "must pin against vetted Cargo.lock"

      env = { "RUSTFLAGS" => ENV.fetch("RUSTFLAGS", "-Dwarnings") }
      out, err, st = Open3.capture3(env, "cargo", "test", "--locked", chdir: dir)
      assert st.success?, "cargo test failed for #{example_rel}:\n#{out}\n#{err}"

      out, err, st = Open3.capture3(env, "cargo", "build", "--locked", "-q", chdir: dir)
      assert st.success?, "cargo build failed for #{example_rel}:\n#{out}\n#{err}"

      bin = RatatuiDsl.binary_path(dir, prog.app.name)
      shot_out, shot_err, shot_st = Open3.capture3(bin, *shot_args)
      assert shot_st.success?, "--shot failed for #{example_rel}:\n#{shot_err}"
      expected_lines.each do |needle|
        assert_includes shot_out, needle, "expected --shot output to include #{needle.inspect}:\n#{shot_out}"
      end
    end
  end

  def test_counter_laws_and_shot
    run_cargo_test(
      "counter.rbst",
      shot_args: ["--shot", "50x12", "--press", "+", "--press", "+"],
      expected_lines: ["Counter", "Count: 2", "Doubled: 4"]
    )
  end

  def test_runs_demo_laws_and_shot
    run_cargo_test(
      "runs_demo.rbst",
      shot_args: ["--shot", "80x20", "--press", "j", "--press", "x"],
      expected_lines: ["raj-cockpit (runs demo)", "campfire-bench", "Cancel run 101796?"]
    )
  end

  def test_live_demo_crossterm_backend_compiles_locked_and_shots_headless
    run_cargo_test(
      "live_demo.rbst",
      shot_args: ["--shot", "50x8", "--tick", "3", "--press", "space", "--tick", "2"],
      expected_lines: ["Live Crossterm Demo", "Status: PAUSED", "Ticks: 3"]
    )
  end

  def test_crossterm_key_name_canonicalization_under_locked_dwarnings
    skip "set RATATUI_CARGO=1 (make test-cargo) to run Cargo compilation and law tests" unless ENV["RATATUI_CARGO"] == "1"

    example = File.expand_path("../examples/live_demo.rbst", __dir__)
    prog = RatatuiDsl.compile(example)
    Dir.mktmpdir do |dir|
      locked = RatatuiDsl.emit_crate(prog, example, dir, require_lock: true)
      assert_equal ["--locked"], locked
      FileUtils.mkdir_p(File.join(dir, "tests"))
      File.write(File.join(dir, "tests/crossterm_keys.rs"), <<~'RS')
        #![forbid(unsafe_code)]
        use crossterm::event::{KeyCode, KeyEvent, KeyEventKind, KeyModifiers};
        use live_demo::crossterm_key_name;

        fn ev(code: KeyCode, mods: KeyModifiers, kind: KeyEventKind) -> KeyEvent {
            KeyEvent::new_with_kind(code, mods, kind)
        }

        #[test]
        fn canonicalizes_crossterm_events() {
            assert_eq!(crossterm_key_name(ev(KeyCode::Char('g'), KeyModifiers::NONE, KeyEventKind::Press)).as_deref(), Some("g"));
            assert_eq!(crossterm_key_name(ev(KeyCode::Char('G'), KeyModifiers::SHIFT, KeyEventKind::Press)).as_deref(), Some("G"));
            assert_eq!(crossterm_key_name(ev(KeyCode::Char(' '), KeyModifiers::NONE, KeyEventKind::Press)).as_deref(), Some(" "));
            assert_eq!(crossterm_key_name(ev(KeyCode::Char('c'), KeyModifiers::CONTROL, KeyEventKind::Press)).as_deref(), Some("ctrl-c"));
            assert_eq!(crossterm_key_name(ev(KeyCode::Char('K'), KeyModifiers::CONTROL | KeyModifiers::SHIFT, KeyEventKind::Press)).as_deref(), Some("ctrl-shift-k"));
            assert_eq!(crossterm_key_name(ev(KeyCode::Char('x'), KeyModifiers::CONTROL | KeyModifiers::ALT, KeyEventKind::Press)).as_deref(), Some("alt-ctrl-x"));
            assert_eq!(crossterm_key_name(ev(KeyCode::Char('s'), KeyModifiers::SUPER, KeyEventKind::Press)).as_deref(), Some("cmd-s"));
            assert_eq!(crossterm_key_name(ev(KeyCode::Char('P'), KeyModifiers::SUPER | KeyModifiers::SHIFT, KeyEventKind::Press)).as_deref(), Some("cmd-shift-p"));
            assert_eq!(crossterm_key_name(ev(KeyCode::Char('p'), KeyModifiers::SUPER | KeyModifiers::SHIFT, KeyEventKind::Press)).as_deref(), Some("cmd-shift-p"));
            assert_eq!(crossterm_key_name(ev(KeyCode::Char(' '), KeyModifiers::SUPER, KeyEventKind::Press)).as_deref(), Some("cmd-space"));
            assert_eq!(crossterm_key_name(ev(KeyCode::Char('x'), KeyModifiers::ALT | KeyModifiers::SUPER | KeyModifiers::CONTROL | KeyModifiers::SHIFT, KeyEventKind::Press)).as_deref(), Some("alt-cmd-ctrl-shift-x"));
            assert_eq!(crossterm_key_name(ev(KeyCode::Char('-'), KeyModifiers::CONTROL, KeyEventKind::Press)).as_deref(), Some("ctrl--"));
            assert_eq!(crossterm_key_name(ev(KeyCode::Char(' '), KeyModifiers::CONTROL, KeyEventKind::Press)).as_deref(), Some("ctrl-space"));
            assert_eq!(crossterm_key_name(ev(KeyCode::BackTab, KeyModifiers::SHIFT, KeyEventKind::Press)).as_deref(), Some("backtab"));
            assert_eq!(crossterm_key_name(ev(KeyCode::Tab, KeyModifiers::SHIFT, KeyEventKind::Press)).as_deref(), Some("backtab"));
            assert_eq!(crossterm_key_name(ev(KeyCode::Tab, KeyModifiers::CONTROL | KeyModifiers::SHIFT, KeyEventKind::Press)).as_deref(), Some("ctrl-shift-tab"));
            assert_eq!(crossterm_key_name(ev(KeyCode::Enter, KeyModifiers::NONE, KeyEventKind::Press)).as_deref(), Some("enter"));
            assert_eq!(crossterm_key_name(ev(KeyCode::Enter, KeyModifiers::CONTROL, KeyEventKind::Press)).as_deref(), Some("ctrl-enter"));
            assert_eq!(crossterm_key_name(ev(KeyCode::Enter, KeyModifiers::SUPER, KeyEventKind::Press)).as_deref(), Some("cmd-enter"));
            assert_eq!(crossterm_key_name(ev(KeyCode::Esc, KeyModifiers::NONE, KeyEventKind::Press)).as_deref(), Some("esc"));
            assert_eq!(crossterm_key_name(ev(KeyCode::F(1), KeyModifiers::NONE, KeyEventKind::Press)).as_deref(), Some("f1"));
            assert_eq!(crossterm_key_name(ev(KeyCode::F(12), KeyModifiers::NONE, KeyEventKind::Press)).as_deref(), Some("f12"));
            assert_eq!(crossterm_key_name(ev(KeyCode::F(13), KeyModifiers::NONE, KeyEventKind::Press)), None);
            assert_eq!(crossterm_key_name(ev(KeyCode::Char('j'), KeyModifiers::NONE, KeyEventKind::Repeat)).as_deref(), Some("j"));
            assert_eq!(crossterm_key_name(ev(KeyCode::Char('j'), KeyModifiers::NONE, KeyEventKind::Release)), None);
        }
      RS
      env = { "RUSTFLAGS" => ENV.fetch("RUSTFLAGS", "-Dwarnings") }
      out, err, st = Open3.capture3(env, "cargo", "test", "--locked", "--test", "crossterm_keys", chdir: dir)
      assert st.success?, "crossterm_keys test failed:\n#{out}\n#{err}"
    end
  end

  def test_edge_cases_compile_and_pass_under_locked_dwarnings
    skip "set RATATUI_CARGO=1 (make test-cargo) to run Cargo compilation and law tests" unless ENV["RATATUI_CARGO"] == "1"

    src = <<~'RBST'
      tui "edge_suite", backend: :buffer do
        model :Item, key: :id do
          field :id, :i64
          field :label, :string
        end

        state do
          list :items, of: :Item
          field :focus, :string, default: "normal"
          field :sel, :i64, default: -1
          field :tab, :i64, default: -1
          field :n, :i64, default: 10
          field :flag, :bool, default: true
          field :show_pop, :bool, default: false
        end

        on_start do
          @items << Item.new(id: 1, label: "alpha")
        end

        action :top_bump do
          if @flag
            x = @n + 1
            @n = x
          else
            x = @n - 1
            @n = x
          end
        end

        action :upper_g do
          @n = @n + 100
        end

        action :ctrl_dash do
          @n = @n - 10
        end

        action :lock_empty do
          @focus = "locked"
        end

        action :unlock do
          @focus = "normal"
        end

        action :toggle_pop do
          @show_pop = !@show_pop
        end

        action :quit do
          quit!
        end

        key "ctrl-c", :quit, always: true
        key "ctrl--", :ctrl_dash
        key "G", :upper_g
        key "g", :top_bump
        key "l", :lock_empty
        key "p", :toggle_pop

        keys in: :normal do
          key "u", :unlock
        end

        keys in: :locked, modal: true do
        end

        view :Main do
          vstack do
            pane title: "Empty", len: 3 do
            end
            tabs items: ["One", "Two"], selected: @tab, len: 1
            list items: @items, selected: @sel, len: 3 do |it|
              it.label
            end
            table items: @items, headers: ["ID", "Label"], widths: [len(4), fill(1)], selected: @sel, fill: 1 do |it|
              [it.id.to_s, it.label]
            end
            if @show_pop
              popup w: 20, h: 6, title: "Tiny" do
                text "hi"
              end
            end
          end
        end

        law :readonly_state_law do
          v = @n
          v == 10
        end

        law :non_modal_fallthrough_case_sensitivity_and_empty_modal_trap do
          press("g")
          press("G")
          press("ctrl--")
          step1 = @n == 101
          press("l")
          press("g")
          press("G")
          trapped = @focus == "locked" && @n == 101 && !quit?
          press("ctrl-c")
          step1 && trapped && quit?
        end

        action :ingest, raw: :string do
          raw.each_line do |line|
            if line.field_count("\t") >= 2
              @items << Item.new(id: line.split_field(0, "\t").to_i, label: line.split_field(1, "\t"))
            end
          end
        end

        action :ingest_rev, raw: :string do
          @items.clear
          raw.each_line_rev do |line|
            if line.field_count("\t") >= 2
              @items << Item.new(id: line.split_field(0, "\t").to_i, label: line.split_field(1, "\t"))
            end
          end
        end

        law :each_line_and_split_field_parse_tab_rows do
          ingest("2\tbeta\n3\tgamma")
          ok1 = @items.size == 3 && @items[2].label == "beta" && @items[3].label == "gamma" && "a\nb".line_count == 2
          ingest_rev("10\tfirst\n20\tsecond")
          ok1 && @items.at(0).id == 20 && @items.at(1).id == 10
        end

        law :tiny_screen_fixed_popup_and_oob_selected_do_not_panic do
          press("p")
          render(2, 2)
          screen.width == 2 && screen.height == 2
        end
      end
    RBST

    prog = RatatuiDsl.compile("edge_suite.rbst", text: src)
    Dir.mktmpdir do |dir|
      locked = RatatuiDsl.emit_crate(prog, "edge_suite.rbst", dir, require_lock: true)
      assert_equal ["--locked"], locked
      env = { "RUSTFLAGS" => ENV.fetch("RUSTFLAGS", "-Dwarnings") }
      out, err, st = Open3.capture3(env, "cargo", "test", "--locked", chdir: dir)
      assert st.success?, "edge_suite cargo test failed:\n#{out}\n#{err}"
    end
  end

  def test_rust_file_binding_compiles_and_passes_under_locked_dwarnings
    skip "set RATATUI_CARGO=1 (make test-cargo) to run cargo tests" unless ENV["RATATUI_CARGO"] == "1"

    Dir.mktmpdir do |dir|
      bdir = File.join(dir, "bindings")
      Dir.mkdir(bdir)
      File.write(File.join(bdir, "math_rt.rs"), <<~RUST)
        pub fn add(a: i64, b: i64) -> i64 {
            a + b
        }

        pub fn badge(label: &str, value: i64) -> String {
            format!("[{label}:{value}]")
        }
      RUST
      File.write(File.join(bdir, "math.rb"), <<~'RUBY')
        module MathMod
          extend T::Sig
          extend R2rCore::BindingDsl

          rust_file "math_rt.rs", as: :math_rt

          rust "math_rt::add(a, b)"
          sig { params(a: I64, b: I64).returns(I64) }
          def self.add(a, b) = a + b

          rust "math_rt::badge(label, value)"
          sig { params(label: String, value: I64).returns(String) }
          def self.badge(label, value) = "[#{label}:#{value}]"

          example :add, 19, 23, expect: 42
          example :badge, "sum", 42, expect: "[sum:42]"
        end
      RUBY

      main = File.join(dir, "app.rbst")
      File.write(main, <<~'RBST')
        tui "rust_file_standalone" do
          use_bindings :math

          state do
            field :total, :i64, default: 0
            field :banner, :string, default: ""
          end

          on_start do
            @total = MathMod.add(19, 23)
            @banner = MathMod.badge("sum", @total)
          end

          action :bump do
            @total = MathMod.add(@total, 1)
            @banner = MathMod.badge("sum", @total)
          end

          key "+", :bump

          view :Main do
            text "Result: #{@banner}"
          end

          law :rust_file_binding_evaluates_in_state_and_view do
            start_ok = @total == 42 && @banner == "[sum:42]"
            press("+")
            render(30, 3)
            start_ok && @total == 43 && screen.contains?("Result: [sum:43]")
          end
        end
      RBST

      prog = RatatuiDsl.compile(main)
      out = File.join(dir, "crate")
      locked = RatatuiDsl.emit_crate(prog, main, out, require_lock: true)
      assert_equal ["--locked"], locked

      env = { "RUSTFLAGS" => ENV.fetch("RUSTFLAGS", "-Dwarnings") }
      t_out, t_err, t_st = Open3.capture3(env, "cargo", "test", "--locked", chdir: out)
      assert t_st.success?, "rust_file standalone cargo test failed:\n#{t_out}\n#{t_err}"
      assert_includes t_out, "math_mod_add_example_1 ... ok"
      assert_includes t_out, "math_mod_badge_example_2 ... ok"
      assert_includes t_out, "rust_file_binding_evaluates_in_state_and_view ... ok"

      b_out, b_err, b_st = Open3.capture3(env, "cargo", "build", "--locked", "-q", chdir: out)
      assert b_st.success?, "rust_file standalone cargo build failed:\n#{b_out}\n#{b_err}"

      bin = RatatuiDsl.binary_path(out, prog.app.name)
      s_out, s_err, s_st = Open3.capture3(bin, "--shot", "30x3")
      assert s_st.success?, "rust_file standalone --shot failed:\n#{s_err}"
      assert_includes s_out, "Result: [sum:42]"
    end
  end
end
