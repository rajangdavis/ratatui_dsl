# frozen_string_literal: true

require "r2r_core/binding_dsl"

module RatatuiDsl
  BindingDsl = R2rCore::BindingDsl

  # A pure scalar binding is a trusted Ruby file in a bindings/ folder next to the app file
  # that uses it (`use_bindings :hex` loads bindings/hex.rb), or a shared vetted UI binding
  # shipped in r2r-core (`use_bindings :jiff` falls back to `R2rCore.shared_binding_path(name, ui: true)`).
  #
  # The compiler only PARSES these files with Prism; it never executes them.
  module Bindings
    TYPES = { "String" => :string, "Float" => :f64, "I64" => :i64, "T::Boolean" => :bool }.freeze
    NAME = /\A[a-z][a-z0-9_]*\z/

    Fn = Struct.new(:name, :params, :returns, :rust, :node, keyword_init: true)

    # `rust_files`: [[abs_path, module_name]] from `rust_file "helper.rs", as: :helper_rt`, copied
    # into the generated crate as `pub mod helper_rt;`.
    BindingFile = Struct.new(:name, :module_name, :path, :crates, :fns, :examples, :rust_files, keyword_init: true) do
      # jiff_clock_ms for Jiff.clock_ms: the Rust wrapper function emitted in src/lib.rs.
      def wrapper(fn) = "#{RatatuiDsl.snake(module_name)}_#{fn.name}"
    end

    def self.dir_for(app_path) = File.join(File.dirname(File.expand_path(app_path)), "bindings")

    def self.load(name, root:)
      name_s = name.to_s
      path = File.join(root, "#{name_s}.rb")
      unless File.file?(path) || Lsp::Sources[path]
        shared = R2rCore.shared_binding_path(name_s, ui: true)
        if shared
          path = shared
        else
          where = File.directory?(root) ? "#{root} has no #{name_s}.rb" : "there is no bindings/ folder next to the app file (expected #{root})"
          msg = "no binding named #{name_s}: #{where}; use_bindings :#{name_s} loads bindings/#{name_s}.rb from the same directory as the file that uses it"
          raise CompileError.new(msg, diagnostics: [R2rCore::Diagnostic.new(message: msg, code: "E-TUI-BINDING")])
        end
      end
      Parser.new(name_s, path).parse
    end

    class Parser
      include Diag

      def diag_code = "E-TUI-BINDING"

      def initialize(name, path)
        @name = name
        @path = path
      end

      def parse
        src = Lsp::Sources[@path] || File.read(@path, encoding: "UTF-8")
        result = Prism.parse(src, filepath: @path)
        unless result.errors.empty?
          e = result.errors.first
          d = R2rCore::Diagnostic.at(@path, src, e.location, code: "E-SYNTAX", message: "syntax error: #{e.message}")
          raise CompileError.new("#{@path}:#{e.location.start_line}:#{e.location.start_column + 1}: syntax error: #{e.message}",
                                 diagnostics: [d])
        end
        RatatuiDsl.register_source(result, @path)
        top = result.value.statements.body
        mod = top.first
        bad(mod || result.value, "a binding file defines exactly one module and nothing else") unless top.size == 1 && mod.is_a?(Prism::ModuleNode)
        bad(mod.constant_path, "a binding's module is a plain name, such as `module Hex`") unless mod.constant_path.is_a?(Prism::ConstantReadNode)
        file = BindingFile.new(name: @name, module_name: mod.constant_path.name.to_s, path: @path, crates: [], fns: {}, examples: [], rust_files: [])
        pending = {}
        (mod.body&.body || []).each { |n| statement(n, file, pending) }
        bad(mod, "a `sig` or `rust` line is not followed by a `def self.name`") unless pending.empty?
        bad(mod, "a binding defines at least one method") if file.fns.empty?
        file.examples.each do |ex|
          fn = file.fns[ex[:method]] or bad(ex[:node], "example for unknown method `#{ex[:method]}`", word: ex[:method], from: file.fns.keys)
          bad(ex[:node], "#{file.module_name}.#{fn.name} takes #{fn.params.size} argument(s); this example gives #{ex[:args].size}") unless ex[:args].size == fn.params.size
          ex[:args].zip(fn.params).each do |v, (pname, ty)|
            bad(ex[:node], "#{file.module_name}.#{fn.name}: argument `#{pname}` is #{ty}, but this example gives #{v.inspect}") unless fits?(v, ty)
          end
          bad(ex[:node], "#{file.module_name}.#{fn.name} returns #{fn.returns}, but this example expects #{ex[:expect].inspect}") unless fits?(ex[:expect], fn.returns)
        end
        file
      end

      private

      def statement(node, file, pending)
        case node
        when Prism::CallNode then call(node, file, pending)
        when Prism::DefNode then define(node, file, pending)
        else bad(node, "unsupported #{nodename(node)} in a binding (allowed: extend, crate, rust_file, sig, rust, example, def self.name; a def with no sig and no rust is a Ruby-only helper)")
        end
      end

      def call(node, file, pending)
        bad(node, "`#{node.name}` takes no receiver here") if node.receiver
        args = node.arguments&.arguments || []
        case node.name
        when :extend
          ok = args.size == 1 && %w[T::Sig R2rCore::BindingDsl RatatuiDsl::BindingDsl].include?(args[0].slice)
          bad(node, "only `extend T::Sig`, `extend R2rCore::BindingDsl` and `extend RatatuiDsl::BindingDsl` are allowed") unless ok
        when :crate then file.crates << crate(node, args)
        when :rust_file then file.rust_files << rust_file(node, args, file)
        when :sig then pending[:sig] = sig(node)
        when :rust
          bad(node, '`rust "expression"` takes one string literal') unless args.size == 1
          pending[:rust] = str(args[0])
        when :example then file.examples << example(node, args)
        else bad(node, "unsupported call `#{node.name}` in a binding", word: node.name, from: %w[extend crate rust_file sig rust example])
        end
      end

      # crate "jiff", "0.2", or crate "local", path: "../local" -> [name, Cargo.toml requirement]
      def crate(node, args)
        usage = '`crate "name", "version"`, or `crate "name", path: "folder"` for a crate on this machine'
        bad(node, usage) unless args.size == 2
        kw = args[1].is_a?(Prism::KeywordHashNode) ? args[1] : nil
        return [str(args[0]), RatatuiDsl.rstr(str(args[1]))] unless kw

        el = kw.elements.first
        ok = kw.elements.size == 1 && el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode) && el.key.unescaped == "path"
        bad(node, usage) unless ok
        dir = File.expand_path(str(el.value), File.dirname(@path))
        bad(el.value, "#{usage}; there is no #{File.join(dir, 'Cargo.toml')}") unless File.file?(File.join(dir, "Cargo.toml"))
        [str(args[0]), "{ path = #{RatatuiDsl.rstr(dir)} }"]
      end

      # rust_file "helper.rs", as: :helper_rt: a Rust file in the binding's folder, copied in as a module.
      def rust_file(node, args, file)
        usage = '`rust_file "name.rs", as: :module`: a Rust file in the bindings/ folder, copied in as that module'
        kw = args.last.is_a?(Prism::KeywordHashNode) ? args.last : nil
        el = kw&.elements&.first
        ok = args.size == 2 && kw && kw.elements.size == 1 && el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode) &&
             el.key.unescaped == "as" && el.value.is_a?(Prism::SymbolNode)
        bad(node, usage) unless ok
        rel = str(args[0])
        bad(args[0], "#{usage}; `#{rel}` is not a plain file name") unless rel.match?(/\A[a-z][a-z0-9_]*\.rs\z/)
        mod = el.value.unescaped
        bad(el.value, "a module name is snake_case, such as `:helper_rt`") unless mod.match?(NAME)
        bad(el.value, "module name `#{mod}` is reserved") if RatatuiDsl::RUST_KW.include?(mod) || %w[lib main].include?(mod)
        bad(el.value, "module `#{mod}` is named twice") if file.rust_files.any? { |_, m| m == mod }
        path = File.expand_path(rel, File.dirname(@path))
        bad(args[0], "#{usage}; there is no #{path}") unless File.file?(path) || Lsp::Sources[path]
        [path, mod]
      end

      def str(node)
        bad(node, "expected a plain string literal, got #{nodename(node)}") unless node.is_a?(Prism::StringNode)
        node.unescaped
      end

      # sig { params(n: I64).returns(String) } or sig { returns(I64) }
      def sig(node)
        blk = node.block
        ok = blk.is_a?(Prism::BlockNode) && blk.body.is_a?(Prism::StatementsNode) && blk.body.body.size == 1
        bad(node, "sig needs a { params(...).returns(Type) } block") unless ok
        returns = blk.body.body[0]
        ok = returns.is_a?(Prism::CallNode) && returns.name == :returns
        bad(returns, "a sig is params(...).returns(Type) or returns(Type)") unless ok
        ret = returns.arguments&.arguments&.first or bad(returns, "returns needs a type")
        params = []
        if (recv = returns.receiver)
          bad(recv, "expected params(...) before .returns") unless recv.is_a?(Prism::CallNode) && recv.name == :params && recv.receiver.nil?
          kw = recv.arguments&.arguments&.first
          bad(recv, "params needs name: Type pairs") unless kw.is_a?(Prism::KeywordHashNode)
          kw.elements.each do |el|
            bad(el, "expected name: Type") unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
            params << [el.key.unescaped, type(el.value)]
          end
        end
        { params: params, returns: type(ret), node: returns }
      end

      def type(node)
        text = node.slice.gsub(/\s+/, "")
        return Ty.scalar(TYPES.fetch(text)) if TYPES.key?(text)

        hint = text == "Integer" ? "; use I64 (the compiler must know the width)" : ""
        hint = "; there is no nil in ratatui_dsl" if text.start_with?("T.nilable")
        bad(node, "unsupported type `#{node.slice}` (supported: #{TYPES.keys.join(', ')})#{hint}")
      end

      def define(node, file, pending)
        bad(node, "binding methods are written `def self.name(...)`") unless node.receiver.is_a?(Prism::SelfNode)
        return if pending.empty?

        name = node.name.to_s
        bad(node, "a binding method's name is snake_case, without ? or ! (it names a Rust function)") unless name.match?(NAME)
        sig = pending.delete(:sig) or bad(node, "`#{name}` has no sig; every binding method declares its types")
        rust = pending.delete(:rust) or bad(node, "`#{name}` has no `rust \"...\"` line: the Rust expression that does the work, its parameters by name")
        names = parameter_names(node)
        sig_names = sig[:params].map(&:first)
        bad(node, "the sig names #{sig_names.inspect} but `#{name}` takes #{names.inspect}") unless sig_names == names
        bad(node, "`#{name}` is defined twice") if file.fns.key?(name)
        bad(node, "`#{name}` needs a Ruby body: the reference its examples check") if node.body.nil?
        file.fns[name] = Fn.new(name: name, params: sig[:params], returns: sig[:returns], rust: rust, node: node)
      end

      def parameter_names(node)
        ps = node.parameters
        return [] unless ps

        extra = [ps.optionals, ps.posts, ps.keywords].any? { |x| !x.empty? } || ps.rest || ps.keyword_rest || ps.block
        bad(ps, "binding methods take only plain required parameters") if extra
        ps.requireds.map(&:name).map(&:to_s)
      end

      # example :clock_ms, 1_700_000_000_000, expect: 1_700_000_000_000
      def example(node, args)
        args = args.dup
        kw = args.last.is_a?(Prism::KeywordHashNode) ? args.pop : nil
        meth = args.shift
        bad(node, "an example starts with the method name as a symbol") unless meth.is_a?(Prism::SymbolNode)
        expect = kw&.elements&.find { |e| e.is_a?(Prism::AssocNode) && e.key.is_a?(Prism::SymbolNode) && e.key.unescaped == "expect" }
        bad(node, "an example needs expect: value") unless expect && kw.elements.size == 1
        { method: meth.unescaped, args: args.map { |a| literal(a) }, expect: literal(expect.value), node: node }
      end

      def literal(node)
        case node
        when Prism::StringNode then node.unescaped
        when Prism::IntegerNode, Prism::FloatNode then node.value
        when Prism::TrueNode then true
        when Prism::FalseNode then false
        when Prism::CallNode
          if node.name == :-@ && node.arguments.nil? && (node.receiver.is_a?(Prism::IntegerNode) || node.receiver.is_a?(Prism::FloatNode))
            -node.receiver.value
          else
            bad(node, "examples take string, number or boolean literals, got #{nodename(node)}")
          end
        else bad(node, "examples take string, number or boolean literals, got #{nodename(node)}")
        end
      end

      def fits?(value, ty)
        case ty.kind
        when :string then value.is_a?(String)
        when :i64 then value.is_a?(Integer)
        when :f64 then value.is_a?(Numeric)
        when :bool then [true, false].include?(value)
        end
      end
    end
  end
end
