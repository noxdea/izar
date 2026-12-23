---
layout: guide
title: Reviewing and staging changes
description: Use commands and the interactive workspace to stage files, handle hunks, and commit changes.
---

## Choose a workspace

| Command | Behavior |
| --- | --- |
| `izar` or `izar status` | Print the status groups and a diff, then exit |
| `izar status --tui` | Open the interactive terminal workspace |
| `izar status --gui` | Open a native window when terminal input and output are available |
| `izar status -C ../project` | Inspect another repository |
| `izar status --filter README` | Narrow the visible paths |
| `izar diff` or `izar diff lib/example.rb` | Print unstaged changes as numbered hunks |
| `izar diff --staged` | Print staged changes as numbered hunks |

If native startup fails, `--gui` reports the problem and attempts the terminal
workspace. Interactive TUI input also needs terminal output; redirected input or
output produces a status snapshot instead.

## Review files in the terminal

1. Run `izar status --tui` from your repository root.
2. Move with `j` and `k` to select a changed path.
3. Read the diff below the status groups. `+` marks inserted lines and `-` marks
   deleted lines.
4. Press `/`, type a path query, and press Enter to narrow the groups. Submit an
   empty query to show all paths again.
5. Press `r` after changing files in your editor to reload their status.

Path filtering uses Spica's fuzzy matching when Spica is available, with plain
substring matching as a fallback. It filters paths, rather than diff contents.
The interactive workspace shows the part of the diff around the chosen line. The
printed snapshot contains at most 500 lines. Control characters in paths
and file content appear as escapes such as `\x1B`.

## Stage or unstage a file

Press Space on a changed path to stage its current working-tree content. For a
deleted tracked file, this stages the deletion. If the file is fully staged with
no additional working-tree edits, Space unstages it instead.

A partially staged file can appear in both Staged and Unstaged. Space stages its
remaining edits regardless of which entry you reached. Use the explicit
`unstage` command if you want to remove its staged changes while keeping the file
content:

```sh
izar stage lib/example.rb
izar unstage lib/example.rb
```

Both commands accept several paths. A directory stands for every change below it,
and `izar stage .` stages the whole repository:

```sh
izar stage lib spec README.md
```

Press `a` to stage all changes in the repository, including untracked files and
deletions. This acts on the whole repository even when a path filter is active.

## Stage a hunk or a line

A hunk is a block of nearby changed lines and their surrounding context. Press
`n` and `p` to move between hunks, and `]` and `[` to move between changed lines.
The terminal marks the chosen line with `>`, and the native window with a stronger
color.

- Press `s` to stage the chosen hunk.
- Press `l` to stage only the chosen line. A modified line appears as a deleted and
  an inserted line; stage both to stage the whole modification.

For a fully staged file without further edits, `s` and `l` unstage instead. If the
file has changed since Izar displayed it, both stop with an error; press `r` and
choose again.

From a command prompt, print the numbered hunks and pass a number to `--hunk`. Add
`--lines` to choose lines of that hunk, counted from the first line below its `@@`
header. Unchanged lines in a range are ignored:

```sh
izar diff lib/example.rb
izar stage lib/example.rb --hunk 2
izar stage lib/example.rb --hunk 1 --lines 4-6,9
izar diff lib/example.rb --staged
izar unstage lib/example.rb --hunk 1
```

Numbers change after each command, so print the diff again before the next one.
[The Ruby API](repository-api.md#compare-and-stage-hunks) offers the same choice.
The output of `izar diff` is a unified diff that `git apply` accepts.

Both terminal and native diff views show index-to-working-tree changes, or the
staged changes when the file has no others.

## Commit staged changes

In the terminal workspace, press `c`, enter a message, and press Enter. Izar
commits all staged changes, including files hidden by your current filter.
An empty message or an empty index produces an error.

For the same operation from a command prompt:

```sh
izar commit -m "Add installation instructions"
```

Commit identity comes from your Git configuration or Git author and committer
environment variables. See [getting started](index.md#troubleshooting) if an
identity is missing.

To add staged changes to the last commit, press `A` in the terminal workspace or run
`izar commit --amend`. The author stays the same, and so does the message unless
you enter a new one. Amending replaces the commit, so avoid it for commits that you
have already pushed.

## Discard a file

In the terminal workspace, select the path, press uppercase `X`, and respond to
`discard PATH? [y/N]`. Only `y` or `Y` confirms the action; another response cancels
it. From the command line, explicit confirmation is also required:

```sh
izar discard README.md --yes
```

Discard restores a tracked file to its last committed content and resets its
index entry. It removes an untracked or newly added file that has no version in
HEAD. This discards both staged and unstaged changes for that path and leaves
every other file alone.

Press `u` in a workspace or run `izar undo` to bring back the last discarded file,
including what was staged. Repeat it for earlier discards, or name a path:

```sh
izar undo
izar undo README.md
```

Izar remembers the last 100 discards in the Git directory. It does not bring a file
back over later changes to the same path. The content lives in Git objects that no
commit refers to, so Git can prune it, by default after two weeks.

## Keyboard shortcuts

| Key | Action |
| --- | --- |
| `j` / `k` | Select the next / previous path |
| Space | Stage the selected file, or unstage it when fully staged |
| `a` | Stage all repository changes |
| `n` / `p` | Choose the next / previous hunk |
| `]` / `[` | Choose the next / previous changed line |
| `s` | Stage or unstage the chosen hunk |
| `l` | Stage or unstage the chosen line |
| `c` | Enter a message and commit staged changes in the TUI |
| `A` | Amend the last commit in the TUI |
| `X` | Confirm and discard the selected path in the TUI |
| `u` | Bring back the last discarded file |
| `/` | Enter a path filter in the TUI |
| `r` | Reload status |
| `?` | Show a short help message |
| `q` or Ctrl+C | Quit |

You can change the stage and commit bindings in
[configuration](configuration.md#keyboard-bindings).

## Use the native window

Click a path in the sidebar to select it, or move with `j` and `k`. Space, `a`,
`n`, `p`, `[`, `]`, `s`, `l`, `u`, `r`, `?`, and `q` share the terminal workspace's
actions. The native view
highlights syntax and renders up to 50,000 diff lines.

The native window has no commit-message or discard-confirmation dialog, and
ignores the `c`, `A`, and `X` keys. Use the TUI or CLI for those operations. It
also has no filter-text entry; set an initial filter with
`izar status --gui --filter README`. Pressing `/` in the window clears the filter.

Choose appearance and diff settings in [configuration](configuration.md).
