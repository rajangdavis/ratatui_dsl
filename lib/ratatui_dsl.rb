# frozen_string_literal: true

require "prism"
require "set"
require "json"

# Sibling r2r-core and r2r-laws checkouts win over installed gems (as in gpui_dsl and axum_dsl).
%w[r2r-core r2r-laws].each do |sibling|
  dir = File.expand_path("../../#{sibling}/lib", __dir__)
  $LOAD_PATH.unshift(dir) if File.directory?(dir) && !$LOAD_PATH.include?(dir)
end

require "r2r_core"
require "laws"
require_relative "ratatui_dsl/version"

module RatatuiDsl
  class CompileError < R2rCore::CompileError; end

  # Weak-key map from Prism::Source back to its path (weak keys, strong values; no LSP leak).
  SOURCES = ObjectSpace::WeakKeyMap.new

  def self.register_source(result, path) = SOURCES[result.source] = path

  module Diag
    include R2rCore::Diag

    def diag_error_class = RatatuiDsl::CompileError
    def diag_code = "E-TUI"

    def diag_file(node)
      SOURCES[node.location.send(:source)] || @path
    end
  end

  module Notify
    def self.add(*) = nil
  end

  module TypeNames
    def self.display(sym) = sym.to_s
  end

  module JsonLiteral; end

  SNAKE = R2rCore::Types::SNAKE
  CAMEL = R2rCore::Types::CAMEL
  RUST_KW = R2rCore::Types::RUST_KW
  SIG = {}.freeze

  RUST_ESC = { "\\" => "\\\\", "\"" => "\\\"", "\n" => "\\n", "\r" => "\\r", "\t" => "\\t", "\x00" => "\\0" }.freeze

  def self.esc(str) = str.gsub(/[\\"\n\r\t\x00]/, RUST_ESC)
  def self.rstr(str) = "\"#{esc(str)}\""
  def self.rchar(chr) = "'#{chr}'"
  def self.snake(name) = name.to_s.gsub(/([a-z0-9])([A-Z])/, '\1_\2').downcase
  def self.camel(name) = name.to_s.split("_").map(&:capitalize).join
  def self.indent(text, by) = text.gsub(/^(?=.)/, " " * by)

  def self.read(path, text: nil, connect: nil)
    Reader.new(path, text: text, connect: connect).read
  end

  def self.compile(path, text: nil, connect: nil)
    app = read(path, text: text, connect: connect)
    Analyzer.new(app, path).run
  end
end

R2rCore.install(RatatuiDsl, :lockfile)

require_relative "ratatui_dsl/ir"
require_relative "ratatui_dsl/connected"
require_relative "ratatui_dsl/bindings"
require_relative "ratatui_dsl/body_surface"
require_relative "ratatui_dsl/expr"
require_relative "ratatui_dsl/reader"
require_relative "ratatui_dsl/view_compiler"
require_relative "ratatui_dsl/analyzer"
require_relative "ratatui_dsl/emit"
require_relative "ratatui_dsl/build"
require_relative "ratatui_dsl/lsp"
require_relative "ratatui_dsl/rbi"
