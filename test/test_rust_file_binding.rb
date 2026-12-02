# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "tmpdir"
require "ratatui_dsl"

class TestRustFileBinding < Minitest::Test
  HELPER_RS = <<~'RUST'
    pub fn greet(who: &str, count: i64) -> String {
        format!("hi {who} #{count}")
    }
  RUST

  HELPER_RB = <<~'RUBY'
    module Helper
      extend T::Sig
      extend R2rCore::BindingDsl

      rust_file "helper_rt.rs", as: :helper_rt

      rust "helper_rt::greet(who, count)"
      sig { params(who: String, count: I64).returns(String) }
      def self.greet(who, count) = "hi #{who} ##{count}"

      example :greet, "raj", 3, expect: "hi raj #3"
    end
  RUBY

  APP_RBST = <<~'RBST'
    tui "rust_file_demo" do
      use_bindings :helper

      state do
        field :msg, :string, default: ""
      end

      on_start do
        @msg = Helper.greet("raj", 3)
      end

      view :Main do
        text @msg
      end

      law :uses_helper_binding do
        @msg == "hi raj #3"
      end
    end
  RBST

  def test_r2r_core_binding_dsl_rust_file_is_inert_noop
    mod = Module.new { extend R2rCore::BindingDsl }
    assert_nil mod.rust_file("helper_rt.rs", as: :helper_rt)
  end

  def test_valid_rust_file_standalone_and_composed_emit
    Dir.mktmpdir do |dir|
      bdir = File.join(dir, "bindings")
      FileUtils.mkdir_p(bdir)
      rs_path = File.join(bdir, "helper_rt.rs")
      File.write(rs_path, HELPER_RS)
      File.write(File.join(bdir, "helper.rb"), HELPER_RB)
      main = File.join(dir, "app.rbst")
      File.write(main, APP_RBST)

      prog = RatatuiDsl.compile(main)
      binding = prog.app.bindings.fetch("Helper")
      assert_equal [[File.expand_path(rs_path), "helper_rt"]], binding.rust_files

      # Standalone Emit.files includes src/helper_rt.rs and pub mod helper_rt; before wrappers.
      files = RatatuiDsl::Emit.files(prog, main)
      assert_equal HELPER_RS, files["src/helper_rt.rs"]
      lib = files["src/lib.rs"]
      mod_decl = "/// From a binding's `rust_file`.
