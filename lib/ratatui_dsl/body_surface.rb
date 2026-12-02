# frozen_string_literal: true

module RatatuiDsl
  # The ratatui_dsl surface for R2rCore::Body:
  # - calls: `quit?` (bool), `screen` (law-only Screen handle)
  # - statements: `quit!` (actions/lifecycle), `press`/`tick`/`render` (laws)
  # - values: model fields, KeyedList queries, headless Screen accessors, and TUI string/number helpers.
  # Plain Ruby expressions (arithmetic, comparisons, boolean ops, if/unless, string interpolation,
  # core string methods) compile through R2rCore::Body itself.
  BODY_SURFACE = R2rCore::BodySurface.build(
    host: self,
    calls: {
      quit?: R2rCore::BodySurface.handler { |body, n, _env| body.quit_query_expr(n, body.call_args(n)) },
      screen: R2rCore::BodySurface.handler { |body, n, _env| body.screen_expr(n, body.call_args(n)) },
      sent?: R2rCore::BodySurface.handler { |body, n, _env| n.block.nil? ? body.sent_expr(n, body.call_args(n)) : nil }
    },
    statements: {
      quit!: R2rCore::BodySurface.handler { |body, s, _env| body.quit_stmt(s, body.call_args(s)) },
      press: R2rCore::BodySurface.handler { |body, s, _env| body.press_stmt(s, body.call_args(s)) },
      tick: R2rCore::BodySurface.handler { |body, s, _env| body.tick_stmt(s, body.call_args(s)) },
      render: R2rCore::BodySurface.handler { |body, s, _env| body.render_stmt(s, body.call_args(s)) }
    },
    values: {
      tui_record: R2rCore::BodySurface.handler { |body, n, _env, recv| body.field_read(n, recv[0], body.sym_to_ty(recv[1])) },
      tui_list: R2rCore::BodySurface.handler { |body, n, _env, recv| body.list_method(n, recv[0], body.sym_to_ty(recv[1]), body.call_args(n)) },
      tui_screen: R2rCore::BodySurface.handler { |body, n, _env, recv| body.screen_method(n, recv[0], body.call_args(n)) },
      string: R2rCore::BodySurface.handler { |body, n, _env, recv| body.tui_string_method(n, recv, body.call_args(n)) },
      i64: R2rCore::BodySurface.handler { |body, n, _env, recv| body.tui_num_method(n, recv, Ty.scalar(:i64), body.call_args(n)) },
      f64: R2rCore::BodySurface.handler { |body, n, _env, recv| body.tui_num_method(n, recv, Ty.scalar(:f64), body.call_args(n)) }
    }
  )
end
