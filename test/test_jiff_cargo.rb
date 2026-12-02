# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "tmpdir"
require "ratatui_dsl"

# Compiles and executes r2r-core/lib/r2r_core/bindings/jiff_ui.rb (all 15 functions + all 21
# binding_examples tests + TUI laws) under real rustc with -Dwarnings and #![forbid(unsafe_code)].
#
#   ruby -Ilib -Itest test/test_jiff_cargo.rb             # fast: skips cargo
#   RATATUI_CARGO=1 ruby -Ilib -Itest test/test_jiff_cargo.rb
class TestJiffCargo < Minitest::Test
  JIFF_TUI = <<~'RBST'
    tui "jiff_ui_check" do
      use_bindings :jiff

      state do
        field :fixed_ms, :i64, default: 1704067200000
        field :stamp, :string, default: ""
        field :next_day, :string, default: ""
        derive :utc_valid, :bool do
          Jiff.valid_timezone("UTC")
        end
      end

      on_start do
        ms = Jiff.clock_ms(@fixed_ms)
        @stamp = Jiff.format_timestamp_rfc3339(ms)
        @next_day = Jiff.date_add_days("2024-02-28", 1)
      end

      view :Main do
        vstack do
          text "Stamp: #{@stamp}"
          text "Next: #{@next_day}"
        end
      end

      law :deterministic_jiff_ui_formatting do
        ms = Jiff.clock_ms(1704067200000)
        rfc = Jiff.format_timestamp_rfc3339(ms)
        http = Jiff.format_httpdate(0)
        leap = Jiff.date_add_days("2024-02-28", 1)
        @stamp == rfc &&
          http == "Thu, 01 Jan 1970 00:00:00 GMT" &&
          leap == "2024-02-29" &&
          Jiff.date_days_between("2024-01-01", "2024-01-31") == 30 &&
          Jiff.date_is_leap_year(2024) &&
          !Jiff.date_is_leap_year(2023) &&
          Jiff.date_weekday("2024-01-01") == 1 &&
          Jiff.format_duration_secs(3661) == "PT1H1M1S" &&
          Jiff.tz_offset_secs(0, "UTC") == 0 &&
          @utc_valid
      end
    end
  RBST

  def test_cargo_compiles_and_runs_jiff_ui_examples_and_laws_under_dwarnings
    skip "set RATATUI_CARGO=1 (make test-jiff-cargo) to compile and test jiff_ui.rb with rustc" unless ENV["RATATUI_CARGO"] == "1"

    Dir.mktmpdir("ratatui_jiff_cargo") do |dir|
      path = File.join(dir, "clock.rbst")
      File.write(path, JIFF_TUI)
      prog = RatatuiDsl.compile(path)

      out = File.join(dir, "crate")
      locked = RatatuiDsl.emit_crate(prog, path, out, require_lock: true)
      env = {
        "RUSTFLAGS" => ENV.fetch("RUSTFLAGS", "-Dwarnings"),
        "CARGO_TARGET_DIR" => ENV.fetch("CARGO_TARGET_DIR", File.expand_path("../target", __dir__))
      }

      test_out, test_err, st0 = Open3.capture3(env, "cargo", "test", *locked, chdir: out)
      assert st0.success?, "cargo test failed:\n#{test_out}\n#{test_err}"
      # 21 binding_examples tests + at least 1 law test
      m = test_out.match(/test result: ok\. (\d+) passed/)
      refute_nil m, "expected passing cargo test summary:\n#{test_out}"
      assert_operator m[1].to_i, :>=, 22, "expected >= 22 passing tests (21 binding_examples + laws):\n#{test_out}"

      build_out, build_err, st1 = Open3.capture3(env, "cargo", "build", "--quiet", *locked, chdir: out)
      assert st1.success?, "cargo build failed:\n#{build_out}\n#{build_err}"

      bin = RatatuiDsl.binary_path(out, prog.app.name)
      shot_out, shot_err, st2 = Open3.capture3(bin, "--shot", "60x6")
      assert st2.success?, "--shot failed:\n#{shot_err}"
      assert_includes shot_out, "Stamp: 2024-01-01T00:00:00Z"
      assert_includes shot_out, "Next: 2024-02-29"
    end
  end
end
