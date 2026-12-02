# frozen_string_literal: true

module RatatuiDsl
  # Language server for `tui "name"` and `fragment dsl: :tui` files on top of R2rCore::Lsp::Session.
  module Lsp
    autoload :Sources, File.expand_path("lsp/sources", __dir__)
    autoload :Analysis, File.expand_path("lsp/analysis", __dir__)
    autoload :Server, File.expand_path("lsp/server", __dir__)
  end
end
