# frozen_string_literal: true

module RatatuiDsl
  # Value types in ratatui_dsl expressions, models, state slots, and view props.
  Ty = Data.define(:kind, :name) do
    def self.scalar(kind) = new(kind: kind.to_sym, name: nil)
    def scalar? = %i[i64 f64 bool string].include?(kind)
    def num? = %i[i64 f64].include?(kind)
    def to_s = name ? "#{kind}(#{name})" : kind.to_s

    def rust
      case kind
      when :i64, :f64, :bool then kind.to_s
      when :string then "String"
      when :record then name
      when :list then "KeyedList<#{name}>"
      when :strings then "Vec<String>"
      when :i64s then "Vec<i64>"
      when :f64s then "Vec<f64>"
      when :screen then "Screen"
      else raise ArgumentError, "unknown Ty kind: #{kind.inspect}"
      end
    end
  end

  SCALARS = %i[i64 f64 bool string].freeze
  BACKENDS = %i[buffer crossterm].freeze

  Field = Struct.new(:name, :ty, :node)

  Model = Struct.new(:name, :key, :fields, :node) do
    def field(name) = fields.find { |f| f.name == name.to_s }
    def key_ty = field(key).ty
  end

  # One state slot: scalar :field, :list (of Model), :derive, or theme color token (token: :color).
  Slot = Struct.new(:name, :kind, :ty, :default, :body, :node, :token)

  Action = Struct.new(:name, :params, :body, :node)

  # One key binding:
  # - top-level: scope: nil, modal: false, always: false
  # - global emergency: scope: nil, modal: false, always: true
  # - scoped: scope: "name", modal: true/false, always: false
  KeyBinding = Struct.new(:keystroke, :action, :scope, :modal, :always, :node)

  # A `keys in: :scope, modal: true/false do ... end` block.
  KeyScope = Struct.new(:name, :modal, :keys, :typed, :node)

  TypedBinding = Struct.new(:action, :scope, :node)

  # A view: kind is :plain or :props ({ name => Ty }).
  View = Struct.new(:name, :kind, :props, :body, :node) do
    def snake = RatatuiDsl.snake(name)
    def props_struct = "#{name}Props"
  end

  App = Struct.new(:name, :backend, :root_view, :models, :slots, :on_start, :on_tick, :tick_ms,
                   :actions, :views, :keys, :scopes, :typed, :laws, :connected, :node, :bindings) do
    def initialize(*, **)
      super
      self.bindings ||= {}
    end

    def slot(name) = slots.find { |s| s.name == name.to_s }
    def fields = slots.select { |s| s.kind == :field }
    def lists = slots.select { |s| s.kind == :list }
    def derives = slots.select { |s| s.kind == :derive }
    def theme_tokens = slots.select(&:token)
  end

  CompiledDerive = Struct.new(:slot, :code)
  CompiledAction = Struct.new(:action, :code)
  CompiledView = Struct.new(:view, :code, :children)
  # One connected operation actually used by the app, with the deduplicated set of `then:`/`fail:` action names.
  UsedEffect = Struct.new(:mod, :op, :takers)
  Program = Struct.new(:app, :defaults, :derives, :on_start, :on_tick, :actions, :views, :root_view, :laws, :used_effects, :bindings) do
    def initialize(*, **)
      super
      self.bindings ||= app&.bindings || {}
    end
  end
end
