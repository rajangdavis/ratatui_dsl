# frozen_string_literal: true

require_relative "lib/ratatui_dsl/version"

Gem::Specification.new do |spec|
  spec.name = "ratatui_dsl"
  spec.version = RatatuiDsl::VERSION
  spec.authors = ["rajangdavis"]
  spec.summary = "Write Ratatui terminal UIs as strict Ruby, with scoped keys and headless buffer laws, compiled to Rust."
  spec.license = "AGPL-3.0-only"
  spec.required_ruby_version = ">= 3.3"
  spec.files = Dir["{exe,lib,rbi}/**/*", "README.md", "LICENSE*"].select { |f| File.file?(f) }
  spec.bindir = "exe"
  spec.executables = ["ratatui_dsl"]
  spec.require_paths = ["lib"]
  spec.add_dependency "prism", "~> 1.9"
  spec.add_dependency "r2r-core", "~> 0.1"
  spec.add_dependency "r2r-laws", "~> 0.1"
end
