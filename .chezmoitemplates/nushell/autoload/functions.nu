# Personal commands, ported from ~/.config/fish/functions.
# Managed by chezmoi: edit .chezmoitemplates/nushell/autoload/functions.nu.
#
# skim runs --preview commands through a shell: the preview strings below
# are valid in both sh and Nushell on purpose (no redirections, no `&&`).
#
# Fish completion files are no longer needed for these commands: argument
# types in the signatures (directory, string) give native completion.
#
# Agent-safe commands (repo-dump) live in modules/agent-tools.nu, so the agent
# can load them without this file; they are re-exported here for the shell.

use ../modules/agent-tools.nu *

# Pick a file with fd + skim. Returns "" when the selection is cancelled.
def sk-pick-file [root: directory] {
    try {
        ^fd --type f . $root
        | ^sk --prompt "Pick a file> " --preview "bat --color=always --style=numbers {}"
        | str trim
    } catch { "" }
}

# Fuzzy-find a file and open it in Helix (optional root directory).
def skh [root: directory = "."] {
    let file = (sk-pick-file $root)
    if ($file | is-not-empty) { ^hx $file }
}

# Fuzzy-find a file and open it in Zed (optional root directory).
def skz [root: directory = "."] {
    let file = (sk-pick-file $root)
    if ($file | is-not-empty) { ^zed $file }
}

# Fuzzy-open a file from the chezmoi source directory.
def skdc [] { skh (^chezmoi source-path | str trim) }

# Fuzzy-open a file from ~/.config.
def skcc [] { skh ("~/.config" | path expand) }

# Search file contents with ripgrep and open the selected match in Helix.
def skrg [pattern: string] {
    let pick = try {
        ^rg --line-number --no-heading --color=never $pattern
        | ^sk --prompt "Pick a match> " --delimiter ":" --preview "bat --color=always --style=numbers --highlight-line {2} {1}"
        | str trim
    } catch { "" }
    if ($pick | is-empty) { return }

    let parts = ($pick | split row ":")
    ^hx $"($parts.0):($parts.1)"
}

# Fuzzy-pick a repository managed by ghr and cd into it.
def --env repo [...query: string] {
    let selected = try {
        ^ghr list --path
        | ^sk --prompt "Pick a repo> " --query ($query | str join " ") --preview "eza --tree --level=2 --icons --color=always {}"
        | str trim
    } catch { "" }
    # Plain cd: zoxide's PWD hook still records the visit.
    if ($selected | is-not-empty) { cd $selected }
}

# Run the dotfiles upgrade workflow (the `upgrade` recipe of the dotfiles justfile).
def system_upgrade [] {
    for cmd in ["chezmoi" "just"] {
        if (which $cmd | is-empty) { error make {msg: $"($cmd) is not available in PATH."} }
    }

    let source_dir = (^chezmoi source-path | str trim)
    let justfile = ($source_dir | path join "justfile")
    if not ($justfile | path exists) {
        error make {msg: $"dotfiles justfile not found: ($justfile)"}
    }

    print "==> Running the dotfiles system upgrade workflow"
    ^just --justfile $justfile --working-directory $source_dir upgrade
    if $env.LAST_EXIT_CODE != 0 { error make {msg: "system upgrade failed."} }

    print "\nSystem upgrade completed successfully."
}

# Files an agent can leave in a repository that run code with your privileges
# later (outside the sandbox). Kept in one place: each entry is a name matched at
# any depth, so a crate inside the repository is covered too.
const AGENT_AUDIT_PATHS = [
    ".zed" ".vscode" ".envrc" "mise.toml" ".mise.toml" "mise.local.toml" ".mise"
    "justfile" ".justfile" ".cargo/config.toml" "build.rs" ".claude" "CLAUDE.md" "AGENTS.md" ".mcp.json"
]

# Local Git config keys that run a program (hooks path, filters, aliases, ...).
const AGENT_AUDIT_GIT_KEYS = '^(core\.(hookspath|fsmonitor|sshcommand|pager|editor)|alias\..+|filter\..+|diff\..+\.textconv|credential\..+|url\..+)$'

