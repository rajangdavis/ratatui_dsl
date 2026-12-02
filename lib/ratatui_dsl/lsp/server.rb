# frozen_string_literal: true

module RatatuiDsl
  module Lsp
    # `ratatui_dsl lsp`: stdio LSP server built on R2rCore::Lsp::Session.
    class Server < R2rCore::Lsp::Session
      def initialize(input, output)
        super(input, output, log_env: "RATATUI_DSL_LSP_LOG")
      end

      def server_info = { name: "ratatui_dsl", version: RatatuiDsl::VERSION }

      def analyse(uri, text)
        open = @documents.transform_keys { |u| uri_to_path(u) }
        Analysis.new(uri_to_path(uri), text, open_sources: open)
      end

      def diagnostics(uri, analysis) = analysis.diagnostics_by_uri(uri)

      def code_actions(uri, analysis, range) = analysis.code_actions(uri, range)
    end
  end
end
