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

  # A repository with these committed files, inside the block only.
  def with_files(files = {})
    repo, dir = repository
    files.each do |path, content|
      write(dir, path, content)
      # Older than any edit, or Git may take an edit of the same length for the same content.
      File.utime(Time.at(1_000), Time.at(1_000), File.join(dir, path))
    end
    git(dir, "add", "-A")
    git(dir, "commit", "-q", "--allow-empty", "-m", "files")
    yield repo, dir
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  def modes(dir) = git(dir, "ls-files", "-s").lines.to_h { |line| line.chomp.split(/[ \t]/, 4).values_at(3, 0) }

  it "counts the commits that a branch and its upstream do not share" do
    with_files do |repo, dir|
      header = -> { cli(dir, "status")[1].lines.first }
      expect(header.call).to eq("main \u21910 \u21930 \u00b7 0 changes\n")
      git(dir, "commit", "-q", "--allow-empty", "-m", "upstream")
      git(dir, "update-ref", "refs/remotes/origin/main", "HEAD")
      expect(header.call).to start_with("main \u21910 \u21930 ")
      git(dir, "reset", "-q", "--hard", "HEAD~1")
      2.times { git(dir, "commit", "-q", "--allow-empty", "-m", "local") }
      write(dir, "new", "1")
      expect(header.call).to eq("main \u21912 \u21931 \u00b7 1 changes\n")
      expect([File.realpath(repo.root), repo.head]).to eq([File.realpath(dir), git(dir, "rev-parse", "HEAD").chomp])

      File.binwrite(File.join(dir, ".git", "refs", "remotes", "origin", "main"), "#{"a" * 40}\n")
      expect(repo.ahead_behind).to eq(ahead: 0, behind: 0)
      git(dir, "checkout", "-q", "--detach")
      expect(header.call).to start_with("(detached) \u21910 \u21930 ")
    end
    unborn = Dir.mktmpdir("izar")
    git(unborn, "init", "-q", "-b", "main")
    expect(Izar::Repository.new(unborn).ahead_behind).to eq(ahead: 0, behind: 0)
  ensure
    FileUtils.remove_entry(unborn) if unborn
  end

  it "filters the paths of the status, with or without Spica" do
    with_files do |_repo, dir|
      %w[notes.txt other.txt].each { |path| write(dir, path, "1") }
      paths = ->(filter) { Izar::Model.new(dir).filter(filter).paths }
      expect(cli(dir, "status", "--filter", "notes")[1]).to include("notes.txt").and(satisfy { |text| !text.include?("other.txt") })
      expect([paths.call("nts"), paths.call(""), paths.call(nil)]).to eq([%w[notes.txt], %w[notes.txt other.txt], %w[notes.txt other.txt]])
      hide_const("Spica")
      expect([paths.call("nts"), paths.call("tes")]).to eq([[], %w[notes.txt]])
    end
  end

  it "stages given content with the mode of the file", unless: Gem.win_platform? do
    with_files("tool" => "1\n") do |repo, dir|
      File.chmod(0o755, File.join(dir, "tool"))
      git(dir, "commit", "-qam", "tool")
      write(dir, "script", "1\n")
      File.chmod(0o755, File.join(dir, "script"))
      git(dir, "rm", "-q", "--cached", "tool")
      File.chmod(0o644, File.join(dir, "tool"))
      expect(%w[script tool missing].map { |path| repo.stage_content(path, "2\n") }).to eq(%w[script tool missing])
      expect(modes(dir)).to include("script" => "100755", "tool" => "100755", "missing" => "100644")
      expect(git(dir, "show", ":missing")).to eq("2\n")
      expect(status(dir)).to eq("AD missing\nAM script\nMM tool\n")
    end
  end

  it "follows core.fileMode for the modes that it stages", unless: Gem.win_platform? do
    with_files("tool" => "1\n") do |repo, dir|
      File.symlink("tool", File.join(dir, "link"))
      File.chmod(0o755, File.join(dir, "tool"))
      git(dir, "add", "-A")
      write(dir, "group", "1\n")
      File.chmod(0o655, File.join(dir, "group"))
      repo.stage("group")
      expect(modes(dir)).to include("tool" => "100755", "link" => "120000", "group" => "100644")

      git(dir, "config", "core.fileMode", "false")
      File.unlink(File.join(dir, "link"))
      %w[tool link new].each { |path| write(dir, path, "2\n") }
      File.chmod(0o644, File.join(dir, "tool"))
      File.chmod(0o755, File.join(dir, "new"))
      %w[tool link new].each { |path| Izar::Repository.new(dir).stage(path) }
      expect(modes(dir)).to include("tool" => "100755", "link" => "100644", "new" => "100644")
    end
  end

  it "stages files that became directories, and submodules that are gone" do
    with_files("a" => "1", "b/c" => "2") do |repo, dir|
      File.unlink(File.join(dir, "a"))
      write(dir, "a/x", "3")
      expect { repo.discard("a", confirm: true) }.to raise_error(Izar::Error, "cannot replace a directory: a")
      repo.stage("a/x")
      expect(git(dir, "ls-files")).to eq("README.md\na/x\nb/c\n")
      git(dir, "reset", "-q")
      repo.stage_all
      expect(git(dir, "ls-files")).to eq("README.md\na/x\nb/c\n")

      nested = File.join(dir, "sub")
      FileUtils.mkdir_p(nested)
      git(nested, "init", "-q")
      git(nested, "commit", "-q", "--allow-empty", "-m", "one")
      git(dir, "add", "sub")
      git(dir, "commit", "-qm", "submodule")
      git(nested, "commit", "-q", "--allow-empty", "-m", "two")
      expect { repo.discard("sub", confirm: true) }.to raise_error(Izar::Error, "cannot discard a submodule: sub")
      FileUtils.remove_entry(nested)
      repo.stage_all
      expect(status(dir)).to eq("D  sub\n")
    end
  end

  it "discards and brings back deletions, modes, and symlinks", unless: Gem.win_platform? do
    with_files("d/gone" => "1\n", "tool" => "2\n", "file" => "3\n") do |repo, dir|
      File.chmod(0o755, File.join(dir, "tool"))
      git(dir, "commit", "-qam", "tool")
      FileUtils.remove_entry(File.join(dir, "d"))
      write(dir, "tool", "edited\n")
      File.chmod(0o644, File.join(dir, "tool"))
      File.unlink(File.join(dir, "file"))
      File.symlink("tool", File.join(dir, "file"))
      before = status(dir)
      messages = %w[d/gone tool file].map { |path| cli(dir, "discard", path, "--yes")[1] }
      expect(messages.map { |text| text.include?("git cat-file") }).to eq([false, true, true])
      expect(status(dir)).to eq("")
      expect(File.stat(File.join(dir, "tool")).mode & 0o777).to eq(0o755)

      3.times { repo.undo_discard }
      expect(status(dir)).to eq(before)
      expect(File.readlink(File.join(dir, "file"))).to eq("tool")
      expect(File.exist?(File.join(dir, "d", "gone"))).to be(false)
      File.binwrite(File.join(dir, ".git", "izar-discards"), "- - - \n")
      expect { repo.undo_discard }.to raise_error(Izar::Error, /\Aunreadable discard log: /)
    end
  end

  it "reports what cannot be amended" do
    dir = Dir.mktmpdir("izar")
    git(dir, "init", "-q")
    expect(cli(dir, "commit", "--amend", "-m", "x")).to eq([1, "", "izar: nothing to amend\n"])
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  # The lines count from the header of the first hunk, as in "izar stage f --hunk 1 --lines 2".
  it "stages and unstages lines at the ends of a file as Git records them" do
    [["a\n", "b\n", "1", "", "2", "a\nb\n"], ["a\nb\nc\nd\n", "a\nB\nC\nd\n", "2,4", "a\nB\nc\nd\n", "3,5", "a\nb\nC\nd\n"],
      ["a\nb", "a\nb\nc\n", "4", "a\nb\nc\n", "2-3", "a\nb\n"], ["a\nb\n", nil, "1", "b\n", "2", "a\n"], [nil, "a\nb\n", "1", "a\n", "2", "b\n"]
    ].each do |committed, current, lines, expected, others, rest|
      with_files(committed ? {"f" => committed} : {}) do |_repo, dir|
        change = lambda do
          current ? write(dir, "f", current) : File.unlink(File.join(dir, "f"))
          git(dir, "add", "-N", "f") unless committed
        end
        change.call
        staged = lambda do |selection|
          expect(cli(dir, "stage", "f", "--hunk", "1", "--lines", selection)[2]).to eq("")
          git(dir, "show", ":f")
        end
        expect([committed, current, staged.call(lines)]).to eq([committed, current, expected])
        git(dir, "reset", "-q")
        git(dir, "add", "-N", "f") unless committed
        expect([committed, current, staged.call(others)]).to eq([committed, current, rest])

        # Unstaging what was not chosen leaves what was.
        git(dir, "add", "-A", "f")
        everything = Izar::Repository.new(dir).diff("f").head_to_staged.first.edits.each_with_index.reject { |edit, _| edit.kind == :equal }.map { |_, index| index + 1 }
        chosen = Izar::CLI.send(:positions, Struct.new(:edits).new(Array.new(9)), lines).map { |index| index + 1 }
        next if (everything - chosen).empty? || committed == "a\nb"
        expect(cli(dir, "unstage", "f", "--hunk", "1", "--lines", (everything - chosen).join(","))[2]).to eq("")
        expect([committed, current, git(dir, "show", ":f")]).to eq([committed, current, expected])
      end
    end
  end

  it "names the lines that a hunk has" do
    with_files("f" => "a\n") do |_repo, dir|
      write(dir, "f", "b\n")
      %w[0 3 2-1 0-2 1-3].each do |lines|
        expect(cli(dir, "stage", "f", "--hunk", "1", "--lines", lines)[2]).to eq("izar: --lines must name lines from 1 to 2 of the hunk\n"), lines
      end
      expect(cli(dir, "stage", "f", "--hunk", "1", "--lines", "1-2")[1]).to eq("staged lines 1-2 of hunk 1 of f\n")
      expect(cli(dir, "diff")[1]).to eq("")
      expect(cli(dir, "diff", "--staged")[1]).to eq("--- a/f\n+++ b/f\n@@ -1,1 +1,1 @@ hunk 1\n-a\n+b\n")
      diff = Izar::Repository.new(dir).diff("f")
      expect([diff.lines, diff.lines(staged: true)]).to eq([[], [[:delete, "a\n"], [:insert, "b\n"]]])
      git(dir, "config", "user.name", "Test")
      git(dir, "config", "user.email", "test@example.com")
      expect(cli(dir, "commit", "-m", "done")[1]).to match(/\Acommitted \h{40}\n\z/)
      expect(cli(dir, "commit", "--amend", "-m", "again")[1]).to match(/\Aamended \h{40}\n\z/)
      expect(cli(dir, "nothing")).to eq([1, "", "izar: unknown command: nothing\n"])
      expect { cli(dir, "--help") }.to output(/\AUsage: izar \[status\|/).to_stdout.and(raise_error(SystemExit))
    end
  end

  it "prints binary files and control characters safely" do
    with_files("bin" => "a\0b", "f" => "a\n") do |_repo, dir|
      write(dir, "bin", "a\0c")
      write(dir, "f", "\e[31m\n")
      expect(cli(dir, "diff")[1]).to eq("Binary files differ: bin\n--- a/f\n+++ b/f\n@@ -1,1 +1,1 @@ hunk 1\n-a\n+\e[31m\n")
      terminal = StringIO.new
      terminal.define_singleton_method(:tty?) { true }
      Izar::View.patch("\e[2Jf", Izar::Repository.new(dir).diff("f").hunks, out: terminal)
      expect(terminal.string).to eq("--- a/\\x1B[2Jf\n+++ b/\\x1B[2Jf\n@@ -1,1 +1,1 @@ hunk 1\n-a\n+\\x1B[31m\n")
      model = Izar::Model.new(dir)
      expect(model.selected_path).to eq("bin")
      out = StringIO.new
      Izar::View.render(model, out: out)
      expect(out.string).to include("\nDiff: bin\nBinary file\n")
    end
  end

  it "moves between files, hunks, and lines without leaving them" do
    lines = (1..40).map { |number| "line #{number}\n" }
    with_files("f" => lines.join) do |_repo, dir|
      changed = lines.map { |line| line.sub(/line (3|4|20|37)$/, 'LINE \1') }
      write(dir, "f", changed.join)
      %w[g h].each { |path| write(dir, path, "1\n") }
      session = Izar::TUI::Session.new(Izar::Model.new(dir))
      model = session.model
      expect([model.query, model.selected_path, model.message, model.busy?]).to eq(["", "f", nil, false])
      paths = %w[k j k j j j k k k].map { |key| session.dispatch(key); model.selected_path }
      expect(paths).to eq(%w[f g f g h h g f f])

      changes = model.diff_lines.each_index.reject { |index| model.diff_lines[index].first == :equal }
      expect(changes.length).to eq(8)
      rows = ->(keys) { keys.chars.map { |key| session.dispatch(key); changes.index(model.cursor) } }
      expect(changes.index(model.cursor)).to eq(0)
      expect(rows.call("[]][" + "]" * 8 + "[")).to eq([0, 1, 2, 1, 2, 3, 4, 5, 6, 7, 7, 7, 6])
      expect(rows.call("npppnnnn")).to eq([6, 4, 0, 0, 4, 6, 6, 6])

      session.dispatch("p")
      expect(session.dispatch("s")).to eq(:hunk)
      expect(git(dir, "show", ":f")).to include("LINE 20").and(satisfy { |text| !text.match?(/LINE (3|4|37)$/) })
      expect(model.diff_lines[model.cursor]).to eq([:delete, "line 37\n"])
    end
  end

  it "keeps its place at the first change when the last hunk of a file is staged" do
    with_files("a" => LINES.join, "b" => LINES.join) do |_repo, dir|
      %w[a b].each { |path| write(dir, path, EDITED.join) }
      session = Izar::TUI::Session.new(Izar::Model.new(dir))
      "nss".each_char { |key| session.dispatch(key) }
      expect(session.model.selected_path).to eq("a")
      expect(status(dir)).to eq("M  a\n M b\n")
      expect(session.model.diff_lines[session.model.cursor]).to eq([:delete, "line 3\n"])
    end
  end

  it "stages, commits, amends, discards, and undoes from the workspace" do
    with_files("f" => "a\n") do |_repo, dir|
      write(dir, "f", "b\n")
      write(dir, "g", "c\n")
      session = Izar::TUI::Session.new(Izar::Model.new(dir))
      step = ->(key, **options) { [session.dispatch(key, **options), session.message, status(dir)] }
      expect(step.call(" ")).to eq([:stage, nil, "M  f\n?? g\n"])
      expect(step.call(" ")).to eq([:stage, nil, " M f\n?? g\n"])
      expect(step.call("X")).to eq([:discard, "discard cancelled", " M f\n?? g\n"])
      expect(session.model.message).to eq("discard cancelled")
      expect(step.call("X", confirm: true)).to eq([:discard, nil, "?? g\n"])
      expect(session.model.selected_path).to eq("g")
      expect(step.call("u")).to eq([:undo, nil, " M f\n?? g\n"])
      expect(session.model.selected_path).to eq("f")
      expect(step.call("a")).to eq([:stage_all, nil, "M  f\nA  g\n"])
      expect(session.model.groups[:staged].map(&:path)).to eq(%w[f g])
      expect(step.call("c")).to eq([:commit, "commit message cannot be empty", "M  f\nA  g\n"])
      expect(session.model.message).to eq("commit message cannot be empty")
      git(dir, "config", "user.name", "Test")
      git(dir, "config", "user.email", "test@example.com")
      expect(step.call("c", commit_message: "one")).to eq([:commit, nil, ""])
      expect(session.model.message).to be_nil
      expect(session.model.paths).to eq([])
      count = git(dir, "rev-list", "--count", "HEAD")
      expect(step.call("A", commit_message: "two")).to eq([:amend, nil, ""])
      expect([git(dir, "log", "-1", "--format=%s"), git(dir, "rev-list", "--count", "HEAD")]).to eq(["two\n", count])

      "jknp][ slr".each_char { |key| expect(session.dispatch(key)).not_to eq(:error), key }
      expect(step.call("X", confirm: true).first).to eq(:discard)
      expect([session.model.diff, session.model.diff_lines, session.model.selected_path]).to eq([nil, [], nil])
      expect(step.call("u")).to eq([:error, "no discard to undo", ""])
      expect(session.dispatch("q")).to eq(:quit)
    end
  end

  it "stages the rest of a partly staged file, and leaves a clean tree alone" do
    with_files("f" => LINES.join) do |repo, dir|
      model = Izar::Model.new(dir)
      expect([model.stage_selected, model.unstage_selected]).to eq([model, model])
      expect([cli(dir, "diff", "f"), repo.grouped]).to eq([[0, "", ""], {staged: [], unstaged: [], untracked: []}])

      write(dir, "f", EDITED.join)
      model.reload
      last = model.diff_lines.rindex { |kind, _| kind != :equal }
      model.move_line(99)
      expect(model.cursor).to eq(last)
      model.stage_selected_line
      expect(status(dir)).to eq("MM f\n")
      expect(model.cursor).to eq(model.diff_lines.rindex { |kind, _| kind != :equal })
      model.toggle_selected
      expect(status(dir)).to eq("M  f\n")
      model.toggle_selected
      expect(status(dir)).to eq(" M f\n")

      expect(cli(dir, "discard", "f")).to match([1, "", /confirmation/])
      expect(status(dir)).to eq(" M f\n")
    end
  end

  it "runs one operation at a time in the background, and keeps its error" do
    with_files("f" => "a\n") do |_repo, dir|
      write(dir, "f", "b\n")
      model = Izar::Model.new(dir)
      gate = Queue.new
      allow(model.repository).to receive(:stage) { gate.pop; raise Izar::Error, "index is locked" }
      expect(model.stage_selected(async: true)).to be(true)
      expect([model.busy?, model.poll_operation, model.stage_all(async: true), model.operation.done?]).to eq([true, false, false, false])
      gate << true
      Thread.pass until model.operation.done?
      expect([model.busy?, model.poll_operation, model.message, model.operation, model.poll_operation]).to eq([false, true, "index is locked", nil, false])
    end
  end

  it "shows as much context as the configuration says" do
    with_files("f" => LINES.join) do |_repo, dir|
      write(dir, "f", EDITED.join)
      length = ->(config) { Izar::Model.new(dir, config: config).hunks.first.edits.length }
      expect(length.call({})).to eq(7)
      write(dir, ".izar.jsonc", %({"diff": {"context": 1}} // short\n))
      model = Izar::Model.new(dir)
      expect(model.hunks.first.edits.length).to eq(4)
      expect(model.config).to eq(Izar::Config::DEFAULTS.merge("diff" => {"context" => 1, "highlight" => true}))
    end
  end

  it "says what is wrong with a configuration" do
    Tempfile.create(["izar", ".jsonc"]) do |file|
      load = lambda do |text|
        File.write(file.path, text)
        Izar::Config.load(file.path)
      rescue Izar::Error => error
        error.message
      end
      {
        "[]" => "Izar config must be an object", '{"colour": 1}' => "unknown config key: colour", '{"theme": 1}' => "theme must be a string",
        '{"split_ratio": "a"}' => "split_ratio must be between 0 and 1", '{"split_ratio": -0.1}' => "split_ratio must be between 0 and 1",
        '{"split_ratio": 1.5}' => "split_ratio must be between 0 and 1", '{"keymap": 1}' => "keymap must be an object",
        '{"keymap": {"stage": ""}}' => "keymap.stage must be a non-empty string", '{"keymap": {"commit": 1}}' => "keymap.commit must be a non-empty string",
        '{"keymap": {"quit": "x"}}' => "unknown keymap key: quit", '{"diff": 1}' => "diff must be an object", '{"diff": {"words": 1}}' => "unknown diff key: words",
        '{"diff": {"context": -1}}' => "diff.context must be a non-negative integer", '{"diff": {"context": 1.5}}' => "diff.context must be a non-negative integer",
        '{"diff": {"highlight": 1}}' => "diff.highlight must be boolean"
      }.each { |text, message| expect(load.call(text)).to eq(message), text }
      ['{"split_ratio": 0}', '{"split_ratio": 1}', '{"diff": {"context": 0, "highlight": false}}', '{"keymap": {"stage": "t"}}'].each { |text| expect(load.call(text)).to be_a(Hash), text }
      expect(load.call('{"keymap": {"stage": "t"}}')["keymap"]).to eq("stage" => "t", "commit" => "c")
    end
  end

  it "resolves themes by object, name, and file, with or without Auva" do
    expect(Izar::Theme.resolve(Zaniah::Theme.light)).to eq(Zaniah::Theme.light)
    hide_const("Auva")
    allow(Izar::Theme).to receive(:require).with("auva").and_raise(LoadError)
    expect(Izar::Theme.resolve("light")).to eq(Zaniah::Theme.light)
    stub_const("Auva", Module.new { def self.load(path) = [:file, path]; def self.builtin(name) = [:name, name] })
    expect([Izar::Theme.resolve(__FILE__), Izar::Theme.resolve("light")]).to eq([[:file, __FILE__], [:name, "light"]])
  end

  it "understands keys with and without the keymap of the UI" do
    with_files do |_repo, dir|
      model = Izar::Model.new(dir, config: Izar::Config::DEFAULTS.merge("keymap" => {"stage" => "t", "commit" => "j"}))
      check = lambda do
        session = Izar::TUI::Session.new(model)
        expect(%w[a A X ?].map { |key| session.action(key) }).to eq(%i[stage_all amend discard help])
        expect(["t", "j", " ", "k", "z"].map { |key| session.action(key) }).to eq([:stage, :commit, :stage, :previous, nil])
      end
      expect(Izar::TUI.keymap).to be_a(Zaniah::Input::Keymap)
      check.call
      expect(%w[shift-a shift-x shift-?].map { |key| Izar::TUI::Session.new(model).action(key) }).to eq(%i[amend discard help])
      hide_const("Zaniah::Input::Keymap")
      expect(Izar::TUI.keymap).to be_nil
      check.call
    end
  end

  # A terminal that answers with these keys and lines, and keeps what is written to it.
  def terminal(*keys, size: [24, 80])
    input = Object.new
    input.define_singleton_method(:tty?) { true }
    input.define_singleton_method(:getch) { keys.shift }
    input.define_singleton_method(:gets) { keys.shift }
    %i[noecho cooked].each { |mode| input.define_singleton_method(mode) { |&block| block.call } }
    output = StringIO.new
    output.define_singleton_method(:tty?) { true }
    output.define_singleton_method(:winsize) { size }
    [input, output]
  end

  it "runs the terminal workspace until a key ends it" do
    with_files("f" => "a\n") do |_repo, dir|
      git(dir, "config", "user.name", "Test")
      git(dir, "config", "user.email", "test@example.com")
      write(dir, "f", "b\n")
      write(dir, "g", "c\n")
      run = lambda do |*keys, **options|
        input, output = terminal(*keys, **options)
        expect(Izar::CLI.run(["status", "--tui", "-C", dir], out: output, err: output, input: input)).to eq(0)
        output.string.force_encoding("UTF-8").split("\e[2J\e[H").drop(1)
      end
      expect(["q", "\u0003", "\u0004", nil].map { |key| run.call(key, "a").length }).to eq([1, 1, 1, 1])
      expect(run.call("/", "g\n", "q").last).to include("?? g").and(satisfy { |text| !text.include?("M f") })
      expect(run.call("X", "n", "q").first).to end_with("discard f? [y/N] ")
      expect(status(dir)).to eq(" M f\n?? g\n")
      expect(run.call("X", "Y", "q").last).not_to include("M f")
      expect(run.call("a", "c", "one\n", "q")[1]).to end_with("commit message: ")
      expect(run.call("A", "two\n", "q").first).to end_with("amended message (empty keeps the current one): ")
      expect(git(dir, "log", "--format=%s")).to eq("two\nfiles\ninitial\n")

      write(dir, "f", "#{"x" * 100}\n" * 40)
      short, unknown = run.call("q", size: [18, 10]).first, run.call("q", size: [0, 0]).first
      expect(short.lines.grep(/x/)).to eq(["  +xxxxxx\n"] * 3)
      input, output = terminal("q")
      expect(Izar::TUI.run(Izar::Model.new(dir), input: input, output: output)).to eq(0)
      expect(unknown).to eq(run.call("q", size: [24, 80]).first)
    end
  end

  it "draws once when it is not on a terminal, and says why" do
    with_files do |_repo, dir|
      plain = cli(dir, "status")
      expect(cli(dir, "status", "--tui")).to eq(plain)
      expect(cli(dir, "status", "--gui")[1]).to eq("izar: GUI backend unavailable; using TUI\n#{plain[1]}")
      expect(plain[1]).not_to include("GUI")
      [[true, false], [false, true]].each do |reading, writing|
        input, output = terminal
        input.define_singleton_method(:tty?) { reading }
        output.define_singleton_method(:tty?) { writing }
        expect(Izar::TUI.run(Izar::Model.new(dir), input: input, output: output)).to eq(0)
        expect(output.string).to eq(plain[1])
      end
      allow(Izar::TUI).to receive(:run).and_return(0)
      cli(dir, "status")
      expect(Izar::TUI).not_to have_received(:run)
      cli(dir, "status", "--tui")
      expect(Izar::TUI).to have_received(:run)
    end
  end

  it "prints the whole status" do
    with_files("f" => "a\nb\n", "s" => "1\n") do |_repo, dir|
      write(dir, "s", "2\n")
      git(dir, "add", "s")
      write(dir, "f", "a\nc")
      write(dir, "u", "3\n")
      model = Izar::Model.new(dir)
      model.select("f")
      model.message = "hello"
      out = StringIO.new
      Izar::View.render(model, out: out)
      expect(out.string).to eq(<<~TEXT)
        main \u21910 \u21930 \u00b7 3 changes
        Staged (1)
          M  s
        Unstaged (1)
           M f
        Untracked (1)
          ?? u

        Diff: f
        @@ -1,2 +1,2 @@ hunk 1
         a
        -b
        +c
        \\ No newline at end of file

        hello

        [space] stage  [s] hunk  [l] line  [c] commit  [X] discard  [u] undo  [?] keys  [q] quit
      TEXT
      expect(Izar::TUI.snapshot(model)).to eq("staged: s\nunstaged: f\nuntracked: u")
      model.message = nil
      Izar::View.render(model, out: out = StringIO.new)
      expect(out.string).to include("at end of file\n\n[space]")
    end
  end

  it "keeps the chosen line in the middle of the terminal" do
    numbers = (1..60).map { |number| "#{number}\n" }
    with_files("f" => "") do |_repo, dir|
      write(dir, "f", numbers.join)
      model = Izar::Model.new(dir)
      shown = lambda do |size|
        out = StringIO.new
        Izar::View.render(model, out: out, size: size)
        out.string[/^Diff: f\n(.*?)\n\n/m, 1].lines(chomp: true)
      end
      expect(shown.call([20, 80])).to eq(["  @@ -0,0 +1,60 @@ hunk 1", "> +1", "  +2", "  +3", "  +4", "  +5", "  +6"])
      expect(shown.call([1, 80]).length).to eq(5)
      model.move_line(29)
      expect(shown.call([20, 80])).to eq(["  +27", "  +28", "  +29", "> +30", "  +31", "  +32", "  +33"])
      model.move_line(30)
      expect(shown.call([20, 80])).to eq(["  +54", "  +55", "  +56", "  +57", "  +58", "  +59", "> +60"])
      write(dir, "f", numbers.first(6).join)
      model.reload.move_line(9)
      expect(shown.call([20, 80])).to eq(["  @@ -0,0 +1,6 @@ hunk 1", "  +1", "  +2", "  +3", "  +4", "  +5", "> +6"])
      out = StringIO.new
      write(dir, "f", (1..600).map { |number| "#{number}\n" }.join)
      Izar::View.render(model.reload, out: out)
      expect(out.string.lines.grep(/\A\+/).length).to eq(499)
    end
  end

  # Draws the workspace in a window without a screen, and gives the block a way to draw it again.
  # The drawing returns the texts with their places and colors.
  def workspace(model, width: 800, height: 400)
    state, drawn = {}, []
    allow_any_instance_of(Zaniah::TextSystem::Renderer).to receive(:paint_line).and_wrap_original do |original, scene, line, **options|
      drawn << [line.text, options[:x], options[:y], options[:color]]
      original.call(scene, line, **options)
    end
    window = Zaniah::Platform.open_window(backend: :headless, width: width, height: height)
    window.text_system = Zaniah::TextSystem::Renderer.new
    window.draw { Izar::View.element(model, state, height: height) }
    draw = lambda do
      drawn.clear
      window.request_frame
      window.tick
      drawn.select { |_, _, y| y.between?(0, height) }
    end
    yield window, draw, state
  ensure
    window&.close
  end

  def controls(window, role)
    found = []
    visit = ->(node) { found << node if node.role == role; node.children.each(&visit) }
    visit.call(window.accessibility_tree.root)
    found
  end

  def buttons(window) = controls(window, :button)

  def click(window, bounds)
    point = Zaniah::Point.new(bounds.x + 5, bounds.y + 5)
    window.input(Zaniah::Input::MouseDown.new(position: point, button: :left, modifiers: [], click_count: 1))
    window.input(Zaniah::Input::MouseUp.new(position: point, button: :left, modifiers: []))
  end

  it "shows the files, the message, and a spinner in the native window" do
    with_files("f" => "a\n") do |_repo, dir|
      write(dir, "f", "b\n")
      write(dir, "deep/er/g", "c\n")
      model = Izar::Model.new(dir)
      model.message = "hello"
      workspace(model) do |window, draw|
        texts = draw.call.map(&:first)
        expect(texts).to include("main \u00b7 2 changes", "hello", "Staged (0)", "Unstaged (1)", " M f", "Untracked (1)", "?? g  deep/er", "Diff: f")
        idle = window.device.pixels.dup
        # Only the button of the selected file has a border.
        surface = Zaniah::Color.parse(Zaniah::Theme.dark.colors.surface).to_a.first(3).map { |part| (part * 255).round }
        bordered = buttons(window).to_h do |button|
          edge = ((button.bounds.y + button.bounds.height / 2).round * 800 + button.bounds.x.round) * 4
          [button.label, window.device.pixels.byteslice(edge, 3).bytes != surface]
        end
        expect(bordered).to eq(" M f" => true, "?? g  deep/er" => false)
        expect(controls(window, :progressbar)).to be_empty
        click(window, buttons(window).find { |button| button.label.include?("g  deep/er") }.bounds)
        expect(draw.call.map(&:first)).to include("Diff: deep/er/g")
        expect(model.selected_path).to eq("deep/er/g")

        model.select("f")
        gate = Queue.new
        allow(model.repository).to receive(:stage) { gate.pop }
        draw.call
        window.input(Zaniah::Input::MouseMove.new(position: Zaniah::Point.new(799, 399), modifiers: []))
        draw.call
        expect(window.device.pixels).to eq(idle)
        model.stage_selected(async: true)
        draw.call
        expect(window.device.pixels).not_to eq(idle)
        expect(controls(window, :progressbar).length).to eq(1)
        times = Array.new(12) { sleep 0.05; draw.call.map(&:first) & Zaniah::UI::Spinner::FRAMES }
        expect(times.uniq.length).to be > 1
      ensure
        gate << true if gate
        Thread.pass while model.busy?
      end
      expect(Izar::Model.new(dir).tap { |empty| empty.filter("nothing like this") }.selected_path).to be_nil
      workspace(Izar::Model.new(dir).filter("nothing like this")) do |_window, draw|
        expect(draw.call.map(&:first)).to include("main \u00b7 0 changes", "Select a change", "Choose a file from the sidebar")
      end
    end
  end

  it "marks changed lines, the chosen line, and the start of each hunk" do
    with_files("f" => LINES.join) do |_repo, dir|
      write(dir, "f", EDITED.join)
      model = Izar::Model.new(dir)
      workspace(model, height: 600) do |window, draw|
        rows = draw.call.select { |text, *| ["+", "-", " "].include?(text) }.sort_by { |row| row[2] }
        expect(rows.map(&:first).join).to eq("  -+      -+   ")
        color = ->(name) { Zaniah::Color.parse(Zaniah::Theme.dark.colors.public_send(name)) }
        expect(rows.map(&:last).uniq.map { |value| Zaniah::Color.parse(value) }).to match_array([color.call(:text), color.call(:danger), color.call(:success)])

        # The color right of the text shows the background of the row.
        pixel = ->(y) { window.device.pixels.byteslice((y.round * 800 + 760) * 4, 3).bytes }
        backgrounds = rows.map { |_, _, y| pixel.call(y) }
        context, chosen, inserted, deleted = backgrounds.values_at(0, 2, 3, 10)
        expect(backgrounds.values_at(1, 4, 5, 6, 7, 8, 9, 12, 13).uniq).to eq([context])
        expect([context, chosen, inserted, deleted].uniq.length).to eq(4)
        expect(chosen[0] - context[0]).to be > deleted[0] - context[0]
        expect(deleted[0]).to be > context[0]

        # Only the hunks have a line between them, above the text of the first row.
        lined = ->(upper) { (rows[upper][2].ceil..rows[upper + 1][2].floor).any? { |y| pixel.call(y) != context } }
        expect([0, 5, 6, 7, 8, 12].select(&lined)).to eq([6])
        expect(rows.last[2] - rows.first[2]).to be_within(0.5).of(14 * 20)

        "]]".each_char { |key| Izar::TUI::Session.new(model).dispatch(key) }
        draw.call
        expect(pixel.call(rows[2][2])).to eq(deleted)
        expect(pixel.call(rows[10][2])).to eq(chosen)
      end
    end
  end

  it "scrolls to the chosen line and file, and leaves them where the user scrolled" do
    with_files do |_repo, dir|
      write(dir, "a00", (1..200).map { |number| "text #{number}\n" }.join)
      (1..60).each { |number| write(dir, format("a%02d", number), "one\n") }
      model = Izar::Model.new(dir)
      workspace(model) do |window, draw, state|
        shown = ->(text) { row = draw.call.find { |drawn, *| drawn == text } and row[2] }
        expect([shown.call("text 1"), shown.call("text 100")]).to match([a_value > 100, nil])
        model.move_line(5)
        top = shown.call("text 1")
        expect(top).to be > 100
        model.move_line(94)
        # The row is the last whole one of the list, whose height is 280.
        expect(shown.call("text 100")).to be_within(1).of(top + 260)
        model.move_line(-1)
        expect([shown.call("text 100"), shown.call("text 99")]).to all(be_between(330, 400))
        model.move_line(-60)
        expect(shown.call("text 39")).to be_between(top - 1, top + 1)
        state[:diff_list].scroll_to(150)
        expect([shown.call("text 39"), shown.call("text 151")]).to match([nil, a_value > 100])

        expect(shown.call("?? a30")).to be_nil
        model.select("a30")
        expect(shown.call("?? a30")).to be_between(360, 400)
        expect(shown.call("one")).to be_between(top - 1, top + 1)
        model.select("a29")
        expect(shown.call("?? a30")).to be_between(360, 400)
        model.select("a05")
        expect(shown.call("?? a05")).to be_between(8, 40)
        state[:file_list].scroll_to(40)
        expect([shown.call("?? a05"), shown.call("?? a45")]).to match([nil, Numeric])
        selected = buttons(window).map(&:label)
        expect(selected).to include("?? a45")
      end
    end
  end

  it "shows the start of another file with as many lines" do
    with_files do |_repo, dir|
      %w[a b].each { |path| write(dir, path, (1..200).map { |number| "#{path} #{number}\n" }.join) }
      model = Izar::Model.new(dir)
      workspace(model) do |_window, draw, state|
        first = draw.call.find { |text, *| text == "a 1" }
        state[:diff_list].scroll_to(150)
        expect(draw.call.map(&:first)).not_to include("a 1")
        model.select("b")
        expect(draw.call.find { |text, *| text == "b 1" }&.at(2)).to eq(first[2])
      end
    end
  end

  it "highlights code in the native window as the configuration says" do
    with_files do |_repo, dir|
      write(dir, "a.rb", "\tdef a = \"x\" + 1 # #{"c" * 600}\n")
      color = ->(name) { Zaniah::Color.parse(Zaniah::Theme.dark.colors.public_send(name)) }
      colors = lambda do |highlight|
        config = Izar::Config::DEFAULTS.merge("diff" => {"context" => 3, "highlight" => highlight})
        workspace(Izar::Model.new(dir, config: config), width: 1200) do |_window, draw|
          return draw.call.select { |_, x, y| x > 420 && y > 100 }.map { |text, _, _, value| [text.strip, Zaniah::Color.parse(value)] }
        end
      end
      tokens = colors.call(true)
      expect(tokens.first).to eq(["+", color.call(:success)])
      expect(tokens).to include(["def", color.call(:info)], ["a", color.call(:text)], ["\"x\"", color.call(:success)], ["1", color.call(:warning)])
      comment = tokens.find { |text, _| text.start_with?("#") }
      expect(comment.last).to eq(color.call(:text_muted))
      plain = colors.call(false)
      expect(plain).to match([["+", color.call(:success)], [a_string_starting_with("def a = \"x\" + 1 # ccc"), color.call(:success)]])
      allow(Rouge::Lexer).to receive(:guess).and_raise("no lexer")
      expect(colors.call(true)).to eq(plain)
    end
  end

  it "opens the native window of the platform and works with its keys" do
    with_files("f" => "a\n") do |_repo, dir|
      write(dir, "f", "b\n")
      { "arm64-darwin25" => :mac, "x64-mingw-ucrt" => :windows, "x86_64-linux" => :linux }.each do |platform, backend|
        model = Izar::Model.new(dir, config: Izar::Config::DEFAULTS.merge("theme" => "light"))
        app = Zaniah::App.new
        allow(Zaniah::App).to receive(:new).and_return(app)
        opened = nil
        allow(app).to receive(:open_window).and_wrap_original do |original, **options|
          opened = options
          window = original.call(**options, backend: :headless)
          window.define_singleton_method(:run) { nil }
          allow(window).to receive(:run) do
            key = ->(name) { window.input(Zaniah::Input::KeyDown.new(name, false)); window.tick }
            settle = -> { window.tick until !model.busy? && model.operation.nil? }
            window.tick
            before = window.device.pixels.dup
            corner = before.byteslice((790 * 1200 + 1190) * 4, 3).bytes
            expect(corner).to eq(Zaniah::Theme.light.colors.background.to_a.first(3).map { |part| (part * 255).round })
            %w[c shift-a shift-x].each { |name| key.call(name) }
            expect([model.message, status(dir)]).to eq([nil, " M f\n"])
            window.input(Zaniah::Input::MouseMove.new(position: Zaniah::Point.new(1199, 799), modifiers: []))
            key.call("shift-?")
            expect(model.message).to eq(Izar::TUI::HELP)
            expect(window.device.pixels).not_to eq(before)

            gate = Queue.new
            allow(model.repository).to receive(:stage_all).and_wrap_original { |stage| gate.pop; stage.call }
            key.call("a")
            expect(model.busy?).to be(true)
            waiting = window.device.pixels.dup
            gate << true
            settle.call
            window.tick
            expect(status(dir)).to eq("M  f\n")
            expect(window.device.pixels).not_to eq(waiting)
            key.call("space")
            settle.call
            expect([status(dir), window.closed?]).to eq([" M f\n", false])
            # Without work or keys, there is nothing to draw after the last animation.
            sleep 1
            2.times { window.tick }
            drawn = 0
            allow(Izar::View).to receive(:element).and_wrap_original { |element, *arguments, **options| drawn += 1; element.call(*arguments, **options) }
            5.times { window.tick }
            expect(drawn).to eq(0)
            expect(app.global(:theme).colors.background).to eq(Zaniah::Theme.light.colors.background)
            key.call("q")
            expect(window).to be_closed
          end
          window
        end
        stub_const("RUBY_PLATFORM", platform)
        output = StringIO.new
        Izar::GUI.run(model, output: output)
        expect([output.string, opened]).to eq(["", {backend: backend, width: 1200, height: 800, title: "Izar"}])
      end
    end
  end

  it "falls back to the terminal workspace without a native window" do
    with_files do |_repo, dir|
      allow_any_instance_of(Zaniah::App).to receive(:open_window).and_raise("no display")
      input, output = terminal("q")
      allow(Izar::TUI).to receive(:run) { |_model, output:, **| output.puts "terminal"; 0 }
      expect(Izar::CLI.run(["status", "--gui", "-C", dir], out: output, err: output, input: input)).to eq(0)
      expect(output.string).to eq("izar: GUI backend unavailable; using TUI (no display)\nterminal\n")
      hide_const("Zaniah::Platform")
      Izar::GUI.run(Izar::Model.new(dir), output: output = StringIO.new)
      expect(output.string).to eq("izar: GUI backend unavailable; using TUI (GUI backend unavailable)\nterminal\n")
    end
  end
end
