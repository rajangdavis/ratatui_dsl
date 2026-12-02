# frozen_string_literal: true

module RatatuiDsl
  # Connected MCP parts from a `compose.rbst` (`connect :app, to: :daemon, over: :mcp`).
  # Mirrors GpuiDsl::Bindings.connected so actions call `Daemon.requests(then: :on_requests, fail: :on_error)`,
  # laws assert queued calls via `sent?(Daemon.requests(then: :on_requests))`, and composed binaries bridge
  # those effects asynchronously onto Tokio (`tokio::sync::mpsc`).
  module Connected
    TYPES = {
      "string" => :string,
      "i64" => :i64,
      "f64" => :f64,
      "bool" => :bool,
      "string_list" => :strings,
      "i64_list" => :i64s,
      "f64_list" => :f64s
    }.freeze

    Op = Struct.new(:name, :operation, :params, :optionals, :client_mod, keyword_init: true)

    ModuleDef = Struct.new(:provider, :module_name, :client_mod, :ops, keyword_init: true) do
      def prefix = RatatuiDsl.snake(module_name)
      def variant(op) = RatatuiDsl.camel("#{prefix}_#{op.name}")
      def then_enum(op) = "#{variant(op)}Then"
    end

    module_function

    # Build a Connected::ModuleDef from an R2rCore::Compose link:
    # { provider:, client:, operations: [{ name:, operation:, input: [{ name:, type:, optional: }] }] }
    def from_link(link)
      provider = link[:provider].to_s
      client_mod = link[:client].to_s
      mod = ModuleDef.new(
        provider: provider,
        module_name: RatatuiDsl.camel(provider),
        client_mod: client_mod,
        ops: {}
      )
      (link[:operations] || []).each do |op|
        op_name = op[:name].to_s
        rust_op = (op[:operation] || op_name).to_s
        params = []
        optionals = []
        (op[:input] || []).each do |f|
          kind = TYPES.fetch(f[:type].to_s)
          params << [f[:name].to_s, Ty.new(kind: kind, name: nil)]
          optionals << (f[:optional] ? true : false)
        end
        mod.ops[op_name] = Op.new(
          name: op_name,
          operation: rust_op,
          params: params,
          optionals: optionals,
          client_mod: client_mod
        )
      end
      mod
    end
  end
end
