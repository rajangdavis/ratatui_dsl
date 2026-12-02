# frozen_string_literal: true

module RatatuiDsl
  module Lsp
    # Compiler-backed analysis of one document buffer: runs RatatuiDsl.compile (or finds the
    # enclosing `tui` file for a `fragment dsl: :tui` buffer) and converts CompileError#diagnostics
    # into LSP Diagnostics and CodeAction quick fixes via R2rCore::Lsp::Diagnostics.
    class Analysis
      attr_reader :path, :text, :diagnostics

      def initialize(path, text, open_sources: {})
        @path = File.expand_path(path)
        @text = text.to_s
        @sources = open_sources.transform_keys { |p| File.expand_path(p) }.merge(@path => @text)
        @error = nil
        @diagnostics = check
      end

      def ok? = @error.nil?

      def diagnostics_by_uri(uri)
        return {} unless @error

        R2rCore::Lsp::Diagnostics.of_error(
          @error,
          uri: uri,
          path: @path,
          sources: @sources,
          name: "ratatui_dsl"
        )
      end

      def code_actions(uri, range)
        @diagnostics.flat_map do |d|
          next [] unless own?(d)

          shown = R2rCore::Lsp::Diagnostics.to_lsp(d, source: @text, name: "ratatui_dsl")
          next [] unless R2rCore::Lsp::Diagnostics.overlaps?(shown[:range], range)

          R2rCore::Lsp::Diagnostics.code_actions(d, uri: uri, source: @text, shown: shown)
        end
      end

      private

      def check
        Sources.with_all(@sources) do
          if fragment_text?(@text)
            if (owner = find_enclosing_tui(@path))
              RatatuiDsl.compile(owner)
            else
              # Standalone fragment with no enclosing tui file found yet: still syntax/header check.
              parsed = Prism.parse(@text, filepath: @path)
              unless parsed.errors.empty?
                e = parsed.errors.first
                d = R2rCore::Diagnostic.at(@path, @text, e.location, code: "E-SYNTAX", message: "syntax error: #{e.message}")
                raise CompileError.new("#{@path}:#{e.location.start_line}:#{e.location.start_column + 1}: syntax error: #{e.message}",
                                       diagnostics: [d])
              end
            end
          else
            RatatuiDsl.compile(@path, text: @text)
          end
        end
        []
      rescue CompileError => e
        @error = e
        e.diagnostics
      rescue StandardError => e
        internal = R2rCore::Diagnostic.new(
          path: @path,
          line: 1,
          col: 1,
          end_line: 1,
          end_col: 2,
          code: "E-TUI-INTERNAL",
          message: "ratatui_dsl internal error: #{e.class}: #{e.message}"
        )
        @error = CompileError.new(internal.message, diagnostics: [internal])
        [internal]
      end

      def own?(diagnostic)
        diagnostic.path.nil? || File.expand_path(diagnostic.path) == @path
      end

      def fragment_text?(src)
        R2rCore::Dialects.root_of(src) == :fragment && R2rCore::Dialects.fragment_dsl(src) == :tui
      rescue StandardError
        false
      end

      # Walk up at most 3 directories looking for the `tui` .rbst file that actually includes this fragment.
      def find_enclosing_tui(frag_path)
        dir = File.dirname(frag_path)
        fallback = nil
        3.times do
          candidates = (Dir[File.join(dir, "*.rbst")] + @sources.keys.select { |p| File.dirname(p) == dir && p.end_with?(".rbst") })
                       .map { |p| File.expand_path(p) }.uniq.sort
          candidates.each do |cand|
            next if cand == frag_path

            text = Sources[cand] || File.read(cand, encoding: "UTF-8")
            next unless R2rCore::Dialects.root_of(text) == :tui

            fallback ||= cand
            return cand if includes_fragment?(cand, text, frag_path)
          rescue StandardError
            next
          end
          parent = File.dirname(dir)
          break if parent == dir

          dir = parent
        end
        fallback
      end

      def includes_fragment?(root_path, text, target_path, seen = {})
        return false if seen[root_path]

        seen[root_path] = true
        parsed = Prism.parse(text)
        return false if parsed.failure?

        walk = lambda do |node|
          if node.is_a?(Prism::CallNode) && node.receiver.nil? && node.name == :require_relative
            arg = node.arguments&.arguments&.first
            if arg.is_a?(Prism::StringNode)
              rel = arg.unescaped
              base = File.expand_path(rel, File.dirname(root_path))
              matches = if rel.include?("*")
                          Dir.glob(base.end_with?(".rbst", ".rb") ? base : "#{base}.rbst").map { |p| File.expand_path(p) }
                        else
                          ["#{base}.rbst", "#{base}.rb", base].select { |f| File.file?(f) || Sources[f] }.map { |p| File.expand_path(p) }
                        end
              return true if matches.include?(target_path)

              matches.each do |m|
                sub_text = Sources[m] || (File.file?(m) ? File.read(m, encoding: "UTF-8") : nil)
                return true if sub_text && includes_fragment?(m, sub_text, target_path, seen)
              end
            end
          end
          node.compact_child_nodes.each { |c| return true if walk.call(c) }
          false
        end
        walk.call(parsed.value)
      end
    end
  end
end
