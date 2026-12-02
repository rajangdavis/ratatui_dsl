# frozen_string_literal: true

module RatatuiDsl
  # Compiles one `view` body to pure Ratatui `draw(&self, area: Rect, buf: &mut Buffer)` Rust code.
  # Supports:
  # - Layout containers: `vstack`, `hstack` with constraints (`len:`, `fill:`, `pct:`, `min:`, `max:`, `gap:`)
  # - Chrome & overlays: `pane` (`Block`), `popup` (`Clear` + centered `Rect`), `spacer`
  # - Widgets: `text` (`Paragraph`), `list` (`List` + `ListState`), `table` (`Table` + `TableState`), `tabs` (`Tabs`)
  # - Composition & control flow: child view calls (plain or `props:`), `if`/`elsif`/`else`/`unless`.
  class ViewCompiler
    include Diag

    WIDGETS = %w[vstack hstack pane text spacer list table tabs popup].freeze
    CONSTRAINT_KEYS = %w[len fill pct percent min max h w].freeze
    STYLE_KEYS = %w[fg color bg bold dim italic underlined reversed].freeze
    BLOCK_KEYS = %w[title borders border_type border_color padding].freeze

    ANSI_COLORS = {
      "black" => "Color::Black",
      "red" => "Color::Red",
      "green" => "Color::Green",
      "yellow" => "Color::Yellow",
      "blue" => "Color::Blue",
      "magenta" => "Color::Magenta",
      "cyan" => "Color::Cyan",
      "gray" => "Color::Gray",
      "dark_gray" => "Color::DarkGray",
      "light_red" => "Color::LightRed",
      "light_green" => "Color::LightGreen",
      "light_yellow" => "Color::LightYellow",
      "light_blue" => "Color::LightBlue",
      "light_magenta" => "Color::LightMagenta",
      "light_cyan" => "Color::LightCyan",
      "white" => "Color::White",
      "reset" => "Color::Reset"
    }.freeze

    BORDERS = {
      "all" => "Borders::ALL",
      "none" => "Borders::NONE",
      "top" => "Borders::TOP",
      "bottom" => "Borders::BOTTOM",
      "left" => "Borders::LEFT",
      "right" => "Borders::RIGHT"
    }.freeze

    BORDER_TYPES = {
      "plain" => "BorderType::Plain",
      "rounded" => "BorderType::Rounded",
      "double" => "BorderType::Double",
      "thick" => "BorderType::Thick"
    }.freeze

    ALIGNMENTS = {
      "left" => "Alignment::Left",
      "center" => "Alignment::Center",
      "right" => "Alignment::Right"
    }.freeze

    def initialize(app, path, view)
      @app = app
      @path = path
      @view = view
      @children = []
      @tmp = 0
      locals = {}
      if view.kind == :props
        view.props.each { |name, ty| locals[name] = Local.new(ty, "props.#{name}", false) }
      end
      @expr = Expr.new(app, path, acc: "self", locals: locals)
    end

    def run
      stmts = @view.body&.body || []
      bad(@view.node, "view `#{@view.name}` cannot be empty", code: "E-TUI-VIEW") if stmts.empty?
      code = compile_region(stmts, "area")
      CompiledView.new(@view, code, @children.uniq)
    end

    private

    def fresh(base) = "__#{base}_#{@tmp += 1}"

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

    def only_keys(call, kw, allowed)
      kw.each { |k, v| bad(v, "`#{call.name}` takes no `#{k}:`", code: "E-TUI-VIEW", word: k, from: allowed) unless allowed.include?(k) }
    end

    def sym(node, what)
      bad(node, "#{what} must be a symbol", code: "E-TUI-VIEW") unless node.is_a?(Prism::SymbolNode)
      node.unescaped
    end

    def bool_lit(node, what)
      return true if node.is_a?(Prism::TrueNode)
      return false if node.is_a?(Prism::FalseNode)

      bad(node, "#{what} must be `true` or `false`", code: "E-TUI-VIEW")
    end

    # Is this statement (or conditional) strictly an overlay (`popup`, or a child view whose body
    # is strictly overlays) that renders over `area` rather than occupying a layout slot?
    def overlay_stmt?(node, seen = {})
      case node
      when Prism::CallNode
        return false unless node.receiver.nil?
        return true if node.name == :popup

        target = @app.views.values.find { |v| v.snake == node.name.to_s }
        return false unless target && !seen[target.name]

        body = target.body&.body || []
        !body.empty? && body.all? { |s| overlay_stmt?(s, seen.merge(target.name => true)) }
      when Prism::IfNode
        body = node.statements&.body || []
        !body.empty? && body.all? { |s| overlay_stmt?(s, seen) } &&
          (node.subsequent.nil? || overlay_branch?(node.subsequent, seen))
      when Prism::UnlessNode
        body = node.statements&.body || []
        !body.empty? && body.all? { |s| overlay_stmt?(s, seen) } &&
          (node.else_clause.nil? || overlay_branch?(node.else_clause, seen))
      else false
      end
    end

    def overlay_branch?(branch, seen = {})
      case branch
      when Prism::ElseNode
        body = branch.statements&.body || []
        !body.empty? && body.all? { |s| overlay_stmt?(s, seen) }
      when Prism::IfNode then overlay_stmt?(branch, seen)
      else false
      end
    end

    # Compiles a sequence of statements into `area`: overlays (`popup`) render after the main content
    # directly over `area`; multiple non-overlay statements implicitly stack vertically.
    def compile_region(stmts, area_var)
      overlays, main = stmts.partition { |s| overlay_stmt?(s) }
      parts = []
      if main.size == 1
        parts << compile_node(main[0], area_var)
      elsif main.size > 1
        parts << compile_stack(:vertical, main, {}, area_var)
      end
      overlays.each { |ov| parts << compile_node(ov, area_var) }
      parts.join("\n")
    end

    def compile_node(node, area_var)
      case node
      when Prism::IfNode, Prism::UnlessNode then compile_if(node, area_var)
      when Prism::CallNode then compile_call(node, area_var)
      else bad(node, "expected a widget or conditional in view, got #{nodename(node)}", code: "E-TUI-VIEW")
      end
    end

    def compile_if(node, area_var)
      cond = @expr.bool(node.predicate)
      cond = "!(#{cond})" if node.is_a?(Prism::UnlessNode)
      body = compile_region(node.statements&.body || [], area_var)
      out = "if #{cond} {\n#{RatatuiDsl.indent(body, 4)}\n}"
      els = node.is_a?(Prism::UnlessNode) ? node.else_clause : node.subsequent
      case els
      when nil then out
      when Prism::ElseNode
        ebody = compile_region(els.statements&.body || [], area_var)
        "#{out} else {\n#{RatatuiDsl.indent(ebody, 4)}\n}"
      when Prism::IfNode
        "#{out} else #{compile_if(els, area_var)}"
      end
    end

    def compile_call(call, area_var)
      bad(call, "unexpected receiver in view widget call", code: "E-TUI-VIEW") if call.receiver
      case call.name
      when :vstack then compile_box_stack(:vertical, call, area_var)
      when :hstack then compile_box_stack(:horizontal, call, area_var)
      when :pane then compile_pane(call, area_var)
      when :text then compile_text(call, area_var)
      when :spacer then compile_spacer(call)
      when :list then compile_list(call, area_var)
      when :table then compile_table(call, area_var)
      when :tabs then compile_tabs(call, area_var)
      when :popup then compile_popup(call, area_var)
      else compile_child_view(call, area_var)
      end
    end

    def compile_box_stack(dir, call, area_var)
      pos, kw = args(call)
      only_keys(call, kw, CONSTRAINT_KEYS + %w[gap])
      bad(call, "`#{call.name} do ... end` takes a block of child widgets", code: "E-TUI-VIEW") unless pos.empty? && call.block.is_a?(Prism::BlockNode)
      stmts = call.block.body&.body || []
      return "" if stmts.empty?

      compile_stack(dir, stmts, kw, area_var)
    end

    def has_layout_node?(nodes)
      nodes.any? do |n|
        next false if overlay_stmt?(n)

        case n
        when Prism::CallNode then true
        when Prism::IfNode
          has_layout_node?(n.statements&.body || []) || (n.subsequent && has_layout_branch?(n.subsequent))
        when Prism::UnlessNode
          has_layout_node?(n.statements&.body || []) || (n.else_clause && has_layout_branch?(n.else_clause))
        else true
        end
      end
    end

    def has_layout_branch?(branch)
      case branch
      when Prism::ElseNode then has_layout_node?(branch.statements&.body || [])
      when Prism::IfNode then has_layout_node?([branch])
      else false
      end
    end

    def compile_stack(dir, stmts, kw, area_var)
      overlays, children = stmts.partition { |s| overlay_stmt?(s) }
      unless has_layout_node?(children)
        return overlays.map { |ov| compile_node(ov, area_var) }.join("\n")
      end

      direction = dir == :vertical ? "Direction::Vertical" : "Direction::Horizontal"
      gap_code = kw["gap"] ? ".spacing(#{@expr.recv_typed(kw['gap'], Ty.scalar(:i64))}.clamp(0, u16::MAX as i64) as u16)" : ""
      cs_var = fresh("constraints")
      chunks_var = fresh("chunks")
      iter_var = fresh("chunks_iter")

      collect_lines = ["let mut #{cs_var}: Vec<Constraint> = Vec::new();"]
      render_lines = ["let mut #{iter_var} = #{chunks_var}.iter().copied();"]
      nested_overlay_lines = []

      children.each do |child|
        c = emit_constraint_collect(child, cs_var)
        collect_lines << c unless c.empty?
        r = emit_child_render(child, iter_var)
        render_lines << r unless r.empty?
        ov = emit_nested_overlays(child, area_var)
        nested_overlay_lines << ov unless ov.empty?
      end

      out = []
      out << "{"
      out << RatatuiDsl.indent(collect_lines.join("\n"), 4)
      out << "    let #{chunks_var} = Layout::default().direction(#{direction}).constraints(#{cs_var})#{gap_code}.split(#{area_var});"
      out << RatatuiDsl.indent(render_lines.join("\n"), 4)
      nested_overlay_lines.each { |ov| out << RatatuiDsl.indent(ov, 4) }
      overlays.each { |ov| out << RatatuiDsl.indent(compile_node(ov, area_var), 4) }
      out << "}"
      out.join("\n")
    end

    def emit_nested_overlays(node, area_var)
      return compile_node(node, area_var) if overlay_stmt?(node)

      case node
      when Prism::IfNode, Prism::UnlessNode
        cond = @expr.bool(node.predicate)
        cond = "!(#{cond})" if node.is_a?(Prism::UnlessNode)
        inner = (node.statements&.body || []).map { |s| emit_nested_overlays(s, area_var) }.reject(&:empty?).join("\n")
        els = node.is_a?(Prism::UnlessNode) ? node.else_clause : node.subsequent
        einner = case els
                 when nil then ""
                 when Prism::ElseNode
                   (els.statements&.body || []).map { |s| emit_nested_overlays(s, area_var) }.reject(&:empty?).join("\n")
                 when Prism::IfNode
                   emit_nested_overlays(els, area_var)
                 else ""
                 end
        return "" if inner.empty? && einner.empty?

        out = "if #{cond} {\n#{RatatuiDsl.indent(inner, 4)}\n}"
        return out if einner.empty?

        els.is_a?(Prism::IfNode) ? "#{out} else #{einner}" : "#{out} else {\n#{RatatuiDsl.indent(einner, 4)}\n}"
      else
        ""
      end
    end

    def emit_constraint_collect(node, cs_var)
      return "" if overlay_stmt?(node)

      case node
      when Prism::IfNode, Prism::UnlessNode
        cond = @expr.bool(node.predicate)
        cond = "!(#{cond})" if node.is_a?(Prism::UnlessNode)
        inner = (node.statements&.body || []).map { |s| emit_constraint_collect(s, cs_var) }.reject(&:empty?).join("\n")
        out = "if #{cond} {\n#{RatatuiDsl.indent(inner, 4)}\n}"
        els = node.is_a?(Prism::UnlessNode) ? node.else_clause : node.subsequent
        case els
        when nil then out
        when Prism::ElseNode
          einner = (els.statements&.body || []).map { |s| emit_constraint_collect(s, cs_var) }.reject(&:empty?).join("\n")
          "#{out} else {\n#{RatatuiDsl.indent(einner, 4)}\n}"
        when Prism::IfNode
          "#{out} else #{emit_constraint_collect(els, cs_var)}"
        end
      when Prism::CallNode
        "#{cs_var}.push(#{constraint_of(node)});"
      else
        bad(node, "expected a widget or conditional inside stack, got #{nodename(node)}", code: "E-TUI-VIEW")
      end
    end

    def emit_child_render(node, iter_var)
      return "" if overlay_stmt?(node)

      case node
      when Prism::IfNode, Prism::UnlessNode
        cond = @expr.bool(node.predicate)
        cond = "!(#{cond})" if node.is_a?(Prism::UnlessNode)
        inner = (node.statements&.body || []).map { |s| emit_child_render(s, iter_var) }.reject(&:empty?).join("\n")
        out = "if #{cond} {\n#{RatatuiDsl.indent(inner, 4)}\n}"
        els = node.is_a?(Prism::UnlessNode) ? node.else_clause : node.subsequent
        case els
        when nil then out
        when Prism::ElseNode
          einner = (els.statements&.body || []).map { |s| emit_child_render(s, iter_var) }.reject(&:empty?).join("\n")
          "#{out} else {\n#{RatatuiDsl.indent(einner, 4)}\n}"
        when Prism::IfNode
          "#{out} else #{emit_child_render(els, iter_var)}"
        end
      when Prism::CallNode
        slot_var = fresh("slot")
        body = compile_node(node, slot_var)
        if body.empty?
          "let _ = #{iter_var}.next();"
        else
          "if let Some(#{slot_var}) = #{iter_var}.next() {\n#{RatatuiDsl.indent(body, 4)}\n}"
        end
      else
        bad(node, "expected a widget or conditional inside stack", code: "E-TUI-VIEW")
      end
    end

    def constraint_of(call)
      _, kw = args(call)
      present = CONSTRAINT_KEYS.select { |k| kw.key?(k) }
      bad(call, "widget `#{call.name}` takes at most one layout constraint (#{present.join(', ')})", code: "E-TUI-VIEW") if present.size > 1
      return "Constraint::Fill(1)" if present.empty?

      k = present.first
      val = "#{@expr.recv_typed(kw[k], Ty.scalar(:i64))}.clamp(0, u16::MAX as i64) as u16"
      case k
      when "len", "h", "w" then "Constraint::Length(#{val})"
      when "fill" then "Constraint::Fill(#{val})"
      when "pct", "percent" then "Constraint::Percentage(#{@expr.recv_typed(kw[k], Ty.scalar(:i64))}.clamp(0, 100) as u16)"
      when "min" then "Constraint::Min(#{val})"
      when "max" then "Constraint::Max(#{val})"
      end
    end

    def compile_pane(call, area_var)
      pos, kw = args(call)
      only_keys(call, kw, CONSTRAINT_KEYS + BLOCK_KEYS + STYLE_KEYS)
      bad(call, "`pane` takes optional keywords and a block", code: "E-TUI-VIEW") unless pos.empty? && call.block.is_a?(Prism::BlockNode)
      block_var = fresh("block")
      inner_var = fresh("inner")
      stmts = call.block.body&.body || []
      inner_code = stmts.empty? ? "" : compile_region(stmts, inner_var)
      lines = [
        "{",
        "    let #{block_var} = #{build_block(kw, default_borders: 'all')};"
      ]
      lines << "    let #{inner_var} = #{block_var}.inner(#{area_var});" unless inner_code.empty?
      lines << "    #{block_var}.render(#{area_var}, buf);"
      lines << RatatuiDsl.indent(inner_code, 4) unless inner_code.empty?
      lines << "}"
      lines.join("\n")
    end

    def compile_text(call, area_var)
      pos, kw = args(call)
      only_keys(call, kw, CONSTRAINT_KEYS + STYLE_KEYS + %w[wrap align scroll])
      bad(call, "`text expr` takes one string expression and no block", code: "E-TUI-VIEW") unless pos.size == 1 && call.block.nil?
      str_code = @expr.typed(pos[0], Ty.scalar(:string))
      chain = "Paragraph::new(#{str_code})"
      style = build_style(kw)
      chain += ".style(#{style})" if style
      if kw["align"]
        al = sym(kw["align"], "align:")
        rust_al = ALIGNMENTS[al]
        bad(kw["align"], "unknown alignment `:#{al}`", code: "E-TUI-VIEW", word: al, from: ALIGNMENTS.keys) unless rust_al
        chain += ".alignment(#{rust_al})"
      end
      if kw["wrap"] && bool_lit(kw["wrap"], "wrap:")
        chain += ".wrap(Wrap { trim: false })"
      end
      if kw["scroll"]
        sc = "#{@expr.recv_typed(kw['scroll'], Ty.scalar(:i64))}.clamp(0, u16::MAX as i64) as u16"
        chain += ".scroll((#{sc}, 0))"
      end
      "#{chain}.render(#{area_var}, buf);"
    end

    def compile_spacer(call)
      pos, kw = args(call)
      only_keys(call, kw, CONSTRAINT_KEYS)
      bad(call, "`spacer` takes only layout constraint keywords (e.g. `spacer fill: 1`)", code: "E-TUI-VIEW") unless pos.empty? && call.block.nil?
      ""
    end

    # list items: @runs, selected: @sel, highlight: "> ", highlight_fg: ..., highlight_bg: ..., title: ... do |r| ... end
    # Also accepts `items: @runs.select { |r| ... }`.
    def compile_list(call, area_var)
      pos, kw = args(call)
      allowed = CONSTRAINT_KEYS + BLOCK_KEYS + STYLE_KEYS + %w[items selected highlight highlight_fg highlight_bg highlight_bold]
      only_keys(call, kw, allowed)
      bad(call, "`list items: @list do |item| ... end` requires `items:` and a block", code: "E-TUI-VIEW") unless pos.empty? && kw["items"] && call.block.is_a?(Prism::BlockNode)

      iter_code, model = compile_items_source(kw["items"])
      param = @expr.tui_block_param(call.block)
      item_expr = nil
      @expr.scoped do
        @expr.bind(param, Local.new(Ty.new(kind: :record, name: model.name), param, false))
        item_expr = @expr.typed(@expr.body_expr(call.block.body, "list item"), Ty.scalar(:string))
      end

      items_var = fresh("items")
      len_var = fresh("len")
      list_var = fresh("list")
      state_var = fresh("list_state")

      lines = [
        "{",
        "    let #{items_var}: Vec<ListItem> = #{iter_code}.map(|#{param}| ListItem::new(Line::from(#{item_expr}))).collect();",
        "    let #{len_var} = #{items_var}.len();"
      ]
      chain = "List::new(#{items_var})"
      if kw.keys.any? { |k| BLOCK_KEYS.include?(k) }
        chain += ".block(#{build_block(kw, default_borders: 'all')})"
      end
      style = build_style(kw)
      chain += ".style(#{style})" if style
      if kw["highlight"]
        chain += ".highlight_symbol(Line::from(#{@expr.typed(kw['highlight'], Ty.scalar(:string))}))"
      end
      hstyle = build_highlight_style(kw)
      chain += ".highlight_style(#{hstyle})" if hstyle
      lines << "    let #{list_var} = #{chain};"
      if kw["selected"]
        sel_code = @expr.typed(kw["selected"], Ty.scalar(:i64))
        lines << "    let mut #{state_var} = ListState::default();"
        lines << "    let __sel = #{sel_code};"
        lines << "    if __sel >= 0 && (__sel as usize) < #{len_var} { #{state_var}.select(Some(__sel as usize)); }"
        lines << "    StatefulWidget::render(#{list_var}, #{area_var}, buf, &mut #{state_var});"
      else
        lines << "    let _ = #{len_var};"
        lines << "    Widget::render(#{list_var}, #{area_var}, buf);"
      end
      lines << "}"
      lines.join("\n")
    end

    # table items: @runs, headers: ["ID", "Name"], widths: [len(6), fill(1)], selected: @sel do |r| [r.id.to_s, r.name] end
    def compile_table(call, area_var)
      pos, kw = args(call)
      allowed = CONSTRAINT_KEYS + BLOCK_KEYS + STYLE_KEYS +
                %w[items headers widths selected highlight highlight_fg highlight_bg highlight_bold header_fg header_bg column_spacing]
      only_keys(call, kw, allowed)
      bad(call, "`table items: @list, widths: [...] do |row| [...] end` requires `items:`, `widths:`, and a block", code: "E-TUI-VIEW") unless pos.empty? && kw["items"] && kw["widths"] && call.block.is_a?(Prism::BlockNode)

      iter_code, model = compile_items_source(kw["items"])
      widths_code, widths_count = compile_column_widths(kw["widths"])
      param = @expr.tui_block_param(call.block)
      cells_code = nil
      @expr.scoped do
        @expr.bind(param, Local.new(Ty.new(kind: :record, name: model.name), param, false))
        arr = @expr.body_expr(call.block.body, "table row")
        bad(arr, "table block must return an array of column strings, e.g. `[r.id.to_s, r.name]`", code: "E-TUI-VIEW") unless arr.is_a?(Prism::ArrayNode)
        if arr.elements.size != widths_count
          bad(arr, "table row has #{arr.elements.size} column(s), but `widths:` declares #{widths_count}", code: "E-TUI-VIEW")
        end
        cells = arr.elements.map { |el| "Cell::from(#{@expr.typed(el, Ty.scalar(:string))})" }
        cells_code = "Row::new(vec![#{cells.join(', ')}])"
      end

      rows_var = fresh("rows")
      len_var = fresh("len")
      tbl_var = fresh("table")
      state_var = fresh("table_state")

      lines = [
        "{",
        "    let #{rows_var}: Vec<Row> = #{iter_code}.map(|#{param}| #{cells_code}).collect();",
        "    let #{len_var} = #{rows_var}.len();"
      ]
      chain = "Table::new(#{rows_var}, #{widths_code})"
      if kw["headers"]
        hnode = kw["headers"]
        bad(hnode, "`headers:` must be an array of strings", code: "E-TUI-VIEW") unless hnode.is_a?(Prism::ArrayNode)
        if hnode.elements.size != widths_count
          bad(hnode, "table `headers:` has #{hnode.elements.size} column(s), but `widths:` declares #{widths_count}", code: "E-TUI-VIEW")
        end
        hcells = hnode.elements.map { |el| "Cell::from(#{@expr.typed(el, Ty.scalar(:string))})" }
        hstyle = build_prefixed_style(kw, "header_", default_bold: true)
        chain += ".header(Row::new(vec![#{hcells.join(', ')}]).style(#{hstyle}))"
      end
      if kw["column_spacing"]
        chain += ".column_spacing(#{@expr.recv_typed(kw['column_spacing'], Ty.scalar(:i64))}.clamp(0, u16::MAX as i64) as u16)"
      end
      if kw.keys.any? { |k| BLOCK_KEYS.include?(k) }
        chain += ".block(#{build_block(kw, default_borders: 'all')})"
      end
      style = build_style(kw)
      chain += ".style(#{style})" if style
      if kw["highlight"]
        chain += ".highlight_symbol(#{@expr.typed(kw['highlight'], Ty.scalar(:string))})"
      end
      hstyle = build_highlight_style(kw)
      chain += ".row_highlight_style(#{hstyle})" if hstyle
      lines << "    let #{tbl_var} = #{chain};"
      if kw["selected"]
        sel_code = @expr.typed(kw["selected"], Ty.scalar(:i64))
        lines << "    let mut #{state_var} = TableState::default();"
        lines << "    let __sel = #{sel_code};"
        lines << "    if __sel >= 0 && (__sel as usize) < #{len_var} { #{state_var}.select(Some(__sel as usize)); }"
        lines << "    StatefulWidget::render(#{tbl_var}, #{area_var}, buf, &mut #{state_var});"
      else
        lines << "    let _ = #{len_var};"
        lines << "    Widget::render(#{tbl_var}, #{area_var}, buf);"
      end
      lines << "}"
      lines.join("\n")
    end

    # tabs items: ["Runs", "Logs"], selected: @tab, divider: " | "
    def compile_tabs(call, area_var)
      pos, kw = args(call)
      allowed = CONSTRAINT_KEYS + BLOCK_KEYS + STYLE_KEYS + %w[items selected divider highlight_fg highlight_bg highlight_bold]
      only_keys(call, kw, allowed)
      bad(call, "`tabs items: [...], selected: @tab` requires `items:` and no block", code: "E-TUI-VIEW") unless pos.empty? && kw["items"] && call.block.nil?
      inode = kw["items"]
      bad(inode, "`tabs items:` must be an array of string expressions", code: "E-TUI-VIEW") unless inode.is_a?(Prism::ArrayNode)
      titles = inode.elements.map { |el| "Line::from(#{@expr.typed(el, Ty.scalar(:string))})" }
      chain = "Tabs::new(vec![#{titles.join(', ')}])"
      if kw["selected"]
        sel_code = @expr.typed(kw["selected"], Ty.scalar(:i64))
        tab_count = inode.elements.size
        chain += ".select({ let __s = #{sel_code}; (__s >= 0 && (__s as usize) < #{tab_count}).then_some(__s as usize) })"
      end
      if kw["divider"]
        chain += ".divider(#{@expr.typed(kw['divider'], Ty.scalar(:string))})"
      end
      if kw.keys.any? { |k| BLOCK_KEYS.include?(k) }
        chain += ".block(#{build_block(kw, default_borders: 'all')})"
      end
      style = build_style(kw)
      chain += ".style(#{style})" if style
      hstyle = build_highlight_style(kw)
      chain += ".highlight_style(#{hstyle})" if hstyle
      "#{chain}.render(#{area_var}, buf);"
    end

    # popup width_pct: 60, height_pct: 40, title: "Confirm" do ... end
    # Also accepts fixed cells `w:` / `h:`. Always renders Clear before its Block + children.
    def compile_popup(call, area_var)
      pos, kw = args(call)
      allowed = BLOCK_KEYS + STYLE_KEYS + %w[width_pct height_pct w h]
      only_keys(call, kw, allowed)
      bad(call, "`popup` takes optional sizing/block keywords and a block", code: "E-TUI-VIEW") unless pos.empty? && call.block.is_a?(Prism::BlockNode)

      pop_var = fresh("popup")
      block_var = fresh("pop_block")
      inner_var = fresh("pop_inner")

      pw = if kw["w"]
             "#{@expr.recv_typed(kw['w'], Ty.scalar(:i64))}.max(1).min(#{area_var}.width as i64) as u16"
           else
             pct = kw["width_pct"] ? "#{@expr.recv_typed(kw['width_pct'], Ty.scalar(:i64))}.clamp(1, 100) as u32" : "60u32"
             "(((#{area_var}.width as u32) * (#{pct})) / 100).max(1).min(#{area_var}.width as u32) as u16"
           end
      ph = if kw["h"]
             "#{@expr.recv_typed(kw['h'], Ty.scalar(:i64))}.max(1).min(#{area_var}.height as i64) as u16"
           else
             pct = kw["height_pct"] ? "#{@expr.recv_typed(kw['height_pct'], Ty.scalar(:i64))}.clamp(1, 100) as u32" : "40u32"
             "(((#{area_var}.height as u32) * (#{pct})) / 100).max(1).min(#{area_var}.height as u32) as u16"
           end

      stmts = call.block.body&.body || []
      inner_code = stmts.empty? ? "" : compile_region(stmts, inner_var)
      lines = [
        "{",
        "    let __pw = #{pw};",
        "    let __ph = #{ph};",
        "    let #{pop_var} = Rect::new(",
        "        #{area_var}.x.saturating_add(#{area_var}.width.saturating_sub(__pw) / 2),",
        "        #{area_var}.y.saturating_add(#{area_var}.height.saturating_sub(__ph) / 2),",
        "        __pw,",
        "        __ph,",
        "    );",
        "    Clear.render(#{pop_var}, buf);",
        "    let #{block_var} = #{build_block(kw, default_borders: 'all')};"
      ]
      lines << "    let #{inner_var} = #{block_var}.inner(#{pop_var});" unless inner_code.empty?
      lines << "    #{block_var}.render(#{pop_var}, buf);"
      lines << RatatuiDsl.indent(inner_code, 4) unless inner_code.empty?
      lines << "}"
      lines.join("\n")
    end

    def compile_child_view(call, area_var)
      target = @app.views.values.find { |v| v.snake == call.name.to_s }
      unless target
        known = WIDGETS + @app.views.values.map(&:snake)
        bad(call, "unknown widget or view `#{call.name}`", code: "E-TUI-VIEW", word: call.name, from: known)
      end
      bad(call, "child view `#{call.name}` does not take a block", code: "E-TUI-VIEW") if call.block
      pos, kw = args(call)
      bad(call, "child view `#{call.name}` takes keyword props only, not positional arguments", code: "E-TUI-VIEW") unless pos.empty?
      @children << target.name
      prop_kw = kw.reject { |k, _| CONSTRAINT_KEYS.include?(k) }
      if target.kind == :plain
        only_keys(call, prop_kw, [])
        "self.render_#{target.snake}(#{area_var}, buf);"
      else
        only_keys(call, prop_kw, target.props.keys)
        missing = target.props.keys - prop_kw.keys
        bad(call, "view `#{target.name}` is missing prop(s): #{missing.map { |m| "`#{m}:`" }.join(', ')}", code: "E-TUI-VIEW") unless missing.empty?
        inits = target.props.map { |pname, ty| "#{pname}: #{@expr.typed(prop_kw[pname], ty)}" }
        "self.render_#{target.snake}(#{area_var}, buf, &#{target.props_struct} { #{inits.join(', ')} });"
      end
    end

    # Compiles `items: @list` or `items: @list.select { |x| ... }` / `@list.reject { |x| ... }`.
    # -> [rust_iter_expr, Model]
    def compile_items_source(node)
      if node.is_a?(Prism::InstanceVariableReadNode)
        slot = @app.slot(node.name.to_s.delete_prefix("@"))
        bad(node, "`items:` expects a state `list`; `#{node.name}` is not one", code: "E-TUI-VIEW",
                  word: node.name.to_s.delete_prefix("@"), from: @app.lists.map(&:name)) unless slot&.kind == :list
        return ["self.#{slot.name}.iter()", @app.models[slot.ty.name]]
      end
      if node.is_a?(Prism::CallNode) && %i[select reject].include?(node.name) && node.block
        bad(node, "`#{node.name}` takes no arguments", code: "E-TUI-VIEW") if node.arguments
        base_iter, model = compile_items_source(node.receiver)
        param = @expr.tui_block_param(node.block)
        pred = nil
        @expr.scoped do
          @expr.bind(param, Local.new(Ty.new(kind: :record, name: model.name), param, false))
          pred = @expr.bool(@expr.body_expr(node.block.body, "`#{node.name}` predicate"))
        end
        pred = "!(#{pred})" if node.name == :reject
        return ["#{base_iter}.filter(|#{param}| #{pred})", model]
      end
      bad(node, "`items:` must be `@list` (optionally chained with `.select { |x| ... }` / `.reject { |x| ... }`)", code: "E-TUI-VIEW")
    end

    def compile_column_widths(node)
      bad(node, "`widths:` must be a non-empty array like `[len(6), fill(1), pct(30)]`", code: "E-TUI-VIEW") unless node.is_a?(Prism::ArrayNode) && !node.elements.empty?
      parts = node.elements.map do |el|
        if el.is_a?(Prism::IntegerNode)
          "Constraint::Length(#{el.value.clamp(0, 65_535)}u16)"
        elsif el.is_a?(Prism::CallNode) && el.receiver.nil? && el.block.nil?
          cargs = el.arguments&.arguments || []
          bad(el, "`#{el.name}(n)` takes one integer", code: "E-TUI-VIEW") unless cargs.size == 1
          n = "#{@expr.recv_typed(cargs[0], Ty.scalar(:i64))}.clamp(0, u16::MAX as i64) as u16"
          case el.name
          when :len then "Constraint::Length(#{n})"
          when :fill then "Constraint::Fill(#{n})"
          when :pct, :percent then "Constraint::Percentage(#{@expr.recv_typed(cargs[0], Ty.scalar(:i64))}.clamp(0, 100) as u16)"
          when :min then "Constraint::Min(#{n})"
          when :max then "Constraint::Max(#{n})"
          else bad(el, "unknown column constraint `#{el.name}`", code: "E-TUI-VIEW", word: el.name, from: %w[len fill pct min max])
          end
        else
          bad(el, "column width must be `len(n)`, `fill(n)`, `pct(n)`, `min(n)`, `max(n)`, or an integer", code: "E-TUI-VIEW")
        end
      end
      ["vec![#{parts.join(', ')}]", parts.size]
    end

    def build_block(kw, default_borders: "all")
      bname = kw["borders"] ? sym(kw["borders"], "borders:") : default_borders
      rust_borders = BORDERS[bname]
      bad(kw["borders"], "unknown `borders: :#{bname}`", code: "E-TUI-VIEW", word: bname, from: BORDERS.keys) unless rust_borders
      chain = "Block::default().borders(#{rust_borders})"
      if kw["border_type"]
        bt = sym(kw["border_type"], "border_type:")
        rust_bt = BORDER_TYPES[bt]
        bad(kw["border_type"], "unknown `border_type: :#{bt}`", code: "E-TUI-VIEW", word: bt, from: BORDER_TYPES.keys) unless rust_bt
        chain += ".border_type(#{rust_bt})"
      end
      if kw["title"]
        chain += ".title(Line::from(#{@expr.typed(kw['title'], Ty.scalar(:string))}))"
      end
      if kw["border_color"]
        chain += ".border_style(Style::default().fg(#{compile_color(kw['border_color'])}))"
      end
      if kw["padding"]
        p = "#{@expr.recv_typed(kw['padding'], Ty.scalar(:i64))}.clamp(0, u16::MAX as i64) as u16"
        chain += ".padding(Padding::uniform(#{p}))"
      end
      style = build_style(kw)
      chain += ".style(#{style})" if style
      chain
    end

    def build_style(kw)
      parts = []
      fg_node = kw["fg"] || kw["color"]
      parts << ".fg(#{compile_color(fg_node)})" if fg_node
      parts << ".bg(#{compile_color(kw['bg'])})" if kw["bg"]
      mods = []
      mods << "Modifier::BOLD" if kw["bold"] && bool_lit(kw["bold"], "bold:")
      mods << "Modifier::DIM" if kw["dim"] && bool_lit(kw["dim"], "dim:")
      mods << "Modifier::ITALIC" if kw["italic"] && bool_lit(kw["italic"], "italic:")
      mods << "Modifier::UNDERLINED" if kw["underlined"] && bool_lit(kw["underlined"], "underlined:")
      mods << "Modifier::REVERSED" if kw["reversed"] && bool_lit(kw["reversed"], "reversed:")
      mods.each { |m| parts << ".add_modifier(#{m})" }
      return nil if parts.empty?

      "Style::default()#{parts.join}"
    end

    def build_highlight_style(kw)
      parts = []
      parts << ".fg(#{compile_color(kw['highlight_fg'])})" if kw["highlight_fg"]
      parts << ".bg(#{compile_color(kw['highlight_bg'])})" if kw["highlight_bg"]
      parts << ".add_modifier(Modifier::BOLD)" if kw["highlight_bold"] && bool_lit(kw["highlight_bold"], "highlight_bold:")
      return nil if parts.empty?

      "Style::default()#{parts.join}"
    end

    def build_prefixed_style(kw, prefix, default_bold: false)
      parts = []
      parts << ".fg(#{compile_color(kw["#{prefix}fg"])})" if kw["#{prefix}fg"]
      parts << ".bg(#{compile_color(kw["#{prefix}bg"])})" if kw["#{prefix}bg"]
      parts << ".add_modifier(Modifier::BOLD)" if default_bold
      "Style::default()#{parts.join}"
    end

    def compile_color(node)
      if node.is_a?(Prism::SymbolNode)
        name = node.unescaped
        return ANSI_COLORS[name] if ANSI_COLORS.key?(name)

        slot = @app.slot(name)
        return "rgb(self.#{slot.name})" if slot&.token == :color

        known = ANSI_COLORS.keys + @app.theme_tokens.map(&:name)
        bad(node, "unknown color `:#{name}`", code: "E-TUI-THEME", word: name, from: known)
      end
      "rgb(#{@expr.typed(node, Ty.scalar(:i64))})"
    end
  end
end
