# Local machine

## Tools
- CLI tools are managed by mise; the installed set is `mise ls --current`.
  Check there before using a tool. Never install anything globally (brew,
  winget, apt, cargo install, npm -g, pip): propose a change to the mise
  configuration in the dotfiles instead.
- If a tool is not on PATH, run it with `mise x -- <tool> ...`.
- Prefer: `rg` over grep, `fd` over find, `sd` over sed, `xh` over curl,
  `jaq` (jq syntax) and `yq` for JSON/YAML/TOML, `bat --plain` to show files,
  `eza --tree` for trees, `tokei` for code statistics.
- In a repository, run `just --list` first and prefer its recipes.
- Version control: check for `.jj/`; if present, the repository uses
  Jujutsu (`jj`), otherwise Git. GitHub and GitHub Enterprise through `gh`.
- Work tools: `oc` (OpenShift), `kcli` (Kafka), `usql` (SQL).

## Shell
- My interactive shell is Nushell 0.117, but you do not get my config:
  aliases and personal commands are not available.
- Agent-safe helpers are in a module. Load it explicitly:
  `nu -c 'use <nushell-config-dir>/modules/agent-tools.nu *; repo-dump'`
  (`nu -c '$nu.default-config-dir'` prints the directory).
- On macOS and Linux shell work goes through the Nushell MCP tool
  (`mcp__nushell__evaluate`): external commands as `^cmd`, structured output,
  no sh pipelines (`| rg`, `2>/dev/null`, `cut`, `sed`). To read and search
  prefer the built-in Read, Grep and Glob tools. Bash always asks: use it only
  when evaluate cannot do the job, and say why first.
- Evaluate keeps state across calls: the cwd after a `cd` and `$env` persist, so use
  absolute paths or `cd` explicitly. Durations are Nushell literals (`10min`, `5sec`).
- A call that runs longer than `NU_MCP_PROMOTE_AFTER` (default 120 s) becomes a
  background job: evaluate returns an error with a job id, and the result is
  collected with `job recv`. Set `$env.NU_MCP_PROMOTE_AFTER = 10min` in an earlier
  call than the long command: a value set in the same call does not apply to it.
- Write new scripts in Nushell unless the repository already uses another
  language. Follow the `nushell` and `nushell-local` skills.
- After editing any `.nu` file run `nu --ide-check 100 <file>` and fix every
  diagnostic. It does not report deprecations on 0.117: check them against
  `deprecations.md` of the `nushell-local` skill.
- When you find a deprecated command or syntax, propose a line for
  `deprecations.md` of the `nushell-local` skill. Edit it in the dotfiles
  source (`chezmoi source-path`), never under `~/.claude`.

## Boundaries
- Never run, unless I ask in this conversation: `just upgrade`,
  `just upgrade-nu`, bootstrap scripts, `chezmoi apply`, `chezmoi re-add`,
  deploys, `oc apply`/`oc delete`/`oc rollout`, `git push`, `jj git push`.
- Do not commit unless asked.
- Clients: macOS (arm64), Ubuntu desktop and Windows 11 (amd64); nodes: headless
  Debian. Say when a command is OS-specific. On Windows your shell tool is not Nushell: use `nu -c '...'`
  and watch the quoting.

## Sandbox
- You run inside a kernel sandbox (nono). A denial (file, network, socket) is
  expected: report it and never work around it.
- The Nushell MCP tool (`mcp__nushell__evaluate`) runs inside the same sandbox,
  so it is as confined as Bash.
