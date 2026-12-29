# frozen_string_literal: true

require "optparse"
require "fileutils"
require "thuban"
require "porrima"
begin
  require "kochab"
rescue LoadError
end
begin
  require "spica"
rescue LoadError
end
require_relative "izar/version"

module Izar
  # Only the interactive workspaces draw, and loading the UI dominates startup.
  # A global autoload would fire inside a later `require "zaniah"` and break it.
  autoload :Zaniah, File.expand_path("izar/zaniah", __dir__)

  class Error < StandardError; end

  class Operation
    attr_reader :error

    def initialize(&block)
      @status = :running
      @thread = Thread.new do
        block.call
      rescue StandardError => error
        @error = error
      ensure
        @status = :done
      end
    end

    def running? = @status == :running
    def done? = @status == :done
  end

  Change = Data.define(:path, :code, :index, :worktree) do
    def staged? = index != " " && index != "?"
    def untracked? = index == "?"
    def unstaged? = worktree != " "
  end

  class Repository
    SYMLINK = 0o120000
    GITLINK = 0o160000

    attr_reader :repo

    def initialize(dir = Dir.pwd)
      @repo = Thuban::Repository.new(dir)
    rescue ArgumentError => error
      raise Error, error.message
    end

    def root = repo.root
    def branch = repo.branch || "(detached)"
    def head = repo.head

    def ahead_behind
      return {ahead: 0, behind: 0} unless repo.branch && head
      upstream = repo.resolve("refs/remotes/origin/#{repo.branch}")
      return {ahead: 0, behind: 0} unless upstream
      base = repo.merge_base(head, upstream)
      {ahead: count_until(head, base), behind: count_until(upstream, base)}
    rescue StandardError
      {ahead: 0, behind: 0}
    end

    def status
      repo.status.map { |entry| Change.new(path: entry.path, code: entry.code, index: entry.index, worktree: entry.worktree) }
    rescue StandardError => error
      raise Error, error.message
    end

    def grouped(filter: nil)
      changes = status
      if filter && !filter.empty?
        candidates = changes.map(&:path)
        matches = (defined?(Spica) ? Spica.filter(filter, candidates).map(&:candidate) : candidates.select { |path| path.include?(filter) }).to_set
        changes = changes.select { |change| matches.include?(change.path) }
      end
      {
        staged: changes.select(&:staged?),
        unstaged: changes.select { |change| change.unstaged? && !change.untracked? },
        untracked: changes.select(&:untracked?)
      }
    end

    def stage(path)
      paths = directory?(path) ? changed_under(path) { |change| change.unstaged? } : [path]
      update_index { |index| paths.each { |entry| stage_path(index, entry) } }
      path
    rescue StandardError => error
      raise Error, error.message
    end

    def stage_content(path, content)
      update_index do |index|
        tracked = index[path] || repo.tree[path]
        absolute = repo.worktree_path(path)
        stat = File.lstat(absolute) if File.exist?(absolute)
        # Cached stat data claims that the file matches the index, so a partial stage must not record any.
        unmodified = stat && repo.worktree_content(path) == content.b
        index.stage(path, repo.write_blob(content), tracked&.mode || (stat ? worktree_mode(stat) : 0o100644), stat: unmodified ? stat : nil)
      end
      path
    end

    def unstage(path)
      tree = repo.tree
      update_index do |index|
        paths = tree[path] || index.entries.any? { |entry| entry.path == path } ? [path] : changed_under(path, &:staged?)
        raise Error, "path is not staged: #{path}" if paths.empty?
        paths.each { |entry| tree[entry] ? index.stage(entry, tree[entry].oid, tree[entry].mode) : index.remove(entry) }
      end
      path
    rescue StandardError => error
      raise Error, error.message
    end

    def discard(path, confirm: false)
      raise Error, "discard requires confirmation" unless confirm
      raise Error, "no changes to discard: #{path}" if status.none? { |change| change.path == path }
      original = repo.tree[path]
      raise Error, "cannot discard a submodule: #{path}" if original&.mode == GITLINK
      absolute = repo.worktree_path(path)
      raise Error, "cannot replace a directory: #{path}" if File.directory?(absolute) && !File.symlink?(absolute)
      content = repo.worktree_content(path)
      backup = repo.write_blob(content) if content
      mode = worktree_mode(File.lstat(absolute)) if content
      discards.add(path, worktree: backup && [mode, backup], index: repo.index[path], head: original) do
        File.unlink(absolute) if File.exist?(absolute) || File.symlink?(absolute)
        restore(absolute, original) if original
        update_index do |index|
          original ? index.stage(path, original.oid, original.mode, stat: File.lstat(absolute)) : index.remove(path)
        end
      end
      {path: path, backup: backup, message: "discarded #{path}; bring it back with: izar undo#{"\nits content is also readable with: git cat-file -p #{backup}" if backup}"}
    rescue StandardError => error
      raise Error, error.message
    end

    # Brings back the latest discard, or the latest one of a path, unless the file has changed since.
    def undo_discard(path = nil)
      record = discards.last(path) or raise Error, path ? "no discard to undo: #{path}" : "no discard to undo"
      path = record.path
      absolute = repo.worktree_path(path)
      original = repo.tree[path]
      present = File.exist?(absolute) || File.symlink?(absolute)
      change = status.find { |candidate| candidate.path == path }
      raise Error, "#{path} has changed since it was discarded" if present && (change || original.nil?) || change&.staged? && !change.untracked?

      content = repo.odb.read(record.worktree.last).last if record.worktree
      File.unlink(absolute) if present
      write_file(absolute, record.worktree.first, content) if content
      if (original && [original.mode, original.oid]) == record.head
        update_index { |index| record.index ? index.stage(path, record.index.last, record.index.first) : index.remove(path) }
      end
      discards.delete(record)
      path
    rescue StandardError => error
      raise Error, error.message
    end

    # Amending keeps the author, and keeps the message unless a new one is given.
    def commit(message, amend: false)
      previous = amend && repo.commit
      raise Error, "nothing to amend" if amend && !previous
      message = message.to_s.strip
      message = previous.message if amend && message.empty?
      raise Error, "commit message cannot be empty" if message.empty?
      raise Error, "a merge is in progress; conclude it with git commit" if File.exist?(File.join(repo.git_dir, "MERGE_HEAD"))
      raise Error, "nothing staged" unless status.any?(&:staged?) || amend && message.strip != previous.message.strip
      repo.commit!(message: message, author: amend ? previous.signature : repo.signature, committer: repo.signature(role: :committer), amend: amend)
    rescue StandardError => error
      raise Error, error.message
    end

    def diff(path, context: 3) = Diff.new(self, path, context: context)

    def stage_all
      paths = changed_under(".", &:unstaged?)
      update_index { |index| paths.each { |path| stage_path(index, path) } } unless paths.empty?
      self
    rescue StandardError => error
      raise Error, error.message
    end

    private

    def discards = DiscardLog.new(File.join(repo.git_dir, "izar-discards"))

    def update_index
      index = repo.index
      yield index
      index.write
    end

    def stage_path(index, path)
      absolute = repo.worktree_path(path)
      stat = File.lstat(absolute) if File.exist?(absolute) || File.symlink?(absolute)
      entry = index.entries.find { |candidate| candidate.path == path }
      if stat&.directory? && entry&.mode == GITLINK
        index.stage(path, Thuban::Repository.new(absolute).head, GITLINK)
      elsif stat&.file? || stat&.symlink?
        content = repo.worktree_content(path)
        mode = entry && !stat.symlink? && !repo.filemode? && entry.mode != SYMLINK ? entry.mode : worktree_mode(stat)
        remove_colliding(index, path) unless entry
        index.stage(path, repo.write_blob(content), mode, stat: stat)
      elsif entry
        index.remove(path)
      else
        raise Error, "no such file in the working tree or index: #{path} (paths are relative to the repository root)"
      end
    end

    # A path cannot be a file and a directory at once, so Git drops the entry that the new one replaces.
    def remove_colliding(index, path)
      children = "#{path}/"
      parents = path.split("/")[0...-1].each_with_object([]) { |part, all| all << [all.last, part].compact.join("/") }
      index.entries.map(&:path).each do |other|
        index.remove(other) if other.start_with?(children) || parents.include?(other)
      end
    end

    def worktree_mode(stat)
      return SYMLINK if stat.symlink?
      repo.filemode? && (stat.mode & 0o100).positive? ? 0o100755 : 0o100644
    end

    def directory?(path)
      absolute = path == "." ? root : repo.worktree_path(path.delete_suffix("/"))
      File.directory?(absolute) && !File.symlink?(absolute) && repo.index[path.delete_suffix("/")]&.mode != GITLINK
    end

    # Leaves out nested repositories ("path/"), which would become submodules without a URL.
    def changed_under(path, &block)
      prefix = path == "." ? "" : "#{path.delete_suffix("/")}/"
      status.select(&block).map(&:path).select { |entry| entry.start_with?(prefix) && !entry.end_with?("/") }
    end

    def restore(absolute, entry) = write_file(absolute, entry.mode, repo.odb.read(entry.oid).last)

    def write_file(absolute, mode, content)
      FileUtils.mkdir_p(File.dirname(absolute))
      return File.symlink(content, absolute) if mode == SYMLINK
      File.binwrite(absolute, content)
      File.chmod(mode & 0o777, absolute)
    end

    def count_until(reference, stop)
      repo.each_commit(reference, limit: 100_000).take_while { |commit| commit.oid != stop }.length
    end
  end

  # Remembers what discard replaced, one line per discard. Git keeps the content itself as objects.
  class DiscardLog
    LIMIT = 100
    Record = Data.define(:worktree, :index, :head, :path) do
      # An absent side is "-", and the encoded path may hold any byte.
      def to_s = [*[worktree, index, head].map { |side| side ? "#{side[0].to_s(8)}:#{side[1]}" : "-" }, [path].pack("m0")].join(" ")
    end

    def initialize(path)
      @path = path
    end

    # Records first, so that an interrupted discard can still be undone.
    def add(path, worktree:, index:, head:)
      index, head = [index, head].map { |entry| entry && [entry.mode, entry.oid] }
      record = Record.new(worktree: worktree, index: index, head: head, path: path)
      write((records << record).last(LIMIT))
      yield
    end

    def last(path = nil) = records.reverse.find { |record| path.nil? || record.path == path }

    def delete(record)
      kept = records
      kept.delete_at(kept.rindex(record))
      write(kept)
    end

    private

    def records
      return [] unless File.file?(@path)
      File.readlines(@path, chomp: true).map do |line|
        raise Error, "unreadable discard log: #{@path}" unless line.match?(%r{\A(?:(?:[0-7]+:[0-9a-f]{40}|-) ){3}[A-Za-z0-9+/]+=*\z})
        *sides, path = line.split(" ")
        sides = sides.map { |side| side == "-" ? nil : side.split(":").then { |mode, oid| [mode.to_i(8), oid] } }
        Record.new(*sides, path.unpack1("m0").force_encoding(Encoding::UTF_8))
      end
    end

    def write(records)
      temporary = "#{@path}.lock"
      File.open(temporary, "wbx") { |file| file.write(records.map { |record| "#{record}\n" }.join) }
      File.rename(temporary, @path)
    rescue Errno::EEXIST
      raise Error, "discard log is locked: #{temporary}"
    end
  end

  class Diff
    attr_reader :repository, :path, :context

    def initialize(repository, path, context: 3)
      @repository, @path, @context = repository, path, context
    end

    def staged_to_worktree
      Porrima.diff(repository.repo.staged_blob(path).to_s, repository.repo.worktree_content(path).to_s, context: context).hunks
    end

    def head_to_staged
      Porrima.diff(repository.repo.blob(path).to_s, repository.repo.staged_blob(path).to_s, context: context).hunks
    end

    # Lines are positions in hunk.edits, and unchanged lines among them do not matter. Without them, the whole hunk is staged.
    def stage_hunk(hunk, lines: nil)
      before = repository.repo.staged_blob(path).to_s
      after = Porrima.apply(before, lines ? partial(hunk, lines, :delete) : hunk)
      if after.empty? && repository.repo.worktree_content(path).nil?
        repository.stage(path)
      else
        repository.stage_content(path, after)
      end
      after
    rescue StandardError => error
      raise Error, "cannot stage hunk: #{error.message}"
    end

    def unstage_hunk(hunk, lines: nil)
      before = repository.repo.staged_blob(path).to_s
      after = Porrima.revert(before, lines ? partial(hunk, lines, :insert) : hunk)
      if after.empty? && repository.repo.tree[path].nil?
        repository.unstage(path)
      else
        repository.stage_content(path, after)
      end
      after
    rescue StandardError => error
      raise Error, "cannot unstage hunk: #{error.message}"
    end

    def hunks(staged: false) = staged ? head_to_staged : staged_to_worktree

    def lines(limit: 50_000, staged: false)
      (staged ? head_to_staged : staged_to_worktree).flat_map { |hunk| hunk.edits.map { |edit| [edit.kind, edit.text] } }.first(limit)
    end

    def highlight(lines: nil, limit: 50_000)
      source = Array(lines || repository.repo.worktree_content(path).to_s.lines).map do |line|
        line.to_s.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
      end
      require "antares"
      require "rouge"
      lexer = Rouge::Lexer.guess(filename: path).new
      highlighter = Antares::Highlighter.new(lexer: lexer, lines: ->(index) { source[index] }, line_count: -> { source.length })
      highlighter.tokens_in(0...[source.length, limit].min)
    rescue LoadError, StandardError
      source.to_a.first(limit).map { |line| [[nil, line]] }
    end

    private

    # Replaces the current side of a hunk with that side plus only the chosen changes. The kind names the current side.
    def partial(hunk, positions, current)
      changes = hunk.edits.each_with_index.reject { |edit, _| edit.kind == :equal }.map(&:last)
      raise Error, "no changed line selected" if (positions & changes).empty?

      kept = paired(hunk.edits).filter_map do |edit, position|
        edit.text if edit.kind == :equal || positions.include?(position) == (edit.kind != current)
      end
      # A line that was the last one without a newline may have a successor now.
      kept = kept[0...-1].map { |text| text.end_with?("\n") ? text : "#{text}\n" } + kept.last(1)
      old, new = [hunk.edits.reject { |edit| ![:equal, current].include?(edit.kind) }.map(&:text), kept].then { |sides| current == :delete ? sides : sides.reverse }
      edits = old.map { |text| Porrima::Edit.new(kind: :delete, text: text) } + new.map { |text| Porrima::Edit.new(kind: :insert, text: text) }
      Porrima::Hunk.new(**hunk.to_h, edits: edits)
    end

    # Puts each inserted line behind the deleted line that it replaces, so that choosing one pair keeps its place.
    def paired(edits)
      edits.each_with_index.chunk_while { |(left, _), (right, _)| left.kind != :equal && right.kind != :equal }.flat_map do |group|
        deleted, inserted = group.partition { |edit, _| edit.kind != :insert }
        Array.new([deleted.length, inserted.length].max) { |index| [deleted[index], inserted[index]] }.flatten(1).compact
      end
    end
  end

  class Model
    attr_reader :repository, :selected_path, :query, :config, :message, :operation

    def initialize(dir = Dir.pwd, config: Config.load(File.join(dir, ".izar.jsonc")))
      @repository = Repository.new(dir)
      @config = config
      @selected_path = nil
      @query = ""
      @message = nil
      @operation = nil
      reload
    end

    def reload
      @diff_lines = @hunks = @change_rows = nil
      @groups = repository.grouped(filter: query)
      paths = @groups.values.flatten.map(&:path)
      select(paths.first) unless paths.include?(selected_path)
      self
    end

    def groups = @groups
    def select(path)
      @diff_lines = @hunks = @change_rows = nil
      @cursor = 0
      @selected_path = path
    end

    def filter(value)
      @query = value.to_s
      reload
    end
    def selected = groups.values.flatten.find { |change| change.path == selected_path }

    def paths = groups.values.flatten.map(&:path)

    def move(delta)
      # A partly staged path is listed twice, and its second entry would lead back to the first.
      paths = self.paths.uniq
      return nil if paths.empty?
      index = [paths.index(selected_path).to_i + delta, 0].max
      select(paths[[index, paths.length - 1].min])
    end

    def diff
      return nil unless selected_path
      repository.diff(selected_path, context: config.dig("diff", "context") || 3)
    end

    # Shows what can still be staged, or what is staged when nothing else is left.
    def diff_lines
      @diff_lines ||= hunks.flat_map { |hunk| hunk.edits.map { |edit| [edit.kind, edit.text] } }.first(50_000)
    end

    def hunks
      @hunks ||= selected ? diff.hunks(staged: showing_staged?) : []
    end

    # The row in diff_lines of the changed line that the hunk and line actions use, or nil.
    def cursor = current_change&.first

    def move_line(delta)
      @cursor = (change_rows.index(current_change) + delta).clamp(0, change_rows.length - 1) if cursor
    end

    def move_hunk(delta)
      go_to_hunk(current_change[1] + delta) if cursor
    end

    def stage_selected(async: false)
      return reload unless selected_path
      perform(async) { repository.stage(selected_path); reload }
    end

    def unstage_selected(async: false)
      return reload unless selected_path
      perform(async) { repository.unstage(selected_path); reload }
    end

    def toggle_selected(async: false)
      return reload unless selected
      selected.staged? && !selected.unstaged? ? unstage_selected(async: async) : stage_selected(async: async)
    end

    def stage_selected_hunk(async: false)
      return reload unless cursor
      _, index, = current_change
      perform(async) do
        apply_change(index)
        path = selected_path
        reload
        go_to_hunk(index) if path == selected_path
      end
    end

    # Stages the line under the cursor, or unstages it when the staged changes are shown.
    def stage_selected_line(async: false)
      return reload unless cursor
      _, index, position = current_change
      perform(async) { apply_change(index, lines: [position]); reload }
    end

    def stage_all(async: false)
      perform(async) { repository.stage_all; reload }
    end

    def discard_selected(async: false)
      return reload unless selected_path
      perform(async) { repository.discard(selected_path, confirm: true); reload }
    end

    def undo_discard(async: false)
      perform(async) { path = repository.undo_discard; reload; select(path) if paths.include?(path) }
    end

    def commit(message, amend: false, async: false)
      perform(async) { repository.commit(message, amend: amend); reload }
    end

    def busy?
      operation&.running? || false
    end

    def poll_operation
      return false unless operation&.done?
      @message = operation.error.message if operation.error
      @operation = nil
      true
    end

    def message=(value)
      @message = value
    end

    private

    def showing_staged? = selected.staged? && !selected.unstaged?

    # Every changed line as [row in diff_lines, hunk, position in the hunk].
    def change_rows
      @change_rows ||= begin
        rows = (0..).each
        hunks.each_with_index.flat_map do |hunk, index|
          hunk.edits.each_with_index.map { |edit, position| [rows.next, index, position, edit.kind] }
        end.reject { |change| change.pop == :equal }
      end
    end

    def current_change = change_rows[[@cursor, change_rows.length - 1].min]

    def go_to_hunk(index)
      @cursor = change_rows.index { |_, hunk, _| hunk == index.clamp(0, hunks.length - 1) } || 0
    end

    def apply_change(index, **options)
      raise Error, "#{selected_path} has changed; reload and try again" unless diff.hunks(staged: showing_staged?) == hunks
      showing_staged? ? diff.unstage_hunk(hunks[index], **options) : diff.stage_hunk(hunks[index], **options)
    end

    def perform(async)
      return yield unless async
      return false if busy?
      @operation = Operation.new { yield }
      true
    end
  end

  module Config
    DEFAULTS = {"theme" => "dark", "split_ratio" => 0.35,
      "keymap" => {"stage" => "space", "commit" => "c"},
      "diff" => {"context" => 3, "highlight" => true}}.freeze
    module_function

    def load(path = File.join(Dir.pwd, ".izar.jsonc"))
      return DEFAULTS unless File.file?(path)
      document = Kochab.parse(File.read(path, encoding: "UTF-8"))
      raise Kochab::ParseError.new(document.errors) unless document.valid?
      value = document.value
      raise Error, "Izar config must be an object" unless value.is_a?(Hash)
      config = DEFAULTS.merge(value) do |_key, defaults, override|
        defaults.is_a?(Hash) && override.is_a?(Hash) ? defaults.merge(override) : override
      end
      validate(config)
      config
    rescue Kochab::ParseError => error
      raise Error, "invalid config: #{error.message}"
    end

    def validate(config)
      unknown = config.keys.map(&:to_s) - DEFAULTS.keys
      raise Error, "unknown config key: #{unknown.first}" unless unknown.empty?
      raise Error, "theme must be a string" unless config["theme"].is_a?(String)
      ratio = config["split_ratio"]
      raise Error, "split_ratio must be between 0 and 1" unless ratio.is_a?(Numeric) && ratio.finite? && ratio.between?(0, 1)
      keymap = config["keymap"]
      raise Error, "keymap must be an object" unless keymap.is_a?(Hash)
      %w[stage commit].each do |key|
        value = keymap[key]
        raise Error, "keymap.#{key} must be a non-empty string" unless value.is_a?(String) && !value.empty?
      end
      unknown_keymap = keymap.keys.map(&:to_s) - DEFAULTS["keymap"].keys
      raise Error, "unknown keymap key: #{unknown_keymap.first}" unless unknown_keymap.empty?
      diff = config["diff"]
      raise Error, "diff must be an object" unless diff.is_a?(Hash)
      context = diff["context"]
      raise Error, "diff.context must be a non-negative integer" unless context.is_a?(Integer) && context >= 0
      raise Error, "diff.highlight must be boolean" unless diff["highlight"] == true || diff["highlight"] == false
      unknown_diff = diff.keys.map(&:to_s) - DEFAULTS["diff"].keys
      raise Error, "unknown diff key: #{unknown_diff.first}" unless unknown_diff.empty?
      config
    end
  end

  module Theme
    module_function

    def resolve(value)
      return value if value.respond_to?(:colors)
      begin
        require "auva"
      rescue LoadError
        # Auva is optional.
      end
      return Auva.load(value) if defined?(Auva) && File.file?(value.to_s)
      return Auva.builtin(value) if defined?(Auva)
      Zaniah::Theme.public_send(value.to_s)
    rescue StandardError
      raise Error, "unknown theme: #{value}"
    end
  end

  module TUI
    module_function

    ACTIONS = {"j" => :next, "k" => :previous, "a" => :stage_all, "s" => :hunk, "l" => :line,
      "n" => :next_hunk, "p" => :previous_hunk, "]" => :next_line, "[" => :previous_line, "X" => :discard, "u" => :undo,
      "A" => :amend, "/" => :filter, "r" => :reload, "?" => :help, "q" => :quit}.freeze
    HELP = "j/k move · n/p hunk · [/] line · space stage · a all · s hunk · l line · X discard · u undo discard · c commit · A amend · q quit"

    # A configured key wins over the default action of the same key.
    def bindings(config)
      keys = config.fetch("keymap", {})
      ACTIONS.merge(keys.fetch("stage", "space") => :stage, keys.fetch("commit", "c") => :commit)
    end

    def keymap(config = Config::DEFAULTS)
      return nil unless defined?(Zaniah::Input::Keymap)
      bindings(config).reduce(Zaniah::Input::Keymap.new) { |map, (key, action)| map.bind(chord(key), action) }
    end

    # The keymap ignores case, and a window reports the shift key by name.
    def chord(key) = key.match?(/\A[A-Z]\z/) ? "shift-#{key}" : key.sub(/\Ashift-(?=[^a-z]\z)/, "")

    class Session
      attr_reader :model, :message

      def initialize(model, async: false)
        @model = model
        @async = async
        @keymap = TUI.keymap(model.config)
        @fallback = {" " => :stage}.merge(TUI.bindings(model.config))
        @message = nil
      end

      def action(key) = @keymap&.dispatch(TUI.chord(key)) || @fallback[key]

      def dispatch(key, commit_message: nil, confirm: false, filter_text: nil)
        @message = nil
        case action = action(key)
        when :next then model.move(1)
        when :previous then model.move(-1)
        when :stage then model.toggle_selected(async: @async)
        when :stage_all then model.stage_all(async: @async)
        when :hunk then model.stage_selected_hunk(async: @async)
        when :line then model.stage_selected_line(async: @async)
        when :next_hunk then model.move_hunk(1)
        when :previous_hunk then model.move_hunk(-1)
        when :next_line then model.move_line(1)
        when :previous_line then model.move_line(-1)
        when :undo then model.undo_discard(async: @async)
        when :discard
          confirm ? model.discard_selected(async: @async) : (@message = "discard cancelled")
        when :filter
          model.filter(filter_text.to_s)
        when :commit, :amend
          begin
            model.commit(commit_message, amend: action == :amend, async: @async)
          rescue Error => error
            @message = error.message
          end
        when :reload then model.reload
        when :help then @message = HELP
        when :quit then return :quit
        end
        model.message = @message
        action
      rescue Error => error
        @message = error.message
        model.message = @message
        :error
      end
    end

    def run(model, input: $stdin, output: $stdout)
      unless input.tty? && output.tty? && defined?(Zaniah::Platform)
        View.render(model, out: output)
        return 0
      end
      require "io/console"
      session = Session.new(model)
      # Raw mode would also stop the terminal from returning to column one at each newline.
      input.noecho do
        loop do
          output.write("\e[2J\e[H")
          # A terminal that does not know its size reports zeros.
          size = output.winsize.zip([24, 80]).map { |length, default| length.zero? ? default : length }
          View.render(model, out: output, size: size)
          key = input.getch
          break if key.nil? || key == "\u0003" || key == "\u0004"
          options = case session.action(key)
          when :commit then {commit_message: ask(input, output, "commit message: ")}
          when :amend then {commit_message: ask(input, output, "amended message (empty keeps the current one): ")}
          when :filter then {filter_text: ask(input, output, "filter: ")}
          when :discard
            output.write("discard #{View.printable(model.selected_path.to_s)}? [y/N] ")
            {confirm: input.cooked { input.getch.to_s.downcase == "y" }}
          else {}
          end
          break if session.dispatch(key, **options) == :quit
        end
      end
      0
    end

    def ask(input, output, prompt)
      output.write(prompt)
      input.cooked { input.gets.to_s.chomp }
    end

    def snapshot(model)
      model.groups.map { |name, entries| "#{name}: #{entries.map(&:path).join(", ")}" }.join("\n")
    end
  end

  module View
    module_function

    ROW_HEIGHT = 20
    FILE_HEIGHT = 28

    # The state keeps the lists between frames, because a new list starts at the top again.
    def element(model, state = {}, height: 800)
      theme = Theme.resolve(model.config.fetch("theme", "dark"))
      main = Zaniah::Div.new.flex_col.gap(12).p(24).bg(theme.colors.background)
      status_children = [Zaniah::UI::Label.new("#{model.repository.branch} · #{model.groups.values.sum(&:length)} changes", size: :sm)]
      status_children << (state[:spinner] ||= Zaniah::UI::Spinner.new(size: 14)) if model.busy?
      status_children << Zaniah::UI::Spacer.new
      status_children << Zaniah::UI::Label.new(model.message.to_s, tone: :muted, size: :xs)
      main.child(Zaniah::UI::StatusBar.new(*status_children))
      if model.selected_path
        main.child(Zaniah::UI::Label.new("Diff: #{printable(model.selected_path)}", size: :lg))
        main.child(diff_list(model, state, theme, [height - 120, ROW_HEIGHT].max))
      else
        main.child(Zaniah::UI::EmptyState.new("Select a change", message: "Choose a file from the sidebar"))
      end
      # Zaniah's Sidebar hides the children of a list from assistive technology.
      sidebar = Zaniah::Div.new.w_full.h_full.p(8).bg(theme.colors.surface).child(file_list(model, state, [height - 16, FILE_HEIGHT].max))
      Zaniah::UI::SplitPane.new(sidebar, main, ratio: model.config.fetch("split_ratio", 0.35))
    end

    def file_list(model, state, height)
      rows = state[:files] = model.groups.flat_map { |name, entries| ["#{name.to_s.capitalize} (#{entries.length})", *entries] }
      list = persistent_list(state, :file_list, rows.length, FILE_HEIGHT) { |index| file_row(model, state[:files][index]) }
      if state[:shown_path] != model.selected_path && (selected = rows.index { |row| row.is_a?(Change) && row.path == model.selected_path })
        top = selected * FILE_HEIGHT
        list.scroll_y = list.scroll_y.clamp(top + FILE_HEIGHT - height, top)
        state[:shown_path] = model.selected_path
      end
      list.h(height)
    end

    def persistent_list(state, key, count, height, &row)
      previous = state[key]
      return previous if previous && previous.heights.count == count

      state[key] = Zaniah::List.new(count: count, estimated_height: height, &row).tap { |list| list.scroll_y = previous.scroll_y if previous }
    end

    # The file name comes first, so that a long directory cannot push it out of view.
    def file_row(model, row)
      unless row.is_a?(Change)
        return Zaniah::Div.new.h(FILE_HEIGHT).flex_row.items_center.child(Zaniah::UI::Label.new(row, tone: :muted, size: :xs))
      end
      directory, name = File.split(row.path.delete_suffix("/"))
      label = "#{row.code} #{name}#{"/" if row.path.end_with?("/")}#{"  #{directory}" unless directory == "."}"
      Zaniah::UI::Button.new(printable(label), size: :sm, variant: row.path == model.selected_path ? :secondary : :ghost)
        .w_full.style(justify_content: :start, overflow: :hidden)
        .on_click { |_event, context| model.select(row.path); context.window.request_frame }
    end

    def diff_list(model, state, theme, height)
      lines = model.diff_lines
      list = persistent_list(state, :diff_list, lines.length, ROW_HEIGHT) do |index|
        diff_row(state[:runs][index] ||= diff_runs(model, *state[:lines][index], theme), state[:lines][index].first, theme,
          current: index == model.cursor, separated: state[:starts].include?(index))
      end
      unless state[:lines].equal?(lines)
        state[:lines], state[:runs] = lines, {}
        state[:starts] = model.hunks[0...-1].each_with_object([]) { |hunk, starts| starts << starts.last.to_i + hunk.edits.length }.to_set
        list.scroll_y = 0 unless state[:diff_path] == model.selected_path
        state[:diff_path] = model.selected_path
      end
      if model.cursor && state[:cursor] != model.cursor
        state[:cursor] = model.cursor
        list.scroll_y = list.scroll_y.clamp([(model.cursor + 1) * ROW_HEIGHT - height, 0].max, model.cursor * ROW_HEIGHT)
      end
      list.h(height)
    end

    def diff_row(runs, kind, theme, current:, separated:)
      row = Zaniah::Div.new.h(ROW_HEIGHT).flex_row.items_center.overflow_hidden
      row.bg(diff_color(kind, theme).with_alpha(current ? 0.4 : 0.14)) unless kind == :equal
      row.children(runs.map { |run| Zaniah::Text.new(run[:text], size: 14, color: run[:color]).style(flex_shrink: 0) })
      return row unless separated
      Zaniah::Div.new.h(ROW_HEIGHT).flex_col.child(Zaniah::Div.new.h(1).w_full.bg(theme.colors.border)).child(row.h(ROW_HEIGHT - 1))
    end

    # The size of an interactive terminal as [rows, columns] limits the diff to what fits around the cursor.
    def render(model, out: $stdout, size: nil)
      ahead = model.repository.ahead_behind
      out.puts "#{model.repository.branch} ↑#{ahead[:ahead]} ↓#{ahead[:behind]} · #{model.groups.values.sum(&:length)} changes"
      {staged: "Staged", unstaged: "Unstaged", untracked: "Untracked"}.each do |key, title|
        entries = model.groups.fetch(key)
        out.puts "#{title} (#{entries.length})"
        entries.each { |change| out.puts "  #{change.code} #{printable(change.path)}" }
      end
      if model.selected_path
        out.puts "\nDiff: #{printable(model.selected_path)}"
        if model.diff_lines.first(500).any? { |_kind, text| text.include?("\0") }
          out.puts "Binary file"
        else
          write_diff(model, out, size)
        end
      end
      out.puts "\n#{model.message}" if model.respond_to?(:message) && model.message
      out.puts "\n[space] stage  [s] hunk  [l] line  [c] commit  [X] discard  [u] undo  [?] keys  [q] quit"
    end

    def patch(path, hunks, out: $stdout)
      return if hunks.empty?
      return out.puts("Binary files differ: #{printable(path)}") if hunks.any? { |hunk| hunk.edits.any? { |edit| edit.text.include?("\0") } }
      path = printable(path) if out.tty?
      out.puts "--- a/#{path}", "+++ b/#{path}"
      hunks.each.with_index(1) do |hunk, number|
        out.puts hunk_header(hunk, number)
        hunk.edits.each { |edit| write_line(out, edit.kind, out.tty? ? printable(edit.text) : edit.text) }
      end
    end

    def write_diff(model, out, size)
      row = -1
      lines = model.hunks.each.with_index(1).flat_map do |hunk, number|
        [[nil, hunk_header(hunk, number)], *hunk.edits.map { |edit| [row += 1, edit] }]
      end
      return lines.first(500).each { |_, line| line.is_a?(String) ? out.puts(line) : write_line(out, line.kind, printable(line.text)) } unless size

      height = [size[0] - model.groups.values.sum(&:length) - 12, 5].max
      cursor = lines.index { |number, _| number && number == model.cursor } || 0
      lines[(cursor - height / 2).clamp(0, [lines.length - height, 0].max), height].each do |number, line|
        out.write(number && number == model.cursor ? "> " : "  ")
        next out.puts(line) if line.is_a?(String)
        write_line(out, line.kind, printable(line.text).sub(/(?<=\A.{#{[size[1] - 4, 1].max}}).+/, ""))
      end
    end

    def hunk_header(hunk, number) = "@@ -#{hunk.old_start},#{hunk.old_count} +#{hunk.new_start},#{hunk.new_count} @@ hunk #{number}"

    def write_line(out, kind, text)
      out.write(kind == :insert ? "+" : kind == :delete ? "-" : " ", text)
      out.write("\n\\ No newline at end of file\n") unless text.end_with?("\n")
    end

    # Repository content must not reach the terminal as control sequences.
    def printable(text)
      text.dup.force_encoding(Encoding::UTF_8).scrub.gsub(/(?!\t|\r?\n)[[:cntrl:]]/) { |char| format("\\x%02X", char.ord) }
    end

    # Rows neither wrap nor scroll sideways, so the end of a very long line is not worth shaping.
    def diff_runs(model, kind, text, theme)
      prefix = {text: kind == :insert ? "+" : kind == :delete ? "-" : " ", color: diff_color(kind, theme)}
      line = printable(text).chomp.gsub("\t", "    ")[0, 500]
      return [prefix, {text: line, color: diff_color(kind, theme)}] unless model.config.dig("diff", "highlight")

      tokens = model.diff.highlight(lines: [line], limit: 1).first || [[nil, line]]
      [prefix] + tokens.map { |token, value| {text: value, color: token_color(token, kind, theme)} }
    end

    def diff_color(kind, theme)
      case kind
      when :insert then theme.colors.success
      when :delete then theme.colors.danger
      else theme.colors.text
      end
    end

    def token_color(token, kind, theme)
      return diff_color(kind, theme) unless token.respond_to?(:shortname)
      case token.shortname
      when /\Ak/ then theme.colors.info
      when /\Ac/ then theme.colors.text_muted
      when /\As/ then theme.colors.success
      when /\Am/ then theme.colors.warning
      else theme.colors.text
      end
    end
  end

  module GUI
    module_function

    def run(model, output: $stdout)
      raise Error, "GUI backend unavailable" unless defined?(Zaniah::Platform)
      backend = RUBY_PLATFORM.include?("darwin") ? :mac : RUBY_PLATFORM.match?(/mswin|mingw/) ? :windows : :linux
      app = Zaniah::App.new
      window = app.open_window(backend: backend, width: 1200, height: 800, title: "Izar")
      window.text_system = Zaniah::TextSystem::Renderer.new
      app.global(:theme, Theme.resolve(model.config.fetch("theme", "dark")))
      session = TUI::Session.new(model, async: true)
      state = {}
      window.draw { View.element(model, state, height: window.content_size.height) }
      window.on_tick do
        window.request_frame if model.busy?
        window.request_frame if model.poll_operation
      end
      window.on_input do |event|
        next unless event.is_a?(Zaniah::Input::KeyDown)
        key = event.keystroke
        next if %i[commit amend discard].include?(session.action(key))
        result = session.dispatch(key)
        window.request_frame unless result == :quit
        window.close if result == :quit
      end
      window.run
    rescue StandardError => error
      output.puts "izar: GUI backend unavailable; using TUI (#{error.message})"
      TUI.run(model, input: $stdin, output: output)
    ensure
      window&.close
    end
  end

  class CLI
    def self.run(argv, out: $stdout, err: $stderr, input: $stdin)
      options = {dir: Dir.pwd, filter: nil, yes: false, tui: false, gui: false, staged: false, hunk: nil, lines: nil, amend: false}
      OptionParser.new do |opts|
        opts.banner = "Usage: izar [status|diff|stage|unstage|discard|undo|commit] [PATH...]"
        opts.on("-C PATH", "use the repository at PATH") { |v| options[:dir] = v }
        opts.on("--filter TEXT", "narrow the paths that status shows") { |v| options[:filter] = v }
        opts.on("--staged", "show staged changes in diff") { options[:staged] = true }
        opts.on("--hunk N", Integer, "stage or unstage only the hunk that diff numbers N") { |v| options[:hunk] = v }
        opts.on("--lines LIST", /\A\d+(?:-\d+)?(?:,\d+(?:-\d+)?)*\z/, "with --hunk, only these lines below its header, such as 2-4,7") { |v| options[:lines] = v }
        opts.on("--amend", "replace the last commit, keeping its message unless -m gives one") { options[:amend] = true }
        opts.on("--yes", "confirm discard") { options[:yes] = true }
        opts.on("--tui", "open the terminal workspace") { options[:tui] = true }
        opts.on("--gui", "open the native window") { options[:gui] = true }
        opts.on("-m MESSAGE", "commit message") { |v| options[:message] = v }
      end.parse!(argv)
      action, *paths = argv
      repository = Repository.new(options[:dir])
      case action
      when nil, "status"
        model = Model.new(options[:dir]).filter(options[:filter]) if options[:filter]
        model ||= Model.new(options[:dir])
        if options[:gui] && input.tty? && out.tty?
          GUI.run(model, output: out)
        else
          out.puts "izar: GUI backend unavailable; using TUI" if options[:gui]
          options[:tui] ? TUI.run(model, input: input, output: out) : View.render(model, out: out)
        end
      when "diff"
        paths = repository.status.reject(&:untracked?).select { |change| options[:staged] ? change.staged? : change.unstaged? }.map(&:path) if paths.empty?
        paths.each { |path| View.patch(path, hunks(repository, path, options[:staged]), out: out) }
      when "stage", "unstage"
        raise Error, "#{action} requires a path" if paths.empty?
        raise Error, "--lines requires --hunk" if options[:lines] && !options[:hunk]
        paths.each do |path|
          options[:hunk] ? update_hunk(repository, action, path, options[:hunk], options[:lines]) : repository.public_send(action, path)
          out.puts "#{action}d #{"lines #{options[:lines]} of " if options[:lines]}#{"hunk #{options[:hunk]} of " if options[:hunk]}#{path}"
        end
      when "discard"
        raise Error, "discard requires a path" if paths.empty?
        paths.each { |path| out.puts repository.discard(path, confirm: options[:yes]).fetch(:message) }
      when "undo"
        (paths.empty? ? [nil] : paths).each { |path| out.puts "brought back #{repository.undo_discard(path)}" }
      when "commit"
        message = options[:message] || paths.first
        raise Error, "commit requires -m MESSAGE" unless message || options[:amend]
        out.puts "#{options[:amend] ? "amended" : "committed"} #{repository.commit(message, amend: options[:amend])}"
      else raise Error, "unknown command: #{action}"
      end
      0
    rescue OptionParser::ParseError, SystemCallError, Error => error
      err.puts "izar: #{error.message}"
      1
    end

    def self.hunks(repository, path, staged)
      diff = repository.diff(path)
      staged ? diff.head_to_staged : diff.staged_to_worktree
    rescue ArgumentError => error
      raise Error, error.message
    end

    def self.update_hunk(repository, action, path, number, lines)
      hunks = hunks(repository, path, action == "unstage")
      hunk = hunks[number - 1] if number.positive?
      raise Error, "#{path} has #{hunks.length} hunks to #{action}, not a hunk #{number}" unless hunk
      repository.diff(path).public_send("#{action}_hunk", hunk, lines: lines && positions(hunk, lines))
    end

    def self.positions(hunk, lines)
      ranges = lines.split(",").map { |range| range.split("-").map(&:to_i).then { |first, last| [first, last || first] } }
      valid = ranges.all? { |first, last| first.positive? && first <= last && last <= hunk.edits.length }
      raise Error, "--lines must name lines from 1 to #{hunk.edits.length} of the hunk" unless valid
      ranges.flat_map { |first, last| (first - 1..last - 1).to_a }.uniq
    end
    private_class_method :hunks, :update_hunk, :positions
  end
end