pub mod helper_rt;"
      assert_includes lib, mod_decl
      assert_operator lib.index(mod_decl), :<, lib.index("pub fn helper_greet(")
      assert_includes lib, "helper_rt::greet(who, count)"

      # Composed Emit.part carries files["helper_rt.rs"] and pub mod helper_rt; in part.source.
      part = RatatuiDsl::Emit.part(prog, main, composed: true)
      assert_equal({ "helper_rt.rs" => HELPER_RS }, part.files)
      assert_includes part.source, mod_decl
      assert_includes part.source, "pub fn helper_greet("
    end
  end

  def test_rust_file_reads_from_lsp_sources_without_files_on_disk
    Dir.mktmpdir do |dir|
      main = File.join(dir, "app.rbst")
      rb_path = File.join(dir, "bindings", "helper.rb")
      rs_path = File.join(dir, "bindings", "helper_rt.rs")

      RatatuiDsl::Lsp::Sources.with_all(rb_path => HELPER_RB, rs_path => HELPER_RS) do
        prog = RatatuiDsl.compile(main, text: APP_RBST)
        files = RatatuiDsl::Emit.files(prog, main)
        assert_equal HELPER_RS, files["src/helper_rt.rs"]
        assert_includes files["src/lib.rs"], "pub mod helper_rt;"

        part = RatatuiDsl::Emit.part(prog, main, composed: true)
        assert_equal({ "helper_rt.rs" => HELPER_RS }, part.files)
      end
    end
  end

  def test_refusals_for_missing_file_bad_name_bad_args_reserved_and_duplicates
    # 1. Missing file
    err_missing = compile_with_binding(<<~'RUBY')
      module Helper
        extend T::Sig
        extend R2rCore::BindingDsl
        rust_file "missing.rs", as: :missing_rt
        rust "missing_rt::f()"
        sig { returns(I64) }
        def self.f = 1
      end
    RUBY
    assert_includes err_missing.message, "there is no"
    assert_includes err_missing.message, "missing.rs"

    # 2. Non-plain filename (path traversal / subdir / non-.rs)
    err_path = compile_with_binding(<<~'RUBY', create_files: { "helper_rt.rs" => HELPER_RS })
      module Helper
        extend T::Sig
        extend R2rCore::BindingDsl
        rust_file "../helper_rt.rs", as: :helper_rt
        rust "1"
        sig { returns(I64) }
        def self.f = 1
      end
    RUBY
    assert_includes err_path.message, "not a plain file name"

    # 3. Bad as: module name (not snake_case)
    err_mod = compile_with_binding(<<~'RUBY', create_files: { "helper_rt.rs" => HELPER_RS })
      module Helper
        extend T::Sig
        extend R2rCore::BindingDsl
        rust_file "helper_rt.rs", as: :HelperRt
        rust "1"
        sig { returns(I64) }
        def self.f = 1
      end
    RUBY
    assert_includes err_mod.message, "snake_case"

    # 4. Bad argument shape (missing as:, non-symbol as:, wrong arg count)
    err_kw = compile_with_binding(<<~'RUBY', create_files: { "helper_rt.rs" => HELPER_RS })
      module Helper
        extend T::Sig
        extend R2rCore::BindingDsl
        rust_file "helper_rt.rs", as: "helper_rt"
        rust "1"
        sig { returns(I64) }
        def self.f = 1
      end
    RUBY
    assert_includes err_kw.message, 'rust_file "name.rs", as: :module'

    err_arity = compile_with_binding(<<~'RUBY', create_files: { "helper_rt.rs" => HELPER_RS })
      module Helper
        extend T::Sig
        extend R2rCore::BindingDsl
        rust_file "helper_rt.rs"
        rust "1"
        sig { returns(I64) }
        def self.f = 1
      end
    RUBY
    assert_includes err_arity.message, 'rust_file "name.rs", as: :module'

    # 5. Reserved module names (lib, main, Rust keyword)
    %w[lib main fn].each do |reserved|
      err_res = compile_with_binding(<<~RUBY, create_files: { "helper_rt.rs" => HELPER_RS })
        module Helper
          extend T::Sig
          extend R2rCore::BindingDsl
          rust_file "helper_rt.rs", as: :#{reserved}
          rust "1"
          sig { returns(I64) }
          def self.f = 1
        end
      RUBY
      assert_includes err_res.message, "reserved"
    end

    # 6. Duplicate module name within one binding file
    err_dup = compile_with_binding(<<~'RUBY', create_files: { "a.rs" => "", "b.rs" => "" })
      module Helper
        extend T::Sig
        extend R2rCore::BindingDsl
        rust_file "a.rs", as: :shared_rt
        rust_file "b.rs", as: :shared_rt
        rust "1"
        sig { returns(I64) }
        def self.f = 1
      end
    RUBY
    assert_includes err_dup.message, "module `shared_rt` is named twice"
  end

  def test_duplicate_rust_file_module_across_two_bindings_is_refused
    Dir.mktmpdir do |dir|
      bdir = File.join(dir, "bindings")
      FileUtils.mkdir_p(bdir)
      File.write(File.join(bdir, "a_rt.rs"), "pub fn a() -> i64 { 1 }
")
      File.write(File.join(bdir, "b_rt.rs"), "pub fn b() -> i64 { 2 }
")
      File.write(File.join(bdir, "alpha.rb"), <<~'RUBY')
        module Alpha
          extend T::Sig
          extend R2rCore::BindingDsl
          rust_file "a_rt.rs", as: :clash_rt
          rust "clash_rt::a()"
          sig { returns(I64) }
          def self.a = 1
        end
      RUBY
      File.write(File.join(bdir, "beta.rb"), <<~'RUBY')
        module Beta
          extend T::Sig
          extend R2rCore::BindingDsl
          rust_file "b_rt.rs", as: :clash_rt
          rust "clash_rt::b()"
          sig { returns(I64) }
          def self.b = 2
        end
      RUBY
      main = File.join(dir, "app.rbst")
      File.write(main, <<~'RBST')
        tui "clash" do
          use_bindings :alpha
          use_bindings :beta
          view :Main do
            text "#{Alpha.a} #{Beta.b}"
          end
        end
      RBST

      prog = RatatuiDsl.compile(main)
      err = assert_raises(RatatuiDsl::CompileError) { RatatuiDsl::Emit.files(prog, main) }
      assert_includes err.message, "clash_rt"
      assert_includes err.message, "already declared by binding"

      err_part = assert_raises(RatatuiDsl::CompileError) { RatatuiDsl::Emit.part(prog, main, composed: true) }
      assert_includes err_part.message, "clash_rt"
    end
  end

  private

  def compile_with_binding(binding_src, create_files: {})
    Dir.mktmpdir do |dir|
      bdir = File.join(dir, "bindings")
      FileUtils.mkdir_p(bdir)
      create_files.each { |name, body| File.write(File.join(bdir, name), body) }
      File.write(File.join(bdir, "helper.rb"), binding_src)
      main = File.join(dir, "app.rbst")
      File.write(main, <<~'RBST')
        tui "t" do
          use_bindings :helper
          view :Main do
            text "x"
          end
        end
      RBST
      assert_raises(RatatuiDsl::CompileError) { RatatuiDsl.compile(main) }
    end
  end
end
