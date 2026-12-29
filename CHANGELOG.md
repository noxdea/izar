# Changelog

## Unreleased

- Turn the spinner while the window works on something. It stood still.

## 0.1.3 - 2026-12-29

- Stage all changes with `a` again. In the terminal workspace, the key did what `A` does: it asked for a message and amended the last commit. In the native window, it did nothing.
- Discard changes only with `X`. In the terminal workspace, `x` asked to discard them as well.
- Show the keys with `?` in the native window, where the shift key kept it from working on macOS.
- Unstage only the chosen lines of a deleted file with `--lines` and `l`, which brought back the whole file.
- Escape control characters in the file names that `izar diff` shows in a terminal.

## 0.1.2 - 2026-12-28

- Allow `require "zaniah"` after `require "izar"`, which raised `NameError`.

## 0.1.1 - 2026-12-24

- Keep remaining edits visible to Git after staging or unstaging a hunk, or unstaging a file. The index recorded the file as unmodified.
- Stage symlinks, mode changes, and submodule commits as Git does; staging a submodule used to remove it.
- Stage and unstage deletions by hunk, and drop index entries that a new file or directory replaces.
- Discard only the named file instead of stashing and restoring the whole working tree, never write through a symlink, and work before the first commit.
- Refuse to commit during a merge, which dropped the merged parent.
- Report missing paths and arguments instead of claiming success or printing a backtrace.
- Choose the hunk that `s` stages with `n` and `p`, and stage single lines with `[`, `]`, and `l`, in both workspaces. Add `--lines` to `stage` and `unstage`.
- Add `izar undo` and the `u` key, which bring a discarded file back together with its staged content.
- Add `izar commit --amend` and the `A` key.
- Show the diff around the chosen line in the terminal workspace, with a header for each hunk.
- Move past partly staged files with `j`, which stopped there.
- Add `izar diff` and `--hunk N` for `stage` and `unstage`, and accept several paths and directories.
- Show staged changes when a file has no others, mark missing final newlines, and escape control characters.
- Fix staggered lines in the terminal workspace, prompt for a message with a rebound commit key, and quit on Ctrl+C.
- Honor `diff.context: 0`, and reject malformed configuration files.
- Draw text in the native window, which opened without any, and show non-ASCII content and syntax colors there.
- Scroll the diff and the file list in the native window, and fit both to the window. Long lines no longer overlap the next ones.
- Write the index once in `stage_all`, and load the UI only for the interactive workspaces.

## 0.1.0 - 2026-09-20

- Initial release.
