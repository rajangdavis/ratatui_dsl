# frozen_string_literal: true

module RatatuiDsl
  module Lsp
    # Unsaved editor buffer text indexed by expanded path, so `ratatui_dsl lsp` checks buffers
    # (including `fragment dsl: :tui` parts) before they are saved to disk.
    module Sources
      @table = {}

      class << self
        def [](path) = @table[File.expand_path(path)]

        def []=(path, text)
          @table[File.expand_path(path)] = text
        end

        def delete(path) = @table.delete(File.expand_path(path))

        def with(path, text)
          key = File.expand_path(path)
          before = @table[key]
          @table[key] = text
          yield
        ensure
          before.nil? ? @table.delete(key) : @table[key] = before
        end

        def with_all(table)
          before = @table
          @table = table.transform_keys { |p| File.expand_path(p) }
          yield
        ensure
          @table = before
        end
      end
    end
  end
end
