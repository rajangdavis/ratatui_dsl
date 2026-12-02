# typed: strict
# Static Sorbet RBI declarations for the ratatui_dsl .rbst DSL surface.

module Kernel
  sig { params(name: String, backend: Symbol, blk: T.proc.bind(RatatuiDsl::TuiScope).void).void }
  def tui(name, backend: :buffer, &blk); end

  sig { params(dsl: Symbol, blk: T.proc.bind(RatatuiDsl::TuiScope).void).void }
  def fragment(dsl:, &blk); end
end

module RatatuiDsl
  class ScreenHandle
    sig { params(y: Integer).returns(String) }
    def row(y); end

    sig { params(y: Integer).returns(String) }
    def raw_row(y); end

    sig { params(x: Integer, y: Integer).returns(String) }
    def at(x, y); end

    sig { params(needle: String).returns(T::Boolean) }
    def contains?(needle); end

    sig { returns(String) }
    def dump; end

    sig { returns(Integer) }
    def width; end

    sig { returns(Integer) }
    def height; end
  end

  class ModelScope
    sig { params(name: Symbol, type: Symbol).void }
    def field(name, type); end
  end

  class StateScope
    sig { params(name: Symbol, type: Symbol, default: T.untyped).void }
    def field(name, type, default: nil); end

    sig { params(name: Symbol, of: Symbol).void }
    def list(name, of:); end

    sig { params(name: Symbol, type: Symbol, blk: T.proc.returns(T.untyped)).void }
    def derive(name, type, &blk); end
  end

  class ThemeScope
    sig { params(name: Symbol, rgb: Integer).void }
    def color(name, rgb); end
  end

  class KeysScope
    sig { params(keystroke: String, action: Symbol).void }
    def key(keystroke, action); end

    sig { params(action: Symbol).void }
    def typed(action); end
  end

  class ActionScope
    sig { void }
    def quit!; end

    sig { returns(T::Boolean) }
    def quit?; end
  end

  class LawScope < ActionScope
    sig { params(keystroke: String).void }
    def press(keystroke); end

    sig { void }
    def tick; end

    sig { params(width: T.nilable(Integer), height: T.nilable(Integer)).void }
    def render(width = nil, height = nil); end

    sig { returns(ScreenHandle) }
    def screen; end

    sig { params(effect: T.untyped).returns(T::Boolean) }
    def sent?(effect); end
  end

  class ViewScope
    sig { params(kwargs: T.untyped, blk: T.proc.bind(ViewScope).void).void }
    def vstack(**kwargs, &blk); end

    sig { params(kwargs: T.untyped, blk: T.proc.bind(ViewScope).void).void }
    def hstack(**kwargs, &blk); end

    sig { params(kwargs: T.untyped, blk: T.proc.bind(ViewScope).void).void }
    def pane(**kwargs, &blk); end

    sig { params(content: String, kwargs: T.untyped).void }
    def text(content, **kwargs); end

    sig { params(kwargs: T.untyped).void }
    def spacer(**kwargs); end

    sig { params(items: T.untyped, kwargs: T.untyped, blk: T.proc.params(item: T.untyped).returns(String)).void }
    def list(items:, **kwargs, &blk); end

    sig { params(items: T.untyped, widths: T::Array[T.untyped], kwargs: T.untyped, blk: T.proc.params(item: T.untyped).returns(T::Array[String])).void }
    def table(items:, widths:, **kwargs, &blk); end

    sig { params(items: T::Array[String], kwargs: T.untyped).void }
    def tabs(items:, **kwargs); end

    sig { params(kwargs: T.untyped, blk: T.proc.bind(ViewScope).void).void }
    def popup(**kwargs, &blk); end

    sig { params(n: Integer).returns(T.untyped) }
    def len(n); end

    sig { params(n: Integer).returns(T.untyped) }
    def fill(n); end

    sig { params(n: Integer).returns(T.untyped) }
    def pct(n); end

    sig { params(n: Integer).returns(T.untyped) }
    def min(n); end

    sig { params(n: Integer).returns(T.untyped) }
    def max(n); end
  end

  class TuiScope
    sig { params(path: String).void }
    def require_relative(path); end

    sig { params(name: Symbol).void }
    def use_bindings(name); end

    sig { params(name: Symbol, key: Symbol, blk: T.proc.bind(ModelScope).void).void }
    def model(name, key:, &blk); end

    sig { params(blk: T.proc.bind(StateScope).void).void }
    def state(&blk); end

    sig { params(blk: T.proc.bind(ThemeScope).void).void }
    def theme(&blk); end

    sig { params(blk: T.proc.bind(ActionScope).void).void }
    def on_start(&blk); end

    sig { params(every: Integer, blk: T.proc.bind(ActionScope).void).void }
    def on_tick(every: 250, &blk); end

    sig { params(name: Symbol, params: T.untyped, blk: T.proc.bind(ActionScope).void).void }
    def action(name, **params, &blk); end

    sig { params(keystroke: String, action: Symbol, always: T::Boolean).void }
    def key(keystroke, action, always: false); end

    sig { params(kwargs: T.untyped, blk: T.proc.bind(KeysScope).void).void }
    def keys(**kwargs, &blk); end

    sig { params(action: Symbol).void }
    def typed(action); end

    sig { params(name: Symbol, props: T.nilable(T::Hash[Symbol, Symbol]), blk: T.proc.bind(ViewScope).void).void }
    def view(name, props: nil, &blk); end

    sig { params(name: Symbol).void }
    def root(name); end

    sig { params(name: Symbol, forall: T.nilable(Symbol), cases: T.nilable(Integer), blk: T.proc.bind(LawScope).returns(T::Boolean)).void }
    def law(name, forall: nil, cases: nil, &blk); end
  end
end
