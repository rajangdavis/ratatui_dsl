# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "tmpdir"

# Tests R2rCore::Compose integration for `part :board, dsl: :tui` connected to an `rmcp_dsl` MCP server.
class TestCompose < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  R2R = File.expand_path("../../r2r-core/exe/r2r", __dir__)
  RMCP_LIB = File.expand_path("../../rmcp_dsl/lib", __dir__)
  LIBS = [File.join(ROOT, "lib"), RMCP_LIB].flat_map { |l| ["-I", l] }
  FIXTURE = File.join(ROOT, "test/fixtures/connect")

  def test_r2r_compose_emits_async_mcp_effect_bridge_and_crossterm_loop
    skip "sibling rmcp_dsl checkout required" unless File.directory?(RMCP_LIB)

    Dir.mktmpdir do |dir|
      out = File.join(dir, "desk_tui")
      _, err, st = Open3.capture3("ruby", *LIBS, R2R, "build", "app.rbst", "--emit-only", "-o", out, chdir: FIXTURE)
      assert st.success?, "r2r build --emit-only failed:\n#{err}"

      main = File.read(File.join(out, "src/main.rs"))
      assert_match(/^mod board;$/, main)
      assert_match(/^mod notes;$/, main)
      assert_match(/^mod notes_client;$/, main)
      assert_includes main, "board::run()"

      board = File.read(File.join(out, "src/board.rs"))
      assert_includes board, "#![forbid(unsafe_code)]"
      assert_includes board, "pub enum Effect {"
      assert_includes board, "NotesGreet(String, i64, NotesGreetThen, Option<NotesGreetThen>),"
      assert_includes board, "NotesTag(Vec<String>, Vec<i64>, NotesTagThen, Option<NotesTagThen>),"
      assert_includes board, "NotesPing(NotesPingThen, Option<NotesPingThen>),"
      assert_includes board, "NotesRuns(Option<i64>, Option<String>, NotesRunsThen, Option<NotesRunsThen>),"
      assert_includes board, "pub fn spawn_effect("
      assert_includes board, "crate::notes_client::greet(a0, a1).await"
      assert_includes board, "crate::notes_client::tag(a0, a1).await"
      assert_includes board, "crate::notes_client::ping().await"
      assert_includes board, "crate::notes_client::runs(a0, a1).await"
      assert_includes board, "tokio::sync::mpsc::unbounded_channel::<EffectResult>()"
      assert_includes board, "let mut dirty = true;"
      assert_includes board, "if dirty {\n            terminal.draw(|frame| {"
      assert_includes board, "if received {\n            dirty = true;\n        }"
      assert_includes board, "state.dispatch_key(&name);\n                            dirty = true;"
      assert_includes board, "crossterm::event::Event::Resize(_, _) => {\n                        dirty = true;\n                    }"
      assert_includes board, "if state.__quit || !crossterm::event::poll(std::time::Duration::ZERO)? {\n                    break;\n                }"
      assert_includes board, "if !state.__quit && last_tick.elapsed() >= tick_dur {\n            last_tick = std::time::Instant::now();\n            state.tick();\n            dirty = true;"
      assert_includes board, "impl Drop for TerminalGuard"
      assert_includes board, "pub fn crossterm_key_name("
      assert_includes board, "pub fn run() -> std::process::ExitCode"
      assert_includes board, "crate::notes_client::set_addr(notes_addr);"
      assert_includes board, '"--notes-addr"'
      refute_includes board, "fn main()"

      toml = File.read(File.join(out, "Cargo.toml"))
      assert_includes toml, "ratatui-core ="
      assert_includes toml, "ratatui-widgets ="
      assert_includes toml, "crossterm ="
      assert_includes toml, "ratatui-crossterm ="
      assert_match(/^tokio = .*"net"/, toml)
    end
  end

  def test_standalone_check_discovers_connected_mcp_operations_from_compose_beside
    skip "sibling rmcp_dsl checkout required" unless File.directory?(RMCP_LIB)

    out, err, st = Open3.capture3("ruby", *LIBS, File.join(ROOT, "exe/ratatui_dsl"), "check", File.join(FIXTURE, "board.rbst"))
    assert st.success?, "standalone check failed:\n#{err}"
    assert_includes out, "board.rbst: ok"
  end

  def test_composed_binary_compiles_and_passes_laws_and_shot
    skip "set RATATUI_CARGO=1 (make test-compose) to compile composed binary" unless ENV["RATATUI_CARGO"] == "1"
    skip "sibling rmcp_dsl checkout required" unless File.directory?(RMCP_LIB)

    Dir.mktmpdir do |dir|
      out = File.join(dir, "desk_tui")
      _, err, st = Open3.capture3("ruby", *LIBS, R2R, "build", "app.rbst", "--emit-only", "-o", out, chdir: FIXTURE)
      assert st.success?, "r2r build --emit-only failed:\n#{err}"

      # Verify the composed crate compiles cleanly and passes board's headless sent? laws!
      test_out, test_err, test_st = Open3.capture3("cargo", "test", "board::laws", chdir: out)
      assert test_st.success?, "cargo test board::laws failed:\n#{test_out}\n#{test_err}"
      assert_includes test_out, "on_start_and_key_queue_mcp_effects ... ok"

      build_out, build_err, build_st = Open3.capture3("cargo", "build", "-q", chdir: out)
      assert build_st.success?, "cargo build failed:\n#{build_out}\n#{build_err}"

      target = ENV["CARGO_TARGET_DIR"] || File.join(out, "target")
      shot_out, shot_err, shot_st = Open3.capture3(File.join(target, "debug", "desk_tui"), "--shot", "40x8")
      assert shot_st.success?, "--shot on composed binary failed:\n#{shot_err}"
      assert_includes shot_out, "Board"
      assert_includes shot_out, "Reply:"
    end
  end

  def test_composed_tui_with_rust_file_binding_emits_and_passes_locked_cargo_test
    Dir.mktmpdir do |dir|
      bdir = File.join(dir, "bindings")
      Dir.mkdir(bdir)
      File.write(File.join(bdir, "helper_rt.rs"), <<~RUST)
        pub fn format_tag(prefix: &str, count: i64) -> String {
            format!("{prefix}={count}")
        }
      RUST
      File.write(File.join(bdir, "helper.rb"), <<~'RUBY')
        module Helper
          extend T::Sig
          extend R2rCore::BindingDsl

          rust_file "helper_rt.rs", as: :helper_rt

          rust "helper_rt::format_tag(prefix, count)"
          sig { params(prefix: String, count: I64).returns(String) }
          def self.format_tag(prefix, count) = "#{prefix}=#{count}"

          example :format_tag, "ok", 7, expect: "ok=7"
        end
      RUBY
      File.write(File.join(dir, "board.rbst"), <<~'RBST')
        tui "board" do
          use_bindings :helper

          state do
            field :label, :string, default: ""
          end

          on_start do
            @label = Helper.format_tag("ok", 7)
          end

          view :Main do
            text "Tag: #{@label}"
          end

          law :composed_rust_file_works do
            render(30, 3)
            @label == "ok=7" && screen.contains?("Tag: ok=7")
          end
        end
      RBST
      File.write(File.join(dir, "app.rbst"), <<~'RBST')
        compose :helper_composed do
          part :board, dsl: :tui
          output :binary do
            entry :board
          end
        end
      RBST

      out = File.join(dir, "out")
      vetted_lock = File.join(ROOT, "lib/ratatui_dsl/vetted/Cargo.lock")
      build_env = { "R2R_LOCK" => vetted_lock }
      _, err, st = Open3.capture3(build_env, "ruby", *LIBS, R2R, "build", "app.rbst", "--emit-only", "-o", out, chdir: dir)
      assert st.success?, "r2r build --emit-only failed:\n#{err}"

      assert File.file?(File.join(out, "src/board/helper_rt.rs")), "expected src/board/helper_rt.rs"
      assert File.file?(File.join(out, "Cargo.lock")), "expected pinned Cargo.lock"
      board_rs = File.read(File.join(out, "src/board.rs"))
      assert_includes board_rs, "pub mod helper_rt;"
      assert_includes board_rs, "helper_rt::format_tag(prefix, count)"

      next unless ENV["RATATUI_CARGO"] == "1"

      cargo_env = { "RUSTFLAGS" => ENV.fetch("RUSTFLAGS", "-Dwarnings") }
      t_out, t_err, t_st = Open3.capture3(cargo_env, "cargo", "test", "--locked", chdir: out)
      assert t_st.success?, "composed rust_file cargo test --locked failed:\n#{t_out}\n#{t_err}"
      assert_includes t_out, "helper_format_tag_example_1 ... ok"
      assert_includes t_out, "composed_rust_file_works ... ok"

      b_out, b_err, b_st = Open3.capture3(cargo_env, "cargo", "build", "--locked", "-q", chdir: out)
      assert b_st.success?, "composed rust_file cargo build --locked failed:\n#{b_out}\n#{b_err}"

      target = ENV["CARGO_TARGET_DIR"] || File.join(out, "target")
      s_out, s_err, s_st = Open3.capture3(File.join(target, "debug", "helper_composed"), "--shot", "30x3")
      assert s_st.success?, "composed rust_file --shot failed:\n#{s_err}"
      assert_includes s_out, "Tag: ok=7"
    end
  end
end