# After an agent session: list what would run code with your privileges later.
# Run it OUTSIDE the sandbox, inside the repository. Returns {kind, item}:
# Git hooks, local Git config keys, changed/untracked/ignored tool config files,
# and ~/.claude when it differs from chezmoi (the Claude profile may write there).
# Not agent-safe, so it is not in modules/agent-tools.nu.
# It never runs what it lists: `git status` gets core.fsmonitor=false and is
# skipped when the local config defines a filter (status runs clean filters).
def agent-audit []: nothing -> table<kind: string, item: string> {
    if (do { ^git rev-parse --is-inside-work-tree } | complete | get exit_code) != 0 {
        error make {msg: "agent-audit: run it inside a Git repository"}
    }
    mut rows = []

    # Hooks live in the common directory, also for a linked worktree.
    let hooks = (^git rev-parse --git-common-dir | str trim | path expand | path join "hooks")
    if ($hooks | path exists) {
        for hook in (ls --all $hooks | get name | where {|f| not ($f | str ends-with ".sample") }) {
            $rows = ($rows | append {kind: "git-hook", item: $hook})
        }
    }

    # `-z`: one "key\nvalue" record per entry. Reading the config runs nothing.
    let config = (^git config --local --list -z | split row (char nul) | where {|r| $r | is-not-empty })
    let keys = ($config | each {|r| {key: ($r | lines | first), entry: ($r | str replace --all "\n" "=")} })
    let risky = ($keys | where {|k| $k.key =~ $AGENT_AUDIT_GIT_KEYS })
    for k in $risky { $rows = ($rows | append {kind: "git-config", item: $k.entry}) }

    if ($risky | where {|k| ($k.key | str starts-with "filter.") } | is-not-empty) {
        $rows = ($rows | append {kind: "skipped", item: "git status not run: the local config defines a filter (it would run); check the tool files by hand"})
    } else {
        let specs = ($AGENT_AUDIT_PATHS | each {|p| [$":\(glob\)**/($p)" $":\(glob\)**/($p)/**"] } | flatten)
        let status = (
            ^git --no-optional-locks -c core.fsmonitor=false status --porcelain=v1 -z --untracked-files=all --ignored=matching -- ...$specs
            | split row (char nul)
            | where {|e| ($e | str length) > 3 }
        )
        for e in $status { $rows = ($rows | append {kind: "tool-file", item: $e}) }
    }

    # Dotfiles first. Everything in the source runs with your privileges after
    # the next chezmoi apply, and chezmoi verify/status below render its
    # templates, which can run commands: a modified source is listed and
    # chezmoi is not run on it. Same guards as above: no fsmonitor, no filters.
    let source = (^chezmoi source-path | str trim)
    mut source_dirty = false
    let source_filters = (do { ^git -C $source config --local --get-regexp '^filter\.' } | complete | get stdout | str trim)
    if ($source_filters | is-not-empty) {
        $rows = ($rows | append {kind: "skipped", item: $"dotfiles not checked: ($source) defines a filter"})
        $source_dirty = true
    } else {
        let changed = (
            ^git -C $source --no-optional-locks -c core.fsmonitor=false status --porcelain=v1 -z --untracked-files=all
            | split row (char nul)
            | where {|e| ($e | str length) > 3 }
        )
        for e in $changed { $rows = ($rows | append {kind: "dotfiles", item: $e}) }
        if ($changed | is-not-empty) { $source_dirty = true }

        # An agent can commit in the sandbox (test T4) but cannot push: a clean
        # tree is not enough, commits not yet on the upstream are reviewed too.
        let upstream = (do { ^git -C $source rev-parse --abbrev-ref --symbolic-full-name '@{u}' } | complete)
        let unpushed = if $upstream.exit_code == 0 {
            ^git -C $source log --format='%h %an %s' '@{u}..HEAD' | lines
        } else {
            ["no upstream for this branch: agent commits cannot be told apart"]
        }
        for c in $unpushed { $rows = ($rows | append {kind: "dotfiles-commit", item: $c}) }
        if ($unpushed | is-not-empty) { $source_dirty = true }
    }

    # The Claude profile grants read-write on ~/.claude. Only files chezmoi
    # manages are compared, and only when rendering the source is safe.
    let claude = ($nu.home-dir | path join ".claude")
    if $source_dirty {
        $rows = ($rows | append {kind: "skipped", item: "~/.claude not compared: review the dotfiles changes first (chezmoi would render them)"})
    } else if ($claude | path exists) and ((^chezmoi verify $claude | complete | get exit_code) != 0) {
        for line in (^chezmoi status $claude | lines | where {|l| $l | is-not-empty }) {
            $rows = ($rows | append {kind: "claude-config", item: $line})
        }
    }

    # ~/.claude.json is not managed by chezmoi, so the verify above misses it,
    # and dev-frontier can write it: list the MCP servers it would start.
    let claude_json = ($nu.home-dir | path join ".claude.json")
    if ($claude_json | path exists) {
        let state = (open $claude_json)
        let global = ($state.mcpServers? | default {} | columns | each {|n| $"global: ($n)" })
        let per_project = (
            $state.projects? | default {} | transpose path cfg
            | each {|p| $p.cfg.mcpServers? | default {} | columns | each {|n| $"($p.path): ($n)" } }
            | flatten
        )
        for s in ($global | append $per_project) { $rows = ($rows | append {kind: "claude-mcp", item: $s}) }
    }

    $rows
}
