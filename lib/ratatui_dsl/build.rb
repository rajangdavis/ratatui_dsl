# frozen_string_literal: true

require "fileutils"

module RatatuiDsl
  # Write the generated crate (leaving unchanged files untouched to preserve Cargo mtimes)
  # and pin Cargo.lock against lib/ratatui_dsl/vetted/Cargo.lock when available.
  # Returns the cargo flags (["--locked"] when pinned).
  def self.emit_crate(program, source_file, out, require_lock: true)
    Emit.files(program, source_file).each do |rel, text|
      path = File.join(out, rel)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, text) unless File.exist?(path) && File.read(path) == text
    end
    if File.file?(Emit::VETTED_LOCK)
      binding_crates = program.app.bindings.values.flat_map(&:crates)
      unless binding_crates.empty?
        locked_names = Lockfile.parse(File.read(Emit::VETTED_LOCK)).map { |p| p["name"] }.to_set
        missing = binding_crates.reject { |_, req| req.start_with?("{ path = ") }
                                .map(&:first)
                                .uniq
                                .reject { |name| locked_names.include?(name) }
        unless missing.empty?
          warn "ratatui_dsl: binding crate(s) #{missing.join(', ')} not yet in #{Emit::VETTED_LOCK}; skipping --locked (run `make vet-lock`)"
          return []
        end
      end
      Lockfile.pin(out, Emit::VETTED_LOCK)
      return ["--locked"]
    end
    if require_lock
      msg = "missing vetted Cargo.lock at #{Emit::VETTED_LOCK}; run `make vet-lock` first"
      raise CompileError.new(msg, diagnostics: [R2rCore::Diagnostic.new(message: msg, code: "E-LOCK")])
    end
    []
  end

  def self.cargo(args, dir, locked)
    sub = args.first
    system("cargo", sub, *locked, *args.drop(1), chdir: dir)
  end

  def self.binary_path(out, name, release: false)
    target = ENV["CARGO_TARGET_DIR"] || File.join(out, "target")
    File.join(target, release ? "release" : "debug", name)
  end

  def self.build(file, out: nil, emit_only: false, release: false)
    program = compile(file)
    out ||= File.join("build", program.app.name)
    locked = emit_crate(program, file, out)
    emit_only || cargo(["build", "-q", *("--release" if release)], out, locked)
  end
end
