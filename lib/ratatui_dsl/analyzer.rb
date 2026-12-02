# frozen_string_literal: true

module RatatuiDsl
  # Validates and compiles every derive, lifecycle hook, action, key scope, view, and law.
  # Nothing is written to disk until Analyzer#run succeeds completely.
  class Analyzer
    include Diag

    LAW_USAGE = "`law :name do ... end` or `law :name, forall: :Model, cases: 32 do |field, ...| ... end`"

    def initialize(app, path)
      @app = app
      @path = path
    end

    def run
      check_collisions
      check_lists
      @used_effects = {}
      defaults = @app.fields.to_h { |s| [s.name, compile_default(s)] }
      derives = @app.derives.map do |s|
        e = Expr.new(@app, @path, acc: "self", upto: s)
        CompiledDerive.new(s, e.typed(e.body_expr(s.body, "derive `#{s.name}`"), s.ty))
      end
      on_start = @app.on_start ? Expr.new(@app, @path, acc: "self", effects: true, used_effects: @used_effects).stmts(@app.on_start) : ""
      on_tick = @app.on_tick ? Expr.new(@app, @path, acc: "self", effects: true, used_effects: @used_effects).stmts(@app.on_tick) : ""
      actions = @app.actions.values.map do |a|
        locals = a.params.to_h { |n, ty| [n, Local.new(ty, n, false)] }
        code = Expr.new(@app, @path, acc: "self", locals: locals, effects: true, action: a.name, used_effects: @used_effects).stmts(a.body)
        CompiledAction.new(a, code)
      end
      check_action_cycles
      check_keys
      views = @app.views.values.to_h { |v| [v.name, ViewCompiler.new(@app, @path, v).run] }
      check_view_cycles(views)
      root = resolve_root_view
      laws = compile_laws
      Program.new(@app, defaults, derives, on_start, on_tick, actions, views, root, laws, @used_effects.values, @app.bindings)
    end

    private

    def check_lists
      @app.lists.each do |slot|
        model_name = slot.ty.name
        unless @app.models.key?(model_name)
          bad(slot.default || slot.node, "unknown model `#{model_name}`", code: "E-TUI-STATE", word: model_name, from: @app.models.keys)
        end
      end
    end

    def check_collisions
      names = @app.slots.map(&:name) + @app.actions.keys
      dup = names.find { |n| names.count(n) > 1 }
      bad(@app.actions[dup]&.node || @app.node, "`#{dup}` is both a state slot and an action", code: "E-TUI-NAME") if dup
    end

    def compile_default(slot)
      return nil unless slot.default

      e = Expr.new(@app, @path, acc: "self")
      code = e.typed(slot.default, slot.ty)
      bad(slot.default, "a default must be a constant expression (cannot read state)") unless e.state_reads.empty?
      code
    end

    def check_action_cycles
      calls = @app.actions.values.to_h do |a|
        found = []
        walk = lambda do |n|
          found << n.name.to_s if n.is_a?(Prism::CallNode) && n.receiver.nil? && @app.actions.key?(n.name.to_s)
          n.compact_child_nodes.each(&walk)
        end
        walk.call(a.body) if a.body
        [a.name.to_s, found.uniq]
      end
      calls.each_key do |start|
        path = [start]
        visit = lambda do |name|
          calls[name].each do |nxt|
            bad(@app.actions[start].node, "action `#{start}` calls itself via #{(path + [nxt]).join(' -> ')}", code: "E-TUI-CYCLE") if nxt == start
            next if path.include?(nxt)

            path.push(nxt)
            visit.call(nxt)
            path.pop
          end
        end
        visit.call(start)
      end
    end

    def check_keys
      unless @app.scopes.empty?
        focus = @app.slot("focus")
        unless focus && focus.kind == :field && focus.ty == Ty.scalar(:string)
          first_scope = @app.scopes.values.first
          bad(first_scope.node, "`keys in: :#{first_scope.name}` requires a `:string` state field `field :focus, :string`", code: "E-TUI-KEY")
        end
      end
      all_keys = @app.keys + @app.scopes.values.flat_map(&:keys)
      all_keys.each do |k|
        a = @app.actions[k.action]
        bad(k.node, "unknown action `#{k.action}`", code: "E-TUI-KEY", word: k.action, from: @app.actions.keys) unless a
        bad(k.node, "key `#{k.keystroke}` calls `#{k.action}`, which takes #{a.params.size} argument(s); key actions take none", code: "E-TUI-KEY") unless a.params.empty?
      end
      all_typed = [@app.typed, *@app.scopes.values.map(&:typed)].compact
      all_typed.each do |t|
        a = @app.actions[t.action]
        bad(t.node, "unknown action `#{t.action}`", code: "E-TUI-KEY", word: t.action, from: @app.actions.keys) unless a
        ok = a.params.size == 1 && a.params.first[1] == Ty.scalar(:string)
        bad(t.node, "`typed :#{t.action}` must name an action taking exactly one `:string` parameter", code: "E-TUI-KEY") unless ok
      end
    end

    def check_view_cycles(views)
      state = {}
      visit = lambda do |name, from|
        case state[name]
        when :done then return
        when :active then bad(@app.views[from].node, "views contain a cycle involving `#{name}`", code: "E-TUI-VIEW")
        end
        state[name] = :active
        views[name].children.each { |child| visit.call(child, name) }
        state[name] = :done
      end
      views.each_key { |n| visit.call(n, n) }
    end

    def resolve_root_view
      if @app.root_view
        name, node = @app.root_view
        v = @app.views[name]
        bad(node, "unknown root view `#{name}`", code: "E-TUI-VIEW", word: name, from: @app.views.keys) unless v
        bad(node, "root view `#{name}` cannot require `props:`", code: "E-TUI-VIEW") unless v.kind == :plain
        return v
      end
      first_plain = @app.views.values.find { |v| v.kind == :plain }
      bad(@app.node, "no plain root view found (declare a view without `props:` or `root :Name`)", code: "E-TUI-VIEW") unless first_plain
      first_plain
    end

    def compile_laws
      known = []
      @app.laws.map do |node|
        pos = []
        kw = {}
        (node.arguments&.arguments || []).each do |a|
          a.is_a?(Prism::KeywordHashNode) ? a.elements.each { |el| kw[el.key.unescaped] = el.value } : pos << a
        end
        bad(node, LAW_USAGE, code: "E-TUI-LAW") unless pos.size == 1 && pos[0].is_a?(Prism::SymbolNode) && node.block.is_a?(Prism::BlockNode)
        name = pos[0].unescaped
        bad(pos[0], "law name must be snake_case (got `#{name}`)", code: "E-TUI-LAW") unless name.match?(SNAKE)
        (kw.keys - %w[forall cases]).each { |k| bad(kw[k], "`law` takes no `#{k}:`", code: "E-TUI-LAW", word: k, from: %w[forall cases]) }
        forall = kw["forall"]
        bad(forall, "`forall:` takes a model symbol, such as `forall: :Run`", code: "E-TUI-LAW") if forall && !forall.is_a?(Prism::SymbolNode)
        cases = kw["cases"]
        bad(cases, "`cases:` takes an integer", code: "E-TUI-LAW") if cases && !cases.is_a?(Prism::IntegerNode)
        params = (node.block.parameters&.parameters&.requireds || []).map { |p| p.name.to_s }
        law = Laws::Decl.read(
          node: node,
          blk: node.block,
          name: name,
          forall: forall&.unescaped,
          cases: cases&.value,
          params: params,
          known: known,
          diag: self,
          resolve: ->(m) { law_model(forall, m) },
          compile: ->(label, names, domains) { law_body(node.block, label, names, domains) }
        )
        known << name
        law
      end
    end

    def law_model(node, name)
      model = @app.models[name]
      bad(node, "`forall:` names a model; `#{name}` is not one", code: "E-TUI-LAW", word: name, from: @app.models.keys) unless model
      { "name" => model.name, "fields" => model.fields.map { |f| { "name" => f.name, "type" => f.ty.kind.to_s } } }
    end

    def law_body(blk, label, names, domains)
      locals = names.zip(domains).to_h { |n, d| [n, Local.new(Ty.scalar(d["type"].to_sym), n, false)] }
      e = Expr.new(@app, @path, acc: "st", locals: locals, law: true, used_effects: @used_effects)
      stmts = blk.body&.body || []
      last = stmts[-1]
      if last.nil? || (last.is_a?(Prism::CallNode) && last.receiver.nil? && (@app.actions.key?(last.name.to_s) || %i[press tick render].include?(last.name)))
        bad(last || blk, "#{label} must end in a bool expression", code: "E-TUI-LAW")
      end
      e.scan_reassigned(blk.body)
      step_lines = stmts[0..-2].map { |s| e.stmt(s) }
      expr_code = e.bool(last)
      lines = [e.mutated_state ? "let mut st = State::new();" : "let st = State::new();"]
      if e.used_screen
        if step_lines.any? { |l| l.include?("screen = ") }
          lines << "let mut screen = Screen::empty();"
          lines << "let _ = &screen;"
        else
          lines << "let screen = Screen::empty();"
        end
      end
      lines.concat(step_lines)
      { "locals" => lines, "expr" => expr_code }
    end
  end
end
