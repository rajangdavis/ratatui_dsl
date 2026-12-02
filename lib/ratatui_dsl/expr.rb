# frozen_string_literal: true

module RatatuiDsl
  # A local variable or parameter in scope. `var: true` allows reassignment.
  Local = Struct.new(:ty, :rust, :var)

  # Compiles ratatui_dsl expressions and statements to Rust via R2rCore::Body.
  # `acc` is the Rust receiver for state reads (`self` in actions/derives/views, `st` in laws).
  class Expr < R2rCore::Body
    attr_reader :used_screen, :state_reads, :mutated_state

    LIST_ITEMS = { strings: :string, i64s: :i64, f64s: :f64 }.freeze

    def initialize(app, path, acc: "self", locals: {}, upto: nil, effects: false, law: false, action: nil, used_effects: {})
      super(BODY_SURFACE, path, { "fields" => [] })
      @app = app
      @acc = acc
      @effects = effects
      @law = law
      @action = action
      @upto = upto
      @used_effects = used_effects
      @scopes = [locals.dup]
      @used_screen = false
      @state_reads = Set.new
      @mutated_state = false
      @scanned_reassigned = false
      @reassigned_nodes = {}.compare_by_identity
    end

    # Scope-aware reassignment scan: tracks which LocalVariableWriteNode declarations are later
    # reassigned in the same or an inner scope, so disjoint if/else locals stay `let` (not `let mut`).
    def scan_reassigned(node)
      return if @scanned_reassigned

      @scanned_reassigned = true
      walk = lambda do |n, env|
        return unless n

        case n
        when Prism::LocalVariableWriteNode
          walk.call(n.value, env)
          name = n.name.to_s
          if env.key?(name)
            @reassigned_nodes[env[name]] = true
          else
            env[name] = n
          end
        when Prism::IfNode
          walk.call(n.predicate, env)
          walk.call(n.statements, env.dup)
          walk.call(n.subsequent, env.dup)
        when Prism::UnlessNode
          walk.call(n.predicate, env)
          walk.call(n.statements, env.dup)
          walk.call(n.else_clause, env.dup)
        when Prism::BlockNode
          walk.call(n.body, env.dup)
        else
          n.compact_child_nodes.each { |c| walk.call(c, env) }
        end
      end
      walk.call(node, {}) if node
    end

    def lookup(name) = @scopes.reverse_each.lazy.map { |s| s[name.to_s] }.find(&:itself)
    def bind(name, local) = @scopes.last[name.to_s] = local

    def scoped
      @scopes.push({})
      yield
    ensure
      @scopes.pop
    end

    def body_expr(stmts, what)
      list = stmts&.body || []
      bad(stmts || @app.node, "#{what} must be a single expression") unless list.size == 1
      list[0]
    end

    def ty_to_sym(ty)
      case ty.kind
      when :record then :"tui_record:#{ty.name}"
      when :list then :"tui_list:#{ty.name}"
      when :screen then :tui_screen
      else ty.kind
      end
    end

    def sym_to_ty(sym)
      s = sym.to_s
      if s.start_with?("tui_record:")
        Ty.new(kind: :record, name: s.delete_prefix("tui_record:"))
      elsif s.start_with?("tui_list:")
        Ty.new(kind: :list, name: s.delete_prefix("tui_list:"))
      elsif s == "tui_screen"
        Ty.new(kind: :screen, name: nil)
      else
        Ty.scalar(sym)
      end
    end

    # -> [rust, Ty] (outer parens stripped; safe in statement/arg/if/closure positions under -Dwarnings)
    def compile(n)
      r = expr(n, {})
      [unparen(r[0]), sym_to_ty(r[1])]
    end

    # -> rust string safe to chain a Rust method on (adds parens only when needed)
    def recv_typed(n, want)
      r = expr(n, {})
      ty = sym_to_ty(r[1])
      bad(n, "expected #{want}, got #{ty}", code: "E-TUI-TYPE") unless ty == want
      r[2] ? r[0] : "(#{r[0]})"
    end

    def bool(n)
      code, ty = compile(n)
      bad(n, "expected a bool, got #{ty}", code: "E-TUI-TYPE") unless ty.kind == :bool
      code
    end

    def scalar(n)
      code, ty = compile(n)
      bad(n, "expected a scalar value, got #{ty}", code: "E-TUI-TYPE") unless ty.scalar?
      [code, ty]
    end

    def typed(n, want)
      return item_list(n, want) if LIST_ITEMS.key?(want.kind)

      code, ty = want.scalar? ? scalar(n) : compile(n)
      bad(n, "expected #{want}, got #{ty}", code: "E-TUI-TYPE") unless ty == want
      code
    end

    def item_list(n, want)
      item = Ty.scalar(LIST_ITEMS.fetch(want.kind))
      bad(n, "expected a list of #{item} written out, such as `[a, b]`", code: "E-TUI-TYPE") unless n.is_a?(Prism::ArrayNode)
      "vec![#{n.elements.map { |e| typed(e, item) }.join(', ')}]"
    end

    # ---- BODY_SURFACE call, statement, and value handlers -------------------------------------------------------

    def quit_query_expr(n, args)
      return nil unless n.block.nil?

      bad(n, "`quit?` takes no arguments") unless args.empty?
      ["#{@acc}.__quit", :bool, true]
    end

    def screen_expr(n, args)
      return nil unless n.block.nil? && lookup("screen").nil?

      bad(n, "`screen` is only available inside a `law` (call `render(w, h)` first)", code: "E-TUI-LAW") unless @law
      bad(n, "`screen` takes no arguments") unless args.empty?
      @used_screen = true
      ["screen", :tui_screen, true]
    end

    def sent_expr(n, args)
      bad(n, "`sent?` is only available inside a `law`", code: "E-TUI-LAW") unless @law
      call = args[0]
      mod = call.is_a?(Prism::CallNode) && call.receiver.is_a?(Prism::ConstantReadNode) && @app.connected[call.receiver.name.to_s]
      bad(n, "`sent?(Module.op(args, then: :action))` takes one connected MCP effect call", code: "E-TUI-LAW") unless args.size == 1 && mod && call.block.nil?
      cargs, then_node, fail_node = split_then(call.arguments&.arguments || [])
      op = connected_op(call, mod, cargs)
      eff = effect_value(call, mod, op, cargs, then_node, fail_node)
      ["#{@acc}.__effects.contains(&#{eff})", :bool, true]
    end

    def quit_stmt(s, args)
      return nil unless s.block.nil?

      bad(s, "`quit!` takes no arguments") unless args.empty?
      bad(s, "`quit!` can only be called inside an action, `on_start`, or `on_tick`", code: "E-TUI-EFFECT") unless @effects
      ["#{@acc}.__quit = true;"]
    end

    def press_stmt(s, args)
      return nil unless s.block.nil?

      bad(s, "`press` is only available inside a `law`", code: "E-TUI-LAW") unless @law
      bad(s, "`press(key)` takes one key string, such as `press(\"j\")`") unless args.size == 1
      k = typed(args[0], Ty.scalar(:string))
      @mutated_state = true
      ["#{@acc}.dispatch_key(&#{k});"]
    end

    def tick_stmt(s, args)
      return nil unless s.block.nil?

      bad(s, "`tick` is only available inside a `law`", code: "E-TUI-LAW") unless @law
      bad(s, "`tick` takes no arguments") unless args.empty?
      @mutated_state = true
      ["#{@acc}.tick();"]
    end

    def render_stmt(s, args)
      return nil unless s.block.nil?

      bad(s, "`render` is only available inside a `law`", code: "E-TUI-LAW") unless @law
      if args.empty?
        w = "80u16"
        h = "24u16"
      elsif args.size == 2
        w = "#{recv_typed(args[0], Ty.scalar(:i64))}.clamp(1, u16::MAX as i64) as u16"
        h = "#{recv_typed(args[1], Ty.scalar(:i64))}.clamp(1, u16::MAX as i64) as u16"
      else
        bad(s, "`render` takes no arguments (default 80x24) or `render(width, height)`")
      end
      @used_screen = true
      ["screen = Screen::render(&#{@acc}, #{w}, #{h});"]
    end

    def screen_method(n, recv, args)
      bad(n.block, "`#{n.name}` does not take a block") if n.block
      case n.name
      when :row
        bad(n, "`screen.row(y)` takes one row index (:i64)") unless args.size == 1
        ["#{recv}.row(#{typed(args[0], Ty.scalar(:i64))})", :string, true]
      when :raw_row
        bad(n, "`screen.raw_row(y)` takes one row index (:i64)") unless args.size == 1
        ["#{recv}.raw_row(#{typed(args[0], Ty.scalar(:i64))})", :string, true]
      when :at
        bad(n, "`screen.at(x, y)` takes x and y coordinates (:i64, :i64)") unless args.size == 2
        ["#{recv}.at(#{typed(args[0], Ty.scalar(:i64))}, #{typed(args[1], Ty.scalar(:i64))})", :string, true]
      when :contains?
        bad(n, "`screen.contains?(text)` takes one string") unless args.size == 1
        ["#{recv}.contains(&#{typed(args[0], Ty.scalar(:string))})", :bool, true]
      when :dump
        bad(n, "`screen.dump` takes no arguments") unless args.empty?
        ["#{recv}.dump()", :string, true]
      when :width
        bad(n, "`screen.width` takes no arguments") unless args.empty?
        ["#{recv}.width()", :i64, true]
      when :height
        bad(n, "`screen.height` takes no arguments") unless args.empty?
        ["#{recv}.height()", :i64, true]
      else
        bad(n, "screen has no method `#{n.name}`", word: n.name, from: %w[row raw_row at contains? dump width height])
      end
    end

    def field_read(n, recv, rty)
      bad(n.block, "`#{n.name}` does not take a block here") if n.block
      model = @app.models[rty.name]
      f = model.field(n.name.to_s)
      bad(n, "#{model.name} has no field `#{n.name}`", word: n.name, from: model.fields.map(&:name)) unless f
      code = "#{recv}.#{f.name}"
      code += ".clone()" if f.ty.kind == :string
      [code, ty_to_sym(f.ty), true]
    end

    def list_method(n, recv, rty, args)
      return list_block_expr(n, recv, rty) if %i[count any? all?].include?(n.name) && n.block

      bad(n.block, "`#{n.name}` does not take a block here") if n.block
      if n.name == :key?
        model = @app.models[rty.name]
        bad(n, "`key?` takes the key") unless args.size == 1
        return ["#{recv}.get(&#{typed(args[0], model.key_ty)}).is_some()", :bool, true]
      end
      bad(n, "`#{n.name}` takes no arguments") unless args.empty?
      case n.name
      when :size, :length, :count then ["#{recv}.len() as i64", :i64, false]
      when :empty? then ["#{recv}.is_empty()", :bool, true]
      when :[] then bad(n, "read one field by key: `@list[key].field`")
      when :at then bad(n, "read one field by index: `@list.at(index).field`")
      else bad(n, "lists have no `#{n.name}` here", word: n.name, from: %w[size length count empty? any? all? key? at])
      end
    end

    def tui_string_method(n, recv, args)
      r = wrap(recv)
      case n.name
      when :to_s then args.empty? ? [recv[0], :string, recv[2]] : nil
      when :to_i
        bad(n, "`to_i` takes no arguments") unless args.empty?
        ["rb_to_i(&#{r})", :i64, true]
      when :delete_prefix
        bad(n, "`delete_prefix` takes one string") unless args.size == 1
        ["rb_delete_prefix(&#{r}, &#{typed(args[0], Ty.scalar(:string))})", :string, true]
      when :delete_suffix
        bad(n, "`delete_suffix` takes one string") unless args.size == 1
        ["rb_delete_suffix(&#{r}, &#{typed(args[0], Ty.scalar(:string))})", :string, true]
      when :rjust
        bad(n, "`rjust(width, pad)` takes width and pad string") unless args.size == 2
        ["rb_rjust(&#{r}, #{typed(args[0], Ty.scalar(:i64))}, &#{typed(args[1], Ty.scalar(:string))})", :string, true]
      when :ljust
        bad(n, "`ljust(width, pad)` takes width and pad string") unless args.size == 2
        ["rb_ljust(&#{r}, #{typed(args[0], Ty.scalar(:i64))}, &#{typed(args[1], Ty.scalar(:string))})", :string, true]
      when :slice
        bad(n, "`slice(start, len)` takes start and length (:i64, :i64)") unless args.size == 2
        ["rb_slice(&#{r}, #{typed(args[0], Ty.scalar(:i64))}, #{typed(args[1], Ty.scalar(:i64))})", :string, true]
      when :chop
        bad(n, "`chop` takes no arguments") unless args.empty?
        ["rb_chop(&#{r})", :string, true]
      when :split_field
        bad(n, "`split_field(index, sep)` takes index (:i64) and separator (:string)") unless args.size == 2
        ["rb_split_field(&#{r}, #{typed(args[0], Ty.scalar(:i64))}, &#{typed(args[1], Ty.scalar(:string))})", :string, true]
      when :field_count
        bad(n, "`field_count(sep)` takes one separator (:string)") unless args.size == 1
        ["rb_field_count(&#{r}, &#{typed(args[0], Ty.scalar(:string))})", :i64, true]
      when :line_count
        bad(n, "`line_count` takes no arguments") unless args.empty?
        ["rb_line_count(&#{r})", :i64, true]
      end
    end

    def tui_num_method(n, recv, rty, args)
      r = wrap(recv)
      if %i[max min].include?(n.name) && args.size == 1 && rty.num?
        return ["#{r}.#{n.name}(#{typed(args[0], rty)})", rty.kind, true]
      end
      if n.name == :clamp && args.size == 2 && rty.num?
        return ["#{r}.clamp(#{typed(args[0], rty)}, #{typed(args[1], rty)})", rty.kind, true]
      end
      return nil unless args.empty?

      case [n.name, rty.kind]
      in [:to_s, :i64] then ["#{r}.to_string()", :string, true]
      in [:to_s, :f64] then ["#{r}.to_string()", :string, true]
      in [:to_f, :i64] then ["(#{r} as f64)", :f64, true]
      in [:to_i, :f64] then ["(#{r} as i64)", :i64, true]
      in [:abs, :i64] then ["rb_abs(#{r})", :i64, true]
      in [:abs, :f64] then ["#{r}.abs()", :f64, true]
      in [:round, :f64] then ["(#{r}.round() as i64)", :i64, true]
      else nil
      end
    end

    # ---- Statements (on_start, on_tick, actions, laws) ----------------------------------------------------------

    def stmts(node, env = nil)
      return super(node, env) if env

      scan_reassigned(node) if node
      (node&.body || []).map { |s| stmt(s) }.join("\n")
    end

    def stmt(s)
      case s
      when Prism::InstanceVariableWriteNode then write_slot(s)
      when Prism::LocalVariableWriteNode then write_local(s)
      when Prism::IfNode, Prism::UnlessNode then if_stmt(s)
      when Prism::CallNode then call_stmt(s)
      else bad(s, "#{nodename(s)} is not supported as a statement")
      end
    end

    def write_local(s)
      name = s.name.to_s
      code, ty = scalar(s.value)
      if (l = lookup(name))
        bad(s, "`#{name}` is #{l.ty}, not #{ty}", code: "E-TUI-TYPE") unless l.ty == ty
        bad(s, "`#{name}` is not a local declared in this body, so it cannot be reassigned") unless l.var
        "#{name} = #{code};"
      else
        bind(name, Local.new(ty, name, true))
        kw = @reassigned_nodes[s] ? "let mut" : "let"
        "#{kw} #{name} = #{code};"
      end
    end

    def block_param(blk, *rest)
      return super unless rest.empty?

      tui_block_param(blk)
    end

    def tui_block_param(block)
      ps = block.parameters&.parameters&.requireds || []
      bad(block, "the block takes one parameter: `{ |item| ... }`") unless ps.size == 1 && ps[0].is_a?(Prism::RequiredParameterNode)
      ps[0].name.to_s
    end

    private

    # ---- R2rCore::Body hooks ------------------------------------------------------------------------------------

    def literal_int(n) = ["#{n.value}i64", :i64, true]
    def literal_float(n) = ["#{n.value}f64", :f64, true]
    def literal_str(n) = ["String::from(#{RatatuiDsl.rstr(n.unescaped)})", :string, true]
    def literal_nil(n) = bad(n, "there is no nil: every field has a default value")

    def read_local(n, _env) = local_val(n, n.name.to_s)

    def read_ivar(n, _env)
      name = n.name.to_s.delete_prefix("@")
      slot = @app.slot(name)
      bad(n, "unknown state `@#{name}`", code: "E-TUI-STATE", word: name, from: @app.slots.map(&:name)) unless slot
      if @upto && slot.kind == :derive && @app.derives.index(slot) >= @app.derives.index(@upto)
        bad(n, "derive `#{@upto.name}` reads `@#{name}`, which is not declared before it", code: "E-TUI-DERIVE")
      end
      @state_reads << name
      code = "#{@acc}.#{name}"
      code += ".clone()" if slot.ty.kind == :string
      [code, ty_to_sym(slot.ty), true]
    end

    def read_symbol(n, _want)
      name = n.unescaped
      slot = @app.slot(name)
      bad(n, "`:#{name}` is not a theme token", code: "E-TUI-THEME", word: name, from: @app.theme_tokens.map(&:name)) unless slot&.token
      @state_reads << name
      ["#{@acc}.#{name}", ty_to_sym(slot.ty), true]
    end

    def local_val(n, name)
      l = lookup(name)
      bad(n, "unknown name `#{name}`", word: name, from: @scopes.flat_map(&:keys)) unless l
      code = l.rust
      code += ".clone()" if %i[string record].include?(l.ty.kind)
      [code, ty_to_sym(l.ty), true]
    end

    def kept(_node, r) = r
    def cond_test(c) = unparen(c[0])
    def orderable?(t) = %i[i64 f64 string].include?(t)

    def interp_value(part, v)
      ty = sym_to_ty(v[1])
      bad(part, "expected a scalar value, got #{ty}", code: "E-TUI-TYPE") unless ty.scalar?
      wrap(v)
    end

    def unify(n, a, b)
      return a if a == b

      bad(n, "needs both sides the same type, got #{sym_to_ty(a)} and #{sym_to_ty(b)} (convert with .to_f or .to_i)", code: "E-TUI-TYPE")
    end

    def checked_op(_node, op, l, r, _t, _rust)
      fn = { :+ => "rb_add", :- => "rb_sub", :* => "rb_mul", :/ => "rb_div", :% => "rb_mod" }.fetch(op)
      ["#{fn}(#{unparen(l[0])}, #{unparen(r[0])})", :i64, true]
    end

    def checked_neg(_node, recv) = ["rb_neg(#{unparen(recv[0])})", :i64, true]

    def send_expr(n, env)
      r = n.receiver
      return keyed_read(n, r) if r.is_a?(Prism::CallNode) && r.name == :[] && list_slot(r.receiver)
      return indexed_read(n, r) if r.is_a?(Prism::CallNode) && r.name == :at && list_slot(r.receiver)

      super
    end

    def statement_handler(n)
      return nil unless n.is_a?(Prism::CallNode) && n.receiver.nil? && n.block.nil?

      @surface.statements[n.name]
    end

    def const_call(n, args, _env)
      mod_name = n.receiver.name.to_s
      if (mod = @app.connected[mod_name])
        bad(n, "#{mod.module_name}.#{n.name} is an async MCP effect: call it as a statement in an action, `on_start`, or `on_tick`", code: "E-TUI-EFFECT")
      end
      if (file = @app.bindings[mod_name])
        return binding_call(n, file, args)
      end
      return model_new(n) if n.name == :new

      bad(n.receiver, "unknown constant `#{mod_name}`", word: mod_name, from: @app.models.keys + @app.connected.keys + @app.bindings.keys)
    end

    def bare_call_fallback(n, name, args, _env)
      bad(n, "unknown call `#{name}`") unless args.empty? && n.block.nil?
      local_val(n, name.to_s)
    end

    def call_receiver_expr(n, env, keep_enum: false)
      r = n.receiver
      if r.is_a?(Prism::LocalVariableReadNode) || (r.is_a?(Prism::CallNode) && r.receiver.nil? && r.arguments.nil? && r.block.nil?)
        l = lookup(r.name.to_s)
        return [l.rust, ty_to_sym(l.ty), true] if l&.ty&.kind == :record
      end
      super
    end

    def value_handler(tag)
      s = tag.to_s
      return @surface.values[:tui_record] if s.start_with?("tui_record:")
      return @surface.values[:tui_list] if s.start_with?("tui_list:")
      return @surface.values[:tui_screen] if s == "tui_screen"

      super
    end

    # ---- Helpers ------------------------------------------------------------------------------------------------

    def binding_call(n, file, args)
      bad(n.block, "a binding function takes no block", code: "E-TUI-BINDING") if n.block
      fn = file.fns[n.name.to_s]
      bad(n, "#{file.module_name} has no method `#{n.name}`", code: "E-TUI-BINDING", word: n.name, from: file.fns.keys) unless fn
      usage = "#{file.module_name}.#{fn.name}(#{fn.params.map(&:first).join(', ')})"
      bad(n, "`#{usage}` takes #{fn.params.size} argument(s), got #{args.size}", code: "E-TUI-BINDING") unless args.size == fn.params.size
      parts = args.zip(fn.params).map do |a, (_, ty)|
        code = typed(a, ty)
        ty.kind == :string ? "&#{code}" : code
      end
      ["#{file.wrapper(fn)}(#{parts.join(', ')})", ty_to_sym(fn.returns), true]
    end

    def connected_effect_stmt(s, mod, args)
      bad(s, "#{mod.module_name}.#{s.name} is an async effect: call it inside an action, `on_start`, or `on_tick`", code: "E-TUI-EFFECT") unless @effects
      cargs, then_node, fail_node = split_then(args)
      op = connected_op(s, mod, cargs)
      "#{@acc}.__effects.push(#{effect_value(s, mod, op, cargs, then_node, fail_node)});"
    end

    def connected_op(node, mod, args)
      op = mod.ops[node.name.to_s]
      bad(node, "#{mod.module_name} has no operation `#{node.name}`", code: "E-TUI-EFFECT", word: node.name, from: mod.ops.keys) unless op
      min_arity = op.optionals.rindex(false)&.+(1) || 0
      max_arity = op.params.size
      usage = "#{mod.module_name}.#{op.name}(#{op.params.map(&:first).join(', ')})"
      unless args.size >= min_arity && args.size <= max_arity
        expected = min_arity == max_arity ? "#{max_arity}" : "#{min_arity}..#{max_arity}"
        bad(node, "`#{usage}` takes #{expected} argument(s), got #{args.size}", code: "E-TUI-EFFECT")
      end
      op
    end

    def split_then(args)
      kw = args.last
      return [args, nil, nil] unless kw.is_a?(Prism::KeywordHashNode)

      ok = kw.elements.all? do |el|
        el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode) && %w[then fail].include?(el.key.unescaped) && el.value.is_a?(Prism::SymbolNode)
      end
      ok &&= kw.elements.map { |el| el.key.unescaped }.uniq.size == kw.elements.size
      bad(kw, "an MCP effect call takes `then: :action` (and optional `fail: :action`)", code: "E-TUI-EFFECT") unless ok
      by = kw.elements.to_h { |el| [el.key.unescaped, el.value] }
      [args[0...-1], by["then"], by["fail"]]
    end

    def effect_value(node, mod, op, args, then_node, fail_node)
      vals = op.params.each_with_index.map do |(pname, ty), idx|
        opt = op.optionals[idx]
        if idx >= args.size
          bad(node, "missing required argument `#{pname}` for #{mod.module_name}.#{op.name}", code: "E-TUI-EFFECT") unless opt
          "None"
        elsif opt && args[idx].is_a?(Prism::NilNode)
          "None"
        elsif opt
          "Some(#{typed(args[idx], ty)})"
        else
          typed(args[idx], ty)
        end
      end
      call_str = "#{mod.module_name}.#{op.name}"
      bad(node, "#{call_str} returns a string: pass `then: :action`", code: "E-TUI-EFFECT") unless then_node
      then_act = effect_taker(then_node, "then")
      fail_act = fail_node ? effect_taker(fail_node, "fail") : nil

      ue = (@used_effects[[mod.module_name, op.name]] ||= UsedEffect.new(mod, op, Set.new))
      ue.takers << then_act
      ue.takers << fail_act if fail_act

      tenum = mod.then_enum(op)
      vals << "#{tenum}::#{RatatuiDsl.camel(then_act)}"
      vals << (fail_act ? "Some(#{tenum}::#{RatatuiDsl.camel(fail_act)})" : "None")
      "Effect::#{mod.variant(op)}(#{vals.join(', ')})"
    end

    def effect_taker(node, label)
      name = node.unescaped
      a = @app.actions[name]
      bad(node, "unknown action `#{name}`", code: "E-TUI-EFFECT", word: name, from: @app.actions.keys) unless a
      ok = a.params.size == 1 && a.params.first[1] == Ty.scalar(:string)
      bad(node, "`#{label}: :#{name}` hands it one :string, so `#{name}` must take one :string parameter", code: "E-TUI-EFFECT") unless ok
      name
    end

    def list_slot(node)
      return nil unless node.is_a?(Prism::InstanceVariableReadNode)

      slot = @app.slot(node.name.to_s.delete_prefix("@"))
      slot&.kind == :list ? slot : nil
    end

    def keyed_read(n, index)
      slot = list_slot(index.receiver)
      model = @app.models[slot.ty.name]
      kargs = index.arguments&.arguments || []
      bad(index, "`[]` takes the key") unless kargs.size == 1 && index.block.nil?
      bad(n, "`#{n.name}` takes no arguments") if n.arguments
      f = model.field(n.name.to_s)
      bad(n, "#{model.name} has no field `#{n.name}`", word: n.name, from: model.fields.map(&:name)) unless f
      k = typed(kargs[0], model.key_ty)
      @state_reads << slot.name
      ["#{@acc}.#{slot.name}.get(&#{k}).map(|__r| __r.#{f.name}.clone()).unwrap_or_default()", ty_to_sym(f.ty), true]
    end

    def indexed_read(n, at_call)
      slot = list_slot(at_call.receiver)
      model = @app.models[slot.ty.name]
      iargs = at_call.arguments&.arguments || []
      bad(at_call, "`at` takes one index (:i64)") unless iargs.size == 1 && at_call.block.nil?
      bad(n, "`#{n.name}` takes no arguments") if n.arguments
      f = model.field(n.name.to_s)
      bad(n, "#{model.name} has no field `#{n.name}`", word: n.name, from: model.fields.map(&:name)) unless f
      idx = typed(iargs[0], Ty.scalar(:i64))
      @state_reads << slot.name
      ["#{@acc}.#{slot.name}.at(#{idx}).map(|__r| __r.#{f.name}.clone()).unwrap_or_default()", ty_to_sym(f.ty), true]
    end

    def list_block_expr(n, recv, rty)
      param = tui_block_param(n.block)
      body = nil
      scoped do
        bind(param, Local.new(Ty.new(kind: :record, name: rty.name), param, false))
        body = bool(body_expr(n.block.body, "the block"))
      end
      case n.name
      when :count then ["#{recv}.iter().filter(|#{param}| #{body}).count() as i64", :i64, false]
      when :any? then ["#{recv}.iter().any(|#{param}| #{body})", :bool, true]
      when :all? then ["#{recv}.iter().all(|#{param}| #{body})", :bool, true]
      end
    end

    def model_new(n)
      model = @app.models[n.receiver.name.to_s]
      bad(n.receiver, "unknown model `#{n.receiver.name}`", word: n.receiver.name, from: @app.models.keys) unless model
      kw = {}
      (n.arguments&.arguments || []).each do |a|
        bad(a, "`#{model.name}.new` takes `field: value` pairs") unless a.is_a?(Prism::KeywordHashNode)
        a.elements.each { |el| kw[el.key.unescaped] = el.value }
      end
      kw.each_key { |k| bad(n, "#{model.name} has no field `#{k}`", word: k, from: model.fields.map(&:name)) unless model.field(k) }
      missing = model.fields.map(&:name) - kw.keys
      bad(n, "#{model.name}.new is missing #{missing.map { |m| "`#{m}:`" }.join(', ')}") unless missing.empty?
      parts = model.fields.map { |f| "#{f.name}: #{typed(kw[f.name], f.ty)}" }
      ["#{model.name} { #{parts.join(', ')} }", ty_to_sym(Ty.new(kind: :record, name: model.name)), true]
    end

    def write_slot(s)
      bad(s, "laws mutate state through actions and `press`, not direct `@slot =` writes", code: "E-TUI-LAW") if @law
      name = s.name.to_s.delete_prefix("@")
      slot = @app.slot(name)
      bad(s, "unknown state `@#{name}`", code: "E-TUI-STATE", word: name, from: @app.slots.map(&:name)) unless slot
      bad(s, "`@#{name}` is a derive: it is computed, not written", code: "E-TUI-DERIVE") if slot.kind == :derive
      bad(s, "a list is changed with `<<`, `delete`, and `clear`, not replaced") if slot.kind == :list
      v = typed(s.value, slot.ty)
      "#{@acc}.#{name} = #{v};"
    end

    def if_stmt(s)
      c = bool(s.predicate)
      c = "!(#{c})" if s.is_a?(Prism::UnlessNode)
      out = "if #{c} {\n#{RatatuiDsl.indent(scoped { stmts(s.statements) }, 4)}\n}"
      els = s.is_a?(Prism::UnlessNode) ? s.else_clause : s.subsequent
      case els
      when nil then out
      when Prism::ElseNode then "#{out} else {\n#{RatatuiDsl.indent(scoped { stmts(els.statements) }, 4)}\n}"
      when Prism::IfNode then "#{out} else #{if_stmt(els)}"
      end
    end

    def call_stmt(s)
      args = call_args(s)
      if (handler = statement_handler(s)) && (lines = handler.call(self, s, {}))
        return lines.join("\n")
      end
      if s.receiver.is_a?(Prism::ConstantReadNode) && s.block.nil? && (mod = @app.connected[s.receiver.name.to_s])
        return connected_effect_stmt(s, mod, args)
      end
      if s.receiver.is_a?(Prism::ConstantReadNode) && s.block.nil? && (file = @app.bindings[s.receiver.name.to_s])
        bad(s, "#{file.module_name}.#{s.name} is a pure binding returning a value: use it in an expression", code: "E-TUI-BINDING")
      end
      if s.receiver.is_a?(Prism::ConstantReadNode) && s.block.nil? && s.name != :new && !@app.models.key?(s.receiver.name.to_s)
        mod_name = s.receiver.name.to_s
        bad(s.receiver, "unknown module `#{mod_name}`: connect it in the sibling compose.rbst (`connect :#{@app.name}, to: :#{RatatuiDsl.snake(mod_name)}, over: :mcp`)",
            code: "E-TUI-EFFECT", word: mod_name, from: @app.connected.keys)
      end
      if s.receiver.nil? && s.block.nil? && (@effects || @law) && (act = @app.actions[s.name.to_s])
        bad(s, "`#{act.name}` takes #{act.params.size} argument(s), got #{args.size}") unless args.size == act.params.size
        bad(s, "an action cannot call itself directly", code: "E-TUI-CYCLE") if act.name.to_s == @action.to_s
        code = args.each_with_index.map { |a, i| typed(a, act.params[i][1]) }
        if @law
          @mutated_state = true
          return "#{@acc}.#{act.name}(#{code.join(', ')});"
        end

        return "self.settle();\nself.#{act.name}(#{code.join(', ')});"
      end
      if !@law && s.name.end_with?("=") && s.receiver.is_a?(Prism::CallNode) && s.receiver.name == :[]
        return write_item(s, args)
      end
      if !@law && (slot = list_slot(s.receiver))
        return list_mutation(s, slot, args)
      end
      if s.name == :each && s.block
        r = s.receiver
        r = r.body.body[0] if r.is_a?(Prism::ParenthesesNode) && r.body&.body&.size == 1
        if r.is_a?(Prism::RangeNode)
          a = typed(r.left, Ty.scalar(:i64))
          b = typed(r.right, Ty.scalar(:i64))
          return loop_over("(#{a})#{r.exclude_end? ? '..' : '..='}(#{b})", s.block)
        end
      end
      if %i[each_line each_line_rev].include?(s.name) && s.block && s.receiver
        bad(s, "`#{s.name}` takes no arguments") unless args.empty?
        src = recv_typed(s.receiver, Ty.scalar(:string))
        param = tui_block_param(s.block)
        inner = scoped do
          bind(param, Local.new(Ty.scalar(:string), param, false))
          stmts(s.block.body)
        end
        iter = s.name == :each_line_rev ? "#{src}.lines().rev()" : "#{src}.lines()"
        return "for #{param} in #{iter}.map(|__s| __s.to_string()) {\n#{RatatuiDsl.indent(inner, 4)}\n}"
      end
      if s.name == :times && s.block
        n = typed(s.receiver, Ty.scalar(:i64))
        return loop_over("0..(#{n})", s.block)
      end
      if @law
        bad(s, "a law runs actions, `press`, `tick`, `render`, and sets locals, then ends in a bool", code: "E-TUI-LAW",
               word: s.name, from: %w[press tick render] + @app.actions.keys)
      end
      bad(s, "this call is not a statement: write state with `@x = ...`, `@list[key].field = ...`, `@list << Model.new(...)`, `@list.delete(key)`, `@list.clear`, or `quit!`")
    end

    def list_mutation(s, slot, args)
      model = @app.models[slot.ty.name]
      case s.name
      when :<<, :push
        bad(s, "`#{s.name}` takes one #{model.name}") unless args.size == 1
        v = typed(args[0], Ty.new(kind: :record, name: model.name))
        "self.#{slot.name}.insert(#{v});"
      when :delete
        bad(s, "`delete` takes the key") unless args.size == 1
        k = typed(args[0], model.key_ty)
        "self.#{slot.name}.remove(&#{k});"
      when :clear
        bad(s, "`clear` takes no arguments") unless args.empty?
        "self.#{slot.name}.clear();"
      when :each
        bad(s, "`each` needs a block") unless s.block
        param = tui_block_param(s.block)
        inner = scoped do
          bind(param, Local.new(Ty.new(kind: :record, name: model.name), param, false))
          stmts(s.block.body)
        end
        "for #{param} in self.#{slot.name}.iter().cloned().collect::<Vec<_>>() {\n#{RatatuiDsl.indent(inner, 4)}\n}"
      else
        bad(s, "lists support `<<`, `delete`, `clear`, and `each` as statements", word: s.name, from: %w[<< push delete clear each])
      end
    end

    def loop_over(range, block)
      param = tui_block_param(block)
      inner = scoped do
        bind(param, Local.new(Ty.scalar(:i64), param, false))
        stmts(block.body)
      end
      "for #{param} in #{range} {\n#{RatatuiDsl.indent(inner, 4)}\n}"
    end

    def write_item(s, args)
      index = s.receiver
      slot = list_slot(index.receiver)
      bad(index, "only a state list is written by key: `@list[key].field = value`") unless slot
      model = @app.models[slot.ty.name]
      fname = s.name.to_s.delete_suffix("=")
      f = model.field(fname)
      bad(s, "#{model.name} has no field `#{fname}`", word: fname, from: model.fields.map(&:name)) unless f
      bad(s, "`#{fname}` is the key of #{model.name}: delete the item and insert a new one") if fname == model.key
      kargs = index.arguments&.arguments || []
      bad(index, "`[]` takes the key") unless kargs.size == 1 && args.size == 1
      k = typed(kargs[0], model.key_ty)
      v = typed(args[0], f.ty)
      "if let Some(__r) = self.#{slot.name}.get_mut(&#{k}) {\n    __r.#{fname} = #{v};\n}"
    end
  end
end
