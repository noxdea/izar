# frozen_string_literal: true

require "tempfile"
require "fileutils"
require "open3"
require "stringio"

RSpec.describe Izar do
  def repository
    dir = Dir.mktmpdir("izar")
    system("git", "init", "-q", "-b", "main", dir)
    system("git", "-C", dir, "config", "core.autocrlf", "false")
    system("git", "-C", dir, "config", "maintenance.auto", "false")
    File.binwrite(File.join(dir, "README.md"), "one\ntwo\n")
    system("git", "-C", dir, "add", "README.md")
    system("git", "-C", dir, "-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-qm", "initial")
    [Izar::Repository.new(dir), dir]
  end

  it "stages files and applies a single hunk" do
    repo, dir = repository
    File.binwrite(File.join(dir, "README.md"), "one\nthree\n")
    hunk = repo.diff("README.md").staged_to_worktree.fetch(0)
    repo.diff("README.md").stage_hunk(hunk)
    expect(repo.status.map(&:code)).to eq(["M "])
    expect(repo.repo.staged_blob("README.md")).to eq("one\nthree\n")
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  LINES = (1..30).map { |number| "line #{number}\n" }.freeze
  EDITED = LINES.map { |line| line.sub(/line (3|25)$/, 'LINE \1') }.freeze

  def git(dir, *arguments)
    output, status = Open3.capture2e("git", "-C", dir, "-c", "user.name=Test", "-c", "user.email=test@example.com",
      "-c", "commit.gpgsign=false", *arguments, binmode: true)
    raise output unless status.success?
    output
  end

  # Git trusts cached stat data only for files older than the index.
  def write(dir, path, content)
    absolute = File.join(dir, path)
    FileUtils.mkdir_p(File.dirname(absolute))
    File.binwrite(absolute, content)
    File.utime(Time.now - 3_600, Time.now - 3_600, absolute)
  end

  def long_file(content = LINES.join)
    repo, dir = repository
    write(dir, "f", content)
    git(dir, "add", "f")
    git(dir, "commit", "-qm", "long file")
    [repo, dir]
  end

  def status(dir) = git(dir, "status", "--porcelain", "-uall")

  [["LF", ->(lines) { lines.join }], ["CRLF", ->(lines) { lines.join.gsub("\n", "\r\n") }],
    ["no trailing newline", ->(lines) { lines.join.chomp }]].each do |name, build|
    it "leaves the other hunk visible to Git after staging one (#{name})" do
      repo, dir = long_file(build.call(LINES))
      write(dir, "f", build.call(EDITED))
      sleep 1.1
      diff = repo.diff("f")
      diff.stage_hunk(diff.staged_to_worktree.first)
      expect(status(dir)).to eq("MM f\n")
      expect(git(dir, "diff", "--cached")).to include("+LINE 3").and(satisfy { |text| !text.include?("LINE 25") })
      expect(git(dir, "diff")).to include("+LINE 25").and(satisfy { |text| !text.include?("+LINE 3") })
      diff.unstage_hunk(diff.head_to_staged.first)
      expect(status(dir)).to eq(" M f\n")
    ensure
      FileUtils.remove_entry(dir) if dir
    end
  end

  it "keeps unstaged edits visible to Git after unstaging a file" do
    repo, dir = long_file
    write(dir, "f", EDITED.join)
    git(dir, "add", "f")
    sleep 1.1
    repo.unstage("f")
    expect(status(dir)).to eq(" M f\n")
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "stages and unstages a deletion through its hunk" do
    repo, dir = long_file
    File.unlink(File.join(dir, "f"))
    diff = repo.diff("f")
    diff.stage_hunk(diff.staged_to_worktree.first)
    expect(status(dir)).to eq("D  f\n")
    diff.unstage_hunk(diff.head_to_staged.first)
    expect(status(dir)).to eq(" D f\n")
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "stages symlinks and mode changes the way Git does", unless: Gem.win_platform? do
    repo, dir = long_file
    File.chmod(0o755, File.join(dir, "f"))
    File.symlink("missing", File.join(dir, "link"))
    repo.stage("f")
    repo.stage("link")
    expect(git(dir, "ls-files", "-s").lines.map { |line| line.split.values_at(0, 3) }).to include(%w[100755 f], %w[120000 link])
    expect(status(dir)).to eq("M  f\nA  link\n")
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "replaces a tracked directory with a file of the same name" do
    repo, dir = repository
    write(dir, "a/b", "1")
    git(dir, "add", "a")
    git(dir, "commit", "-qm", "directory")
    FileUtils.remove_entry(File.join(dir, "a"))
    write(dir, "a", "2")
    repo.stage("a")
    expect(git(dir, "ls-files")).to eq("README.md\na\n")
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "stages everything except nested repositories" do
    repo, dir = repository
    write(dir, "b", "2")
    nested = Izar::Change.new(path: "nested/", code: "??", index: "?", worktree: "?")
    changes = repo.status + [nested]
    allow(repo).to receive(:status).and_return(changes)
    repo.stage_all
    expect(status(dir)).to include("A  b\n")
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "updates submodule entries instead of removing them" do
    repo, dir = repository
    nested = File.join(dir, "sub")
    FileUtils.mkdir_p(nested)
    git(nested, "init", "-q")
    git(nested, "commit", "-q", "--allow-empty", "-m", "one")
    git(dir, "add", "sub")
    git(dir, "commit", "-qm", "submodule")
    git(nested, "commit", "-q", "--allow-empty", "-m", "two")
    repo.stage_all
    expect(status(dir)).to eq("M  sub\n")
    repo.unstage("sub")
    expect(status(dir)).to eq(" M sub\n")
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "stages and unstages the changes below a directory" do
    repo, dir = repository
    write(dir, "lib/a", "1")
    write(dir, "library", "2")
    expect(repo.stage("lib/")).to eq("lib/")
    expect(status(dir)).to eq("A  lib/a\n?? library\n")
    repo.unstage("lib")
    expect(status(dir)).to eq("?? lib/a\n?? library\n")
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "rejects paths that do not exist instead of reporting success" do
    repo, dir = repository
    expect { repo.stage("missing") }.to raise_error(Izar::Error, /no such file.*missing/)
    expect { repo.unstage("missing") }.to raise_error(Izar::Error, /not staged/)
    expect { repo.discard("README.md", confirm: true) }.to raise_error(Izar::Error, /no changes/)
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "discards one file without touching a symlink target or needing a commit", unless: Gem.win_platform? do
    repo, dir = long_file
    File.unlink(File.join(dir, "f"))
    File.symlink("README.md", File.join(dir, "f"))
    result = repo.discard("f", confirm: true)
    expect(File.symlink?(File.join(dir, "f"))).to be(false)
    expect(File.binread(File.join(dir, "f"))).to eq(LINES.join)
    expect(File.binread(File.join(dir, "README.md"))).to eq("one\ntwo\n")
    expect(status(dir)).to eq("")
    expect(git(dir, "cat-file", "-p", result[:backup])).to eq("README.md")

    unborn = Dir.mktmpdir("izar")
    git(unborn, "init", "-q")
    write(unborn, "new", "1")
    Izar::Repository.new(unborn).discard("new", confirm: true)
    expect(Dir.children(unborn)).to eq([".git"])
  ensure
    [dir, unborn].compact.each { |path| FileUtils.remove_entry(path) }
  end

  it "refuses to commit during a merge, which would drop the merged parent" do
    repo, dir = repository
    git(dir, "checkout", "-qb", "other")
    write(dir, "other", "1")
    git(dir, "add", "other")
    git(dir, "commit", "-qm", "other")
    git(dir, "checkout", "-q", "main")
    git(dir, "merge", "-q", "--no-ff", "--no-commit", "other")
    expect { repo.commit("merge") }.to raise_error(Izar::Error, /merge is in progress/)
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  def cli(dir, *arguments)
    out, err = StringIO.new, StringIO.new
    [Izar::CLI.run([*arguments, "-C", dir], out: out, err: err, input: StringIO.new), out.string, err.string]
  end

  it "prints numbered hunks that Git can apply and stages one of them" do
    _repo, dir = long_file
    write(dir, "f", EDITED.join)
    code, patch, = cli(dir, "diff", "f")
    expect(code).to eq(0)
    expect(patch).to include("--- a/f\n+++ b/f\n@@ -1,6 +1,6 @@ hunk 1\n", "@@ -22,7 +22,7 @@ hunk 2\n")
    File.binwrite(File.join(dir, ".git", "izar.patch"), patch)
    git(dir, "apply", "--check", "-R", ".git/izar.patch")
    expect(cli(dir, "stage", "f", "--hunk", "2")).to eq([0, "staged hunk 2 of f\n", ""])
    expect(git(dir, "diff", "--cached")).to include("+LINE 25").and(satisfy { |text| !text.include?("+LINE 3") })
    expect(cli(dir, "diff", "--staged")[1]).to include("+LINE 25")
    expect(cli(dir, "stage", "f", "--hunk", "2")).to eq([1, "", "izar: f has 1 hunks to stage, not a hunk 2\n"])
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  # Edits a hunk as "git add -e" would, and compares the index that both produce.
  it "stages and unstages single lines of a hunk" do
    repo, dir = repository
    write(dir, "f", "a\nb\nc\nd\n")
    git(dir, "add", "f")
    git(dir, "commit", "-qm", "f")
    write(dir, "f", "a\nB\nC\nnew\nd\nlast")
    expect(cli(dir, "diff", "f")[1].lines.drop(3)).to eq([" a\n", "-b\n", "-c\n", "+B\n", "+C\n", "+new\n", " d\n", "+last\n", "\\ No newline at end of file\n"])
    expect(cli(dir, "stage", "f", "--hunk", "1", "--lines", "3,5").first).to eq(0)
    expect(git(dir, "show", ":f")).to eq("a\nb\nC\nd\n")
    expect(File.binread(File.join(dir, "f"))).to eq("a\nB\nC\nnew\nd\nlast")
    expect(cli(dir, "stage", "f", "--hunk", "1", "--lines", "1-6")[1]).to eq("staged lines 1-6 of hunk 1 of f\n")
    expect(git(dir, "show", ":f")).to eq("a\nB\nC\nnew\nd\n")
    expect(cli(dir, "diff", "f", "--staged")[1].lines.drop(3)).to eq([" a\n", "-b\n", "-c\n", "+B\n", "+C\n", "+new\n", " d\n"])
    expect(cli(dir, "unstage", "f", "--hunk", "1", "--lines", "2,4").first).to eq(0)
    expect(git(dir, "show", ":f")).to eq("a\nb\nC\nnew\nd\n")
    expect(status(dir)).to eq("MM f\n")
    ["0", "99", "3-1", "1"].each { |lines| expect(cli(dir, "stage", "f", "--hunk", "1", "--lines", lines).first).to eq(1) }
    expect(cli(dir, "stage", "f", "--lines", "1")).to eq([1, "", "izar: --lines requires --hunk\n"])
    expect(repo.status.map(&:code)).to eq(["MM"])
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "reaches the same index in any order of single lines" do
    random = Random.new(1)
    20.times do
      repo, dir = repository
      before, after = Array.new(2) { Array.new(12) { "#{random.rand(5)}\n" }.join }
      write(dir, "f", before)
      repo.stage("f")
      git(dir, "commit", "-qm", "f")
      write(dir, "f", after)
      %w[staged_to_worktree stage_hunk head_to_staged unstage_hunk].each_slice(2) do |source, action|
        until (hunks = repo.diff("f").public_send(source)).empty?
          hunk = hunks.sample(random: random)
          line = hunk.edits.each_index.reject { |index| hunk.edits[index].kind == :equal }.sample(random: random)
          repo.diff("f").public_send(action, hunk, lines: [line])
        end
        expect(git(dir, "show", ":f")).to eq(action == "stage_hunk" ? after : before)
      end
    ensure
      FileUtils.remove_entry(dir) if dir
    end
  end

  it "brings back a discarded file with its staged content" do
    repo, dir = repository
    write(dir, "README.md", "staged\n")
    git(dir, "add", "README.md")
    write(dir, "README.md", "edited here\n")
    write(dir, "new dir/\u3042", "untracked\n")
    before = [status(dir), git(dir, "show", ":README.md")]
    expect(cli(dir, "discard", "README.md", "new dir/\u3042", "--yes")[1]).to include("izar undo")
    expect(status(dir)).to eq("")
    expect(cli(dir, "undo")).to eq([0, "brought back new dir/\u3042\n", ""])
    expect(cli(dir, "undo", "README.md").first).to eq(0)
    expect([status(dir), git(dir, "show", ":README.md")]).to eq(before)
    expect(File.binread(File.join(dir, "README.md"))).to eq("edited here\n")
    expect(File.binread(File.join(dir, "new dir", "\u3042"))).to eq("untracked\n")
    expect(cli(dir, "undo")).to eq([1, "", "izar: no discard to undo\n"])
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "does not replace later work when it brings back a discarded file" do
    repo, dir = repository
    write(dir, "README.md", "first\n")
    write(dir, "new", "first\n")
    %w[README.md new].each { |path| repo.discard(path, confirm: true) }
    write(dir, "README.md", "later\n")
    write(dir, "new", "later\n")
    git(dir, "config", "core.excludesFile", File.join(dir, ".git", "ignored"))
    File.binwrite(File.join(dir, ".git", "ignored"), "new\n")
    %w[README.md new].each do |path|
      expect { repo.undo_discard(path) }.to raise_error(Izar::Error, /changed since/)
      expect(File.binread(File.join(dir, path))).to eq("later\n")
    end
    git(dir, "checkout", "README.md")
    expect(repo.undo_discard("README.md")).to eq("README.md")
    expect(File.binread(File.join(dir, "README.md"))).to eq("first\n")
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "amends the last commit and keeps its author and message" do
    _repo, dir = repository
    git(dir, "config", "user.name", "Other")
    git(dir, "config", "user.email", "other@example.com")
    expect(cli(dir, "commit", "--amend")).to eq([1, "", "izar: nothing staged\n"])
    write(dir, "README.md", "amended\n")
    git(dir, "add", "README.md")
    expect(cli(dir, "commit", "--amend").first).to eq(0)
    expect(git(dir, "log", "--format=%an %cn %s")).to eq("Test Other initial\n")
    expect(git(dir, "show", "HEAD:README.md")).to eq("amended\n")
    expect(cli(dir, "commit", "--amend", "-m", "reworded").first).to eq(0)
    expect(git(dir, "log", "--format=%an %s")).to eq("Test reworded\n")
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "stages the hunk and the line under the cursor" do
    _repo, dir = long_file
    write(dir, "f", EDITED.join)
    write(dir, "g", "g\n")
    session = Izar::TUI::Session.new(Izar::Model.new(dir))
    session.dispatch("n")
    shown = StringIO.new
    Izar::View.render(session.model, out: shown, size: [18, 80])
    expect(shown.string).to include("> -line 25\n").and(satisfy { |text| !text.include?("hunk 1") })
    expect(session.dispatch("s")).to eq(:hunk)
    expect(git(dir, "diff", "--cached")).to include("+LINE 25").and(satisfy { |text| !text.include?("+LINE 3") })
    session.dispatch("]")
    session.dispatch("l")
    expect(git(dir, "show", ":f").lines[2, 3]).to eq(["line 3\n", "LINE 3\n", "line 4\n"])
    session.dispatch("j")
    expect(session.model.selected_path).to eq("g")
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "refuses to stage a hunk that the file no longer has" do
    _repo, dir = long_file
    write(dir, "f", EDITED.join)
    session = Izar::TUI::Session.new(Izar::Model.new(dir))
    session.model.diff_lines
    write(dir, "f", "new\n")
    expect(session.dispatch("s")).to eq(:error)
    expect(session.message).to include("reload")
    expect(git(dir, "diff", "--cached")).to eq("")
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "reports missing arguments without a backtrace" do
    _repo, dir = repository
    %w[stage unstage discard commit].each do |command|
      code, _out, err = cli(dir, command)
      expect([code, err]).to match([1, /\Aizar: #{command} requires/])
    end
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "shows staged changes, missing newlines, and escaped control characters" do
    _repo, dir = repository
    write(dir, "README.md", "one\n\e[31mred")
    git(dir, "add", "README.md")
    output = cli(dir, "status")[1]
    expect(output).to include("-two\n+\\x1B[31mred\n\\ No newline at end of file\n")
    expect(output).not_to include("\e")
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "returns to column one after each line in the terminal workspace", unless: Gem.win_platform? do
    require "pty"
    _repo, dir = repository
    write(dir, "README.md", "changed\n")
    output = +""
    PTY.spawn(RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-r", "izar",
      "-e", "exit Izar::CLI.run(ARGV)", "status", "--tui", "-C", dir) do |reader, writer, pid|
      loop do
        output << reader.readpartial(4_096)
        break if output.include?("[q] quit")
      end
      writer.write("q")
      begin
        loop { output << reader.readpartial(4_096) }
      rescue EOFError, Errno::EIO
        nil # The workspace exited.
      end
      Process.wait(pid)
    end
    expect(output).to include("+changed\r\n")
    expect(output).not_to match(/(?<!\r)\n/)
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "rejects truncated configuration" do
    Tempfile.create(["izar", ".jsonc"]) do |file|
      file.write('{"diff":{"context":1}')
      file.close
      expect { Izar::Config.load(file.path) }.to raise_error(Izar::Error, /invalid config/)
    end
  end

  it "rejects empty commits and protects discard behind confirmation" do
    repo, dir = repository
    expect { repo.commit(" ") }.to raise_error(Izar::Error, /empty/)
    File.binwrite(File.join(dir, "README.md"), "changed\n")
    expect { repo.discard("README.md") }.to raise_error(Izar::Error, /confirmation/)
    result = repo.discard("README.md", confirm: true)
    expect(result[:message]).to include("README.md")
    expect(File.read(File.join(dir, "README.md"))).to eq("one\ntwo\n")
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "unstages a deletion without requiring a worktree stat" do
    repo, dir = repository
    File.unlink(File.join(dir, "README.md"))
    repo.stage("README.md")
    repo.unstage("README.md")
    expect(repo.status.map(&:code)).to eq([" D"])
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "dispatches TUI stage actions through the model" do
    repo, dir = repository
    File.binwrite(File.join(dir, "README.md"), "changed\n")
    model = Izar::Model.new(dir)
    expect(Izar::TUI::Session.new(model).dispatch(" ")).to eq(:stage)
    expect(repo.status.map(&:code)).to eq(["M "])
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "filters through the interactive session and exposes messages to the view" do
    repo, dir = repository
    File.binwrite(File.join(dir, "notes.txt"), "notes\n")
    model = Izar::Model.new(dir)
    session = Izar::TUI::Session.new(model)
    expect(session.dispatch("/", filter_text: "notes")).to eq(:filter)
    expect(model.paths).to eq(["notes.txt"])
    session.dispatch("?")
    expect(model.message).to include("j/k move")
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "honors configured stage and commit keys" do
    repo, dir = repository
    File.binwrite(File.join(dir, "README.md"), "changed\n")
    model = Izar::Model.new(dir, config: Izar::Config::DEFAULTS.merge("keymap" => {"stage" => "t", "commit" => "m"}))
    session = Izar::TUI::Session.new(model)
    expect(session.dispatch("t")).to eq(:stage)
    expect(repo.status.map(&:code)).to eq(["M "])
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "rejects malformed configuration before key dispatch" do
    path = Tempfile.new(["izar", ".jsonc"])
    path.write('{"keymap":{"stage":42}}')
    path.close
    expect { Izar::Config.load(path.path) }.to raise_error(Izar::Error, /keymap.stage/)
  ensure
    path&.unlink
  end

  it "resolves the configured UI theme" do
    expect(Izar::Theme.resolve("light")).to eq(Zaniah::Theme.light)
    expect { Izar::Theme.resolve("unknown") }.to raise_error(Izar::Error, /unknown theme/)
  end

  it "renders a large highlighted diff through the virtualized view" do
    repo, dir = repository
    File.binwrite(File.join(dir, "README.md"), (1..1_000).map { |line| "line #{line}\n" }.join)
    model = Izar::Model.new(dir)
    window = Zaniah::Platform.open_window(backend: :headless, width: 1_200, height: 800)
    window.draw { Izar::View.element(model) }
    window.tick
    expect(window.device.pixels).not_to be_empty
  ensure
    window&.close
    FileUtils.remove_entry(dir) if dir
  end

  def gui_model
    _, dir = repository
    write(dir, "long.txt", (1..200).map { |number| "\tline #{number} \u65e5\u672c\u8a9e #{"word " * 60}\n" }.join)
    [Izar::Model.new(dir), dir]
  end

  # Runs the native window's own loop once against a headless window.
  def run_gui(model, size: {width: 480, height: 240})
    app = Zaniah::App.new
    window = app.open_window(backend: :headless, **size)
    allow(Zaniah::App).to receive(:new).and_return(app)
    allow(app).to receive(:open_window).and_return(window)
    allow(window).to receive(:run) { window.tick; yield window }
    output = StringIO.new
    Izar::GUI.run(model, output: output)
    expect(output.string).to eq("")
    window
  end

  it "draws text in the native window and closes its text system" do
    model, dir = gui_model
    drawn = []
    closed = false
    allow_any_instance_of(Zaniah::TextSystem::Renderer).to receive(:paint_line).and_wrap_original do |original, scene, line, **options|
      drawn << [line.text, options[:x], options[:y]]
      original.call(scene, line, **options)
    end
    window = run_gui(model) do |running|
      expect(running.text_system).to receive(:close).and_wrap_original { |original| closed = true; original.call }
    end
    expect(closed).to be(true)
    expect(window).to be_closed
    texts = drawn.map(&:first)
    expect(texts).to include("?? long.txt", "Diff: long.txt", "+", a_string_starting_with("    line 1 \u65e5\u672c\u8a9e word"))
    rows = drawn.select { |text, _, _| text == "+" }.map(&:last)
    expect(rows.length).to be > 3
    expect(rows.each_cons(2).map { |first, second| (second - first).round(3) }.uniq).to eq([20])
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "keeps the scroll position between frames until another file is selected" do
    model, dir = gui_model
    write(dir, "other.txt", "other\n")
    model.reload.select("long.txt")
    state = {}
    window = Zaniah::Platform.open_window(backend: :headless, width: 240, height: 200)
    window.draw { Izar::View.element(model, state, height: 200) }
    window.tick
    state[:diff_list].scroll_to(100)
    2.times { window.request_frame; window.tick }
    expect(state[:diff_list].scroll_y).to eq(2_000)
    model.reload
    window.request_frame
    window.tick
    expect(state[:diff_list].scroll_y).to eq(2_000)
    model.select("other.txt")
    window.request_frame
    window.tick
    expect(state[:diff_list].scroll_y).to eq(0)
  ensure
    window&.close
    FileUtils.remove_entry(dir) if dir
  end

  it "highlights code by token" do
    repo, dir = repository
    write(dir, "a.rb", "def a = 1\n")
    tokens = repo.diff("a.rb").highlight.first
    expect(tokens.map { |token, text| [token&.shortname, text] }).to include(["k", "def"], ["mi", "1"])
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "completes GUI-style staging asynchronously" do
    repo, dir = repository
    File.binwrite(File.join(dir, "README.md"), "changed\n")
    model = Izar::Model.new(dir)
    expect(model.stage_selected(async: true)).to be(true)
    100.times do
      break if model.poll_operation
      sleep 0.01
    end
    expect(model.busy?).to be(false)
    expect(repo.status.map(&:code)).to eq(["M "])
  ensure
    FileUtils.remove_entry(dir) if dir
  end
end
