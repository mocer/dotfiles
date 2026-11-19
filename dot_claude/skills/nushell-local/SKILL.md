---
name: nushell-local
description: Personal Nushell rules and the deprecation list for the pinned Nushell version. Use when writing, editing, reviewing or debugging .nu files or Nushell commands, together with the nushell skill.
---

# Nushell, local rules

This skill complements the `nushell` skill and wins where they differ.
Read `deprecations.md` (next to this file) before writing Nushell code.

## Conventions
- Comments are in English and say why, not what.
- Scripts use `def main` with typed parameters and typed input/output where it
  helps (`nothing -> path`).
- Use `complete` only when the output is needed as data; otherwise let the
  command stream. A non-fatal step uses `try`, and the exit code of an external
  command is in `$env.LAST_EXIT_CODE`.
- Messages go to stderr with `print -e`; the value is the result of the command.
  Bare `print` is lost when the command runs through MCP stdio.
- Read files with `open` or `open --raw`, never `cat` (the alias does not exist
  for you, and `cat` returns text instead of data).

## Checking
- After editing a `.nu` file run `nu --ide-check 100 <file>` and fix every
  diagnostic. On Nushell 0.117.0 it does **not** report deprecations (a file
  using the deprecated `str downcase` gives no diagnostic), so `deprecations.md`
  is the protection. The binary knows its own deprecations:
  `nu -c 'scope commands | where {|c| ($c.deprecation_info | length) > 0 } | select name deprecation_info'`
  lists them with the replacement; use it to confirm a finding before proposing a line.
- `just nu-lint [paths...]` in the dotfiles writes a Markdown report of the
  diagnostics. The report is generated; `deprecations.md` is curated by hand.
