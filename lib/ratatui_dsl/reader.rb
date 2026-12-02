# frozen_string_literal: true

module RatatuiDsl
  # Reads a .rbst file (and any `fragment dsl: :tui` files pulled in via `require_relative`)
  # with Prism into an App IR. The source file is never executed.
  class Reader
    include Diag

    attr_reader :included

    TOP = %w[model state theme on_start on_tick action view root key keys typed law use_bindings].freeze
    TOKENS = { "color" => :i64 }.freeze
    VALID_MODIFIERS = %w[alt cmd ctrl shift].freeze
    SPECIAL_KEYS = %w[enter esc tab backtab backspace delete up down left right home end pageup pagedown space
                      f1 f2 f3 f4 f5 f6 f7 f8 f9 f10 f11 f12].freeze
    RESERVED_ACTIONS = %w[new default settle tick draw dispatch_key on_start drain_effects apply_effect_result].freeze

    def initialize(path, text: nil, connect: nil)
      @path = path
      @connect = connect || links_beside(path)
      @text = text || Lsp::Sources[path] || File.read(path, encoding: "UTF-8")
      @included = {}
    end

    def read
      stmts = parse(@text, @path)
      @included[File.expand_path(@path)] = true
      call = stmts.first
      unless stmts.size == 1 && call.is_a?(Prism::CallNode) && call.receiver.nil? && call.name == :tui && call.block.is_a?(Prism::BlockNode)
        node = stmts.first
        if node
          bad(node, "a ratatui_dsl .rbst file is one `tui \"name\" do ... end` block", code: "E-TUI-ROOT")
        else
          d = R2rCore::Diagnostic.new(path: @path, line: 1, col: 1, end_line: 1, end_col: 1, code: "E-TUI-ROOT",
                                      message: "a ratatui_dsl .rbst file is one `tui \"name\" do ... end` block")
          raise CompileError.new("#{@path}:1:1: #{d.message}", diagnostics: [d])
        end
      end
      read_app(call)
    end

    private

    def parse(text, path)
      result = Prism.parse(text, filepath: path)
      unless result.errors.empty?
        e = result.errors.first
        d = R2rCore::Diagnostic.at(path, text, e.location, code: "E-SYNTAX", message: "syntax error: #{e.message}")
        raise CompileError.new("#{path}:#{e.location.start_line}:#{e.location.start_column + 1}: syntax error: #{e.message}",
                               diagnostics: [d])
      end
      RatatuiDsl.register_source(result, path)
      result.value.statements.body
    end

    def app_calls(calls, from)
      calls.flat_map do |c|
        next [c] unless c.name == :require_relative

        pos, kw = args(c)
        bad(c, "`require_relative \"part\"` takes one string path") unless pos.size == 1 && kw.empty? && c.block.nil?
        rel = str(pos[0], "the path")
        part_files(c, rel, File.dirname(from)).flat_map do |file|
          key = File.expand_path(file)
          bad(c, "#{rel} (#{file}) is already included in the app") if @included[key]
          @included[key] = true
          frag_src = Lsp::Sources[file] || File.read(file, encoding: "UTF-8")
          app_calls(fragment_calls(parse(frag_src, file), c), file)
        end
      end
    end

    def fragment_calls(stmts, from)
      f = stmts[0]
      unless stmts.size == 1 && f.is_a?(Prism::CallNode) && f.receiver.nil? && f.name == :fragment && f.block.is_a?(Prism::BlockNode)
        bad(f || from, "a tui fragment is one block: `fragment dsl: :tui do ... end`", code: "E-TUI-FRAGMENT")
      end
      pos, kw = args(f)
      unless pos.empty? && kw.keys == ["dsl"] && kw["dsl"].is_a?(Prism::SymbolNode) && kw["dsl"].unescaped == "tui"
        bad(f, "a tui fragment must say `fragment dsl: :tui do`", code: "E-TUI-FRAGMENT")
      end
      body_calls(f.block).each { |s| bad(s, "a fragment holds what a `tui` body holds, without `tui`") if s.name == :tui }
    end

    def part_files(call, rel, dir)
      base = File.expand_path(rel, dir)
      if rel.include?("*")
        found = Dir.glob(base.end_with?(".rbst", ".rb") ? base : "#{base}.rbst").sort
        bad(call, "`#{rel}` matches no .rbst file in #{dir}") if found.empty?
        return found
      end
      file = ["#{base}.rbst", "#{base}.rb", base].find { |f| File.file?(f) }
      bad(call, "no fragment `#{rel}`: looked for #{rel}.rbst and #{rel}.rb in #{dir}") unless file
      [file]
    end

    def args(call)
      pos = []
      kw = {}
      (call.arguments&.arguments || []).each do |a|
        if a.is_a?(Prism::KeywordHashNode)
          a.elements.each do |el|
            bad(el, "expected `key: value`") unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
            kw[el.key.unescaped] = el.value
          end
        else
          pos << a
        end
      end
      [pos, kw]
    end

    def sym(node, what)
      bad(node, "#{what} must be a symbol like `:name`") unless node.is_a?(Prism::SymbolNode)
      node.unescaped
    end

    def str(node, what)
      bad(node, "#{what} must be a string literal") unless node.is_a?(Prism::StringNode)
      node.unescaped
    end

    def bool_lit(node, what)
      return true if node.is_a?(Prism::TrueNode)
      return false if node.is_a?(Prism::FalseNode)

      bad(node, "#{what} must be `true` or `false`")
    end

    def int_lit(node, what)
      bad(node, "#{what} must be an integer literal") unless node.is_a?(Prism::IntegerNode)
      node.value
    end

    def only_keys(call, kw, allowed)
      kw.each { |k, v| bad(v, "`#{call.name}` takes no `#{k}:`", word: k, from: allowed) unless allowed.include?(k) }
    end

    def body_calls(block)
      (block.body&.body || []).each do |s|
        bad(s, "expected a DSL call here, got #{nodename(s)}") unless s.is_a?(Prism::CallNode) && s.receiver.nil?
      end
    end

    def scalar_ty(node, what)
      name = sym(node, what)
      bad(node, "unknown type `:#{name}`", code: "E-TUI-TYPE", word: name, from: SCALARS) unless SCALARS.include?(name.to_sym)
      Ty.scalar(name.to_sym)
    end

    def check_snake(node, name, what)
      bad(node, "#{what} must be snake_case (got `#{name}`)") unless name.match?(SNAKE)
      bad(node, "#{what} `#{name}` is a Rust keyword") if RUST_KW.include?(name)
    end

    def check_camel(node, name, what)
      bad(node, "#{what} must be CamelCase (got `#{name}`)") unless name.match?(CAMEL)
    end

    def read_app(call)
      pos, kw = args(call)
      only_keys(call, kw, %w[backend])
      bad(call, "`tui` takes one app name: `tui \"cockpit\" do`", code: "E-TUI-ROOT") unless pos.size == 1
      name = str(pos[0], "the app name")
      check_snake(pos[0], name, "the app name")
      backend = kw["backend"] ? sym(kw["backend"], "backend").to_sym : :buffer
      unless BACKENDS.include?(backend)
        bad(kw["backend"], "unknown backend `:#{backend}`", word: backend, from: BACKENDS)
      end

      connected = {}
      @connect.each do |link|
        next if link[:over] == :lsp

        mod = Connected.from_link(link)
        connected[mod.module_name] = mod
      end
      app = App.new(name, backend, nil, {}, [], nil, nil, 250, {}, {}, [], {}, nil, [], connected, call, {})
      app_calls(body_calls(call.block), @path).each do |c|
        case c.name
        when :model then read_model(app, c)
        when :state then read_state(app, c)
        when :theme then read_theme(app, c)
        when :on_start then read_on_start(app, c)
        when :on_tick then read_on_tick(app, c)
        when :action then read_action(app, c)
        when :view then read_view(app, c)
        when :root then read_root(app, c)
        when :key then read_key(app, c, scope: nil, modal: false)
        when :keys then read_keys_scope(app, c)
        when :typed then read_typed(app, c, scope: nil)
        when :law then app.laws << c
        when :use_bindings then read_bindings(app, c)
        else
          bad(c, "unknown declaration `#{c.name}` inside `tui`", code: "E-TUI-DECL", word: c.name, from: TOP)
        end
      end
      bad(call, "an app must declare at least one `view`", code: "E-TUI-VIEW") if app.views.empty?
      app
    end

    def read_model(app, call)
      pos, kw = args(call)
      only_keys(call, kw, %w[key])
      bad(call, "`model :Name, key: :id do ... end`") unless pos.size == 1 && kw["key"] && call.block.is_a?(Prism::BlockNode)
      name = sym(pos[0], "model name")
      check_camel(pos[0], name, "model name")
      bad(pos[0], "duplicate model `#{name}`") if app.models.key?(name)
      bad(pos[0], "model `#{name}` collides with binding module `#{name}`", code: "E-TUI-BINDING") if app.bindings.key?(name)
      key_name = sym(kw["key"], "key field")

      fields = []
      body_calls(call.block).each do |c|
        bad(c, "inside `model`, only `field :name, :type` is allowed", word: c.name, from: %w[field]) unless c.name == :field
        fpos, fkw = args(c)
        only_keys(c, fkw, [])
        bad(c, "`field :name, :type`") unless fpos.size == 2 && c.block.nil?
        fname = sym(fpos[0], "field name")
        check_snake(fpos[0], fname, "field name")
        bad(fpos[0], "duplicate field `#{fname}` on #{name}") if fields.any? { |f| f.name == fname }
        fields << Field.new(fname, scalar_ty(fpos[1], "field type"), c)
      end
      bad(call, "model `#{name}` must declare at least one field") if fields.empty?
      unless fields.any? { |f| f.name == key_name }
        bad(kw["key"], "key field `#{key_name}` is not a field of #{name}", word: key_name, from: fields.map(&:name))
      end
      app.models[name] = Model.new(name, key_name, fields, call)
    end

    def read_state(app, call)
      pos, kw = args(call)
      bad(call, "`state do ... end` takes no arguments") unless pos.empty? && kw.empty? && call.block.is_a?(Prism::BlockNode)
      body_calls(call.block).each do |c|
        case c.name
        when :field then read_state_field(app, c)
        when :list then read_state_list(app, c)
        when :derive then read_state_derive(app, c)
        else
          bad(c, "inside `state`, use `field`, `list`, or `derive`", word: c.name, from: %w[field list derive])
        end
      end
    end

    def read_state_field(app, c)
      pos, kw = args(c)
      only_keys(c, kw, %w[default])
      bad(c, "`field :name, :type` (optional `default:`)") unless pos.size == 2 && c.block.nil?
      name = sym(pos[0], "field name")
      check_snake(pos[0], name, "state field")
      bad(pos[0], "duplicate state slot `#{name}`") if app.slot(name)
      ty = scalar_ty(pos[1], "field type")
      app.slots << Slot.new(name, :field, ty, kw["default"], nil, c, nil)
    end

    def read_state_list(app, c)
      pos, kw = args(c)
      only_keys(c, kw, %w[of])
      bad(c, "`list :name, of: :Model`") unless pos.size == 1 && kw["of"] && c.block.nil?
      name = sym(pos[0], "list name")
      check_snake(pos[0], name, "state list")
      bad(pos[0], "duplicate state slot `#{name}`") if app.slot(name)
      model_name = sym(kw["of"], "model name")
      # Model existence is checked in Analyzer so fragment files may declare model & state in any order.
      app.slots << Slot.new(name, :list, Ty.new(kind: :list, name: model_name), kw["of"], nil, c, nil)
    end

    def read_state_derive(app, c)
      pos, kw = args(c)
      only_keys(c, kw, [])
      bad(c, "`derive :name, :type do ... end`") unless pos.size == 2 && c.block.is_a?(Prism::BlockNode)
      name = sym(pos[0], "derive name")
      check_snake(pos[0], name, "derive")
      bad(pos[0], "duplicate state slot `#{name}`") if app.slot(name)
      ty = scalar_ty(pos[1], "derive type")
      app.slots << Slot.new(name, :derive, ty, nil, c.block.body, c, nil)
    end

    def read_theme(app, call)
      pos, kw = args(call)
      bad(call, "`theme do ... end` takes no arguments") unless pos.empty? && kw.empty? && call.block.is_a?(Prism::BlockNode)
      body_calls(call.block).each do |c|
        kind = c.name.to_s
        bad(c, "inside `theme`, declare `color :name, 0xRRGGBB`", word: kind, from: TOKENS.keys) unless TOKENS.key?(kind)
        tpos, tkw = args(c)
        only_keys(c, tkw, [])
        bad(c, "`color :name, 0xRRGGBB`") unless tpos.size == 2 && c.block.nil?
        name = sym(tpos[0], "theme token")
        check_snake(tpos[0], name, "theme token")
        bad(tpos[0], "duplicate state/theme slot `#{name}`") if app.slot(name)
        app.slots << Slot.new(name, :field, Ty.scalar(TOKENS[kind]), tpos[1], nil, c, kind.to_sym)
      end
    end

    def read_on_start(app, call)
      pos, kw = args(call)
      bad(call, "`on_start do ... end` takes no arguments") unless pos.empty? && kw.empty? && call.block.is_a?(Prism::BlockNode)
      bad(call, "`on_start` is already declared") if app.on_start
      app.on_start = call.block.body
    end

    def read_on_tick(app, call)
      pos, kw = args(call)
      only_keys(call, kw, %w[every])
      bad(call, "`on_tick do ... end` or `on_tick every: 250 do ... end`") unless pos.empty? && call.block.is_a?(Prism::BlockNode)
      bad(call, "`on_tick` is already declared") if app.on_tick
      if kw["every"]
        ms = int_lit(kw["every"], "every:")
        bad(kw["every"], "`every:` must be > 0 ms") unless ms.positive?
        app.tick_ms = ms
      end
      app.on_tick = call.block.body
    end

    def read_action(app, call)
      pos, kw = args(call)
      bad(call, "`action :name do ... end` or `action :name, arg: :type do ... end`") unless pos.size == 1 && call.block.is_a?(Prism::BlockNode)
      name = sym(pos[0], "action name")
      check_snake(pos[0], name, "action name")
      bad(pos[0], "`#{name}` is a reserved State method name", code: "E-TUI-NAME") if RESERVED_ACTIONS.include?(name)
      bad(pos[0], "duplicate action `#{name}`") if app.actions.key?(name)
      params = kw.map do |pname, tnode|
        check_snake(tnode, pname, "action parameter")
        [pname, scalar_ty(tnode, "parameter type")]
      end
      app.actions[name] = Action.new(name, params, call.block.body, call)
    end

    def read_view(app, call)
      pos, kw = args(call)
      only_keys(call, kw, %w[props])
      bad(call, "`view :Name do ... end` or `view :Name, props: { ... } do ... end`") unless pos.size == 1 && call.block.is_a?(Prism::BlockNode)
      name = sym(pos[0], "view name")
      check_camel(pos[0], name, "view name")
      bad(pos[0], "duplicate view `#{name}`") if app.views.key?(name)
      if (pnode = kw["props"])
        bad(pnode, "`props:` must be a hash like `{ title: :string }`") unless pnode.is_a?(Prism::HashNode)
        props = {}
        pnode.elements.each do |el|
          bad(el, "each prop is `name: :type`") unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
          pname = el.key.unescaped
          check_snake(el.key, pname, "prop name")
          props[pname] = scalar_ty(el.value, "prop type")
        end
        app.views[name] = View.new(name, :props, props, call.block.body, call)
      else
        app.views[name] = View.new(name, :plain, {}, call.block.body, call)
      end
    end

    def read_bindings(app, call)
      pos, kw = args(call)
      only_keys(call, kw, [])
      bad(call, "`use_bindings :name` takes one binding symbol", code: "E-TUI-BINDING") unless pos.size == 1 && call.block.nil?
      name = sym(pos[0], "binding name")
      bad(pos[0], "a binding name must be snake_case (got `#{name}`)", code: "E-TUI-BINDING") unless name.match?(Bindings::NAME)
      from = diag_file(call)
      file = Bindings.load(name, root: Bindings.dir_for(from))
      if app.bindings.key?(file.module_name)
        bad(pos[0], "binding module `#{file.module_name}` is already loaded", code: "E-TUI-BINDING")
      end
      if app.connected.key?(file.module_name)
        bad(pos[0], "binding module `#{file.module_name}` collides with connected MCP module `#{file.module_name}`", code: "E-TUI-BINDING")
      end
      if app.models.key?(file.module_name)
        bad(pos[0], "binding module `#{file.module_name}` collides with model `#{file.module_name}`", code: "E-TUI-BINDING")
      end
      file.crates.each do |c, v|
        other = app.bindings.values.flat_map(&:crates).find { |c2, v2| c2 == c && v2 != v }
        if other
          bad(pos[0], "#{file.module_name} wants crate #{c} #{v}, and another binding wants #{other[1]}", code: "E-TUI-BINDING")
        end
      end
      app.bindings[file.module_name] = file
    end

    def read_root(app, call)
      pos, kw = args(call)
      only_keys(call, kw, [])
      bad(call, "`root :ViewName` takes one view symbol") unless pos.size == 1 && call.block.nil?
      bad(call, "`root` is already declared") if app.root_view
      app.root_view = [sym(pos[0], "root view"), pos[0]]
    end

    def read_key(app, call, scope:, modal:)
      pos, kw = args(call)
      allowed = scope ? [] : %w[always]
      only_keys(call, kw, allowed)
      bad(call, "`key \"k\", :action`") unless pos.size == 2 && call.block.nil?
      stroke = validate_keystroke(pos[0], str(pos[0], "keystroke"))
      action = sym(pos[1], "action name")
      always = kw["always"] ? bool_lit(kw["always"], "always:") : false
      binding = KeyBinding.new(stroke, action, scope, modal, always, call)
      if scope
        sc = app.scopes[scope]
        bad(pos[0], "duplicate key `#{stroke}` in scope `:#{scope}`", code: "E-TUI-KEY") if sc.keys.any? { |k| k.keystroke == stroke }
        sc.keys << binding
      else
        if app.keys.any? { |k| k.keystroke == stroke }
          bad(pos[0], "duplicate key `#{stroke}`", code: "E-TUI-KEY")
        end
        app.keys << binding
      end
    end

    def read_keys_scope(app, call)
      pos, kw = args(call)
      only_keys(call, kw, %w[in modal])
      bad(call, "`keys in: :scope do ... end` (optional `modal: true`)") unless pos.empty? && kw["in"] && call.block.is_a?(Prism::BlockNode)
      scope = sym(kw["in"], "scope name")
      check_snake(kw["in"], scope, "scope name")
      bad(kw["in"], "duplicate `keys in: :#{scope}` block", code: "E-TUI-KEY") if app.scopes.key?(scope)
      modal = kw["modal"] ? bool_lit(kw["modal"], "modal:") : false
      app.scopes[scope] = KeyScope.new(scope, modal, [], nil, call)
      body_calls(call.block).each do |c|
        case c.name
        when :key then read_key(app, c, scope: scope, modal: modal)
        when :typed then read_typed(app, c, scope: scope)
        else
          bad(c, "inside `keys in: :#{scope}`, only `key` and `typed` are allowed", word: c.name, from: %w[key typed])
        end
      end
    end

    def read_typed(app, call, scope:)
      pos, kw = args(call)
      only_keys(call, kw, [])
      bad(call, "`typed :action` takes one action symbol") unless pos.size == 1 && call.block.nil?
      action = sym(pos[0], "typed action")
      tb = TypedBinding.new(action, scope, call)
      if scope
        sc = app.scopes[scope]
        bad(call, "`typed` is already declared in scope `:#{scope}`", code: "E-TUI-KEY") if sc.typed
        sc.typed = tb
      else
        bad(call, "top-level `typed` is already declared", code: "E-TUI-KEY") if app.typed
        app.typed = tb
      end
    end

    def validate_keystroke(node, raw)
      bad(node, "keystroke cannot be empty", code: "E-TUI-KEY") if raw.empty?
      return raw if raw.length == 1 # single character like "j", "G", "?", "-", "+"

      down = raw.downcase
      if down.length >= 3 && down.end_with?("--")
        key = "-"
        mods = down[0..-3].split("-", -1)
      else
        parts = down.split("-", -1)
        key = parts.pop
        mods = parts
      end
      mods.each do |m|
        bad(node, "unknown key modifier `#{m}` in `#{raw}`", code: "E-TUI-KEY", word: m, from: VALID_MODIFIERS) unless VALID_MODIFIERS.include?(m)
      end
      bad(node, "duplicate modifier in `#{raw}`", code: "E-TUI-KEY") unless mods.uniq.size == mods.size
      unless key && !key.empty? && (key.length == 1 || SPECIAL_KEYS.include?(key))
        bad(node, "unknown key `#{key}` in `#{raw}`", code: "E-TUI-KEY", word: key.to_s, from: SPECIAL_KEYS)
      end
      canon = (mods.sort + [key]).join("-")
      canon == "shift-tab" ? "backtab" : canon
    end

    def links_beside(path)
      return [] unless File.file?(path) && R2rCore::Compose.outline_beside(path)

      R2rCore::Dialects.load_all
      R2rCore::Compose.links_of(path)
    rescue R2rCore::Dialects::Error => e
      diags = e.respond_to?(:diagnostic) && e.diagnostic ? [e.diagnostic] : nil
      raise CompileError.new(e.message, diagnostics: diags)
    end
  end
end
