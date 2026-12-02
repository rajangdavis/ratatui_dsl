# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "tmpdir"
require "ratatui_dsl"

# Pure scalar bindings via `use_bindings :name`, including the shared vetted UI-safe jiff binding
# (r2r-core/lib/r2r_core/bindings/jiff_ui.rb) and local bindings/*.rb files.
class TestJiffBinding < Minitest::Test
  def test_use_bindings_jiff_compiles_without_local_bindings_dir_and_emits_wrappers_examples_and_laws
    Dir.mktmpdir do |dir|
      main = File.join(dir, "clock.rbst")
      File.write(main, <<~'RBST')
        tui "clock" do
          use_bindings :jiff

          state do
            field :fixed_ms, :i64, default: 1704067200000
            field :stamp, :string, default: ""
            field :next_day, :string, default: ""
            field :tick_label, :string, default: ""
            derive :is_utc_valid, :bool do
              Jiff.valid_timezone("UTC")
            end
          end

          on_start do
            ms = Jiff.clock_ms(@fixed_ms)
            @stamp = Jiff.format_timestamp_rfc3339(ms)
            @next_day = Jiff.date_add_days("2024-02-28", 1)
          end

          on_tick every: 500 do
            @tick_label = Jiff.zoned_iso(@fixed_ms, "UTC")
          end

          action :set_epoch, ms: :i64 do
            @fixed_ms = ms
            @stamp = Jiff.format_timestamp_rfc3339(Jiff.clock_ms(ms))
          end

          view :Main do
            vstack do
              text "Now: #{@stamp}"
              text "Next: #{Jiff.date_add_days("2024-02-28", 1)}"
              text "Dur: #{Jiff.format_duration_secs(3661)}"
            end
          end

          law :deterministic_jiff_formatting do
            ms = Jiff.clock_ms(1704067200000)
            rfc = Jiff.format_timestamp_rfc3339(ms)
            leap = Jiff.date_add_days("2024-02-28", 1)
            @stamp == rfc && leap == "2024-02-29" && @is_utc_valid
          end
        end
      RBST

      prog = RatatuiDsl.compile(main)
      assert_equal ["Jiff"], prog.app.bindings.keys
      assert_equal prog.app.bindings, prog.bindings

      files = RatatuiDsl::Emit.files(prog, main)
      assert_includes files["Cargo.toml"], 'jiff = "0.2"'

      lib = files["src/lib.rs"]
      assert_includes lib, "pub fn jiff_now_ms() -> i64"
      assert_includes lib, "pub fn jiff_clock_ms(fixed_ms: i64) -> i64"
      assert_includes lib, "pub fn jiff_format_timestamp_rfc3339(ms: i64) -> String"
      assert_includes lib, "pub fn jiff_zoned_iso(ms: i64, tz: &str) -> String"
      assert_includes lib, "pub fn jiff_date_add_days(iso_date: &str, days: i64) -> String"
      assert_includes lib, "pub fn jiff_valid_timezone(name: &str) -> bool"
      assert_includes lib, "mod binding_examples {"
      assert_includes lib, "fn jiff_clock_ms_example_1()"
      assert_includes lib, "jiff_clock_ms(1704067200000i64)"
      assert_includes lib, "jiff_format_timestamp_rfc3339("
      assert_includes lib, 'jiff_date_add_days(&String::from("2024-02-28"), 1i64)'
      assert_includes lib, "fn deterministic_jiff_formatting("

      part = RatatuiDsl::Emit.part(prog, main, composed: true)
      assert_equal '"0.2"', part.deps["jiff"]
      assert_includes part.source, "pub fn jiff_clock_ms(fixed_ms: i64) -> i64"
      refute_includes part.source, "crate::jiff_"

      rbi = RatatuiDsl::Rbi.generate([main])
      assert_empty Prism.parse(rbi).errors
      assert_includes rbi, "module Jiff"
      assert_includes rbi, "def self.clock_ms(fixed_ms); end"
      assert_includes rbi, "def self.format_timestamp_rfc3339(ms); end"
    end
  end

  def test_use_bindings_works_inside_fragment_and_emit_crate_warns_when_unvetted
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "time_part.rbst"), <<~'RBST')
        fragment dsl: :tui do
          use_bindings :jiff

          state do
            field :ts, :string, default: ""
          end

          action :mark do
            @ts = Jiff.format_timestamp_rfc3339(0)
          end
        end
      RBST

      main = File.join(dir, "app.rbst")
      File.write(main, <<~'RBST')
        tui "frag_jiff" do
          require_relative "time_part"

          view :Main do
            text @ts
          end
        end
      RBST

      prog = RatatuiDsl.compile(main)
      assert_equal ["Jiff"], prog.app.bindings.keys

      out = File.join(dir, "out")
      flags = nil
      _stdout, stderr = capture_io do
        flags = RatatuiDsl.emit_crate(prog, main, out, require_lock: true)
      end
      assert File.file?(File.join(out, "Cargo.toml"))
      assert_includes File.read(File.join(out, "Cargo.toml")), 'jiff = "0.2"'
      if RatatuiDsl::Lockfile.parse(File.read(RatatuiDsl::Emit::VETTED_LOCK)).any? { |p| p["name"] == "jiff" }
        assert_equal ["--locked"], flags
      else
        assert_equal [], flags
        assert_includes stderr, "jiff"
      end
    end
  end

  def test_local_bindings_work_and_override_shared_kernel_binding
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "bindings"))
      FileUtils.mkdir_p(File.join(dir, "local_crate"))
      File.write(File.join(dir, "local_crate", "Cargo.toml"), "[package]\nname = \"local_crate\"\n")

      File.write(File.join(dir, "bindings", "jiff.rb"), <<~'RUBY')
        module Jiff
          extend T::Sig
          extend RatatuiDsl::BindingDsl

          crate "local_crate", path: "../local_crate"

          rust 'String::from("LOCAL_JIFF")'
          sig { params(ms: I64).returns(String) }
          def self.local_label(ms) = "LOCAL_JIFF"

          example :local_label, 42, expect: "LOCAL_JIFF"
        end
      RUBY

      main = File.join(dir, "override.rbst")
      File.write(main, <<~'RBST')
        tui "override_jiff" do
          use_bindings :jiff

          state do
            field :label, :string, default: ""
          end

          action :mark do
            @label = Jiff.local_label(42)
          end

          view :Main do
            text @label
          end
        end
      RBST

      prog = RatatuiDsl.compile(main)
      files = RatatuiDsl::Emit.files(prog, main)
      assert_match(%r{^local_crate = { path = "/.*/local_crate" }$}, files["Cargo.toml"])
      refute_includes files["Cargo.toml"], 'jiff = "0.2"'
      assert_includes files["src/lib.rs"], "pub fn jiff_local_label(ms: i64) -> String"
      refute_includes files["src/lib.rs"], "pub fn jiff_clock_ms("
    end
  end

  def test_refusals_for_missing_binding_unknown_method_wrong_arity_wrong_type_and_bare_stmt
    err_missing = assert_raises(RatatuiDsl::CompileError) do
      RatatuiDsl.compile("t.rbst", text: <<~'RBST')
        tui "t" do
          use_bindings :no_such_binding
          view :Main do
            text "x"
          end
        end
      RBST
    end
    assert_includes err_missing.message, "no binding named no_such_binding"

    err_method = assert_raises(RatatuiDsl::CompileError) do
      RatatuiDsl.compile("t.rbst", text: <<~'RBST')
        tui "t" do
          use_bindings :jiff
          state do
            field :s, :string, default: ""
          end
          action :go do
            @s = Jiff.date_add_day("2024-01-01", 1)
          end
          view :Main do
            text @s
          end
        end
      RBST
    end
    assert_includes err_method.message, "has no method `date_add_day`"
    assert_includes err_method.message, "date_add_days"

    err_arity = assert_raises(RatatuiDsl::CompileError) do
      RatatuiDsl.compile("t.rbst", text: <<~'RBST')
        tui "t" do
          use_bindings :jiff
          state do
            field :s, :string, default: ""
          end
          action :go do
            @s = Jiff.date_add_days("2024-01-01")
          end
          view :Main do
            text @s
          end
        end
      RBST
    end
    assert_includes err_arity.message, "takes 2 argument(s), got 1"

    err_type = assert_raises(RatatuiDsl::CompileError) do
      RatatuiDsl.compile("t.rbst", text: <<~'RBST')
        tui "t" do
          use_bindings :jiff
          state do
            field :s, :string, default: ""
          end
          action :go do
            @s = Jiff.format_timestamp_rfc3339("not_i64")
          end
          view :Main do
            text @s
          end
        end
      RBST
    end
    assert_includes err_type.message, "expected i64, got string"

    err_stmt = assert_raises(RatatuiDsl::CompileError) do
      RatatuiDsl.compile("t.rbst", text: <<~'RBST')
        tui "t" do
          use_bindings :jiff
          action :go do
            Jiff.clock_ms(0)
          end
          view :Main do
            text "x"
          end
        end
      RBST
    end
    assert_includes err_stmt.message, "pure binding returning a value"

    err_dup = assert_raises(RatatuiDsl::CompileError) do
      RatatuiDsl.compile("t.rbst", text: <<~'RBST')
        tui "t" do
          use_bindings :jiff
          use_bindings :jiff
          view :Main do
            text "x"
          end
        end
      RBST
    end
    assert_includes err_dup.message, "already loaded"

    err_model = assert_raises(RatatuiDsl::CompileError) do
      RatatuiDsl.compile("t.rbst", text: <<~'RBST')
        tui "t" do
          use_bindings :jiff
          model :Jiff, key: :id do
            field :id, :i64
          end
          view :Main do
            text "x"
          end
        end
      RBST
    end
    assert_includes err_model.message, "collides with binding module `Jiff`"
  end
end
