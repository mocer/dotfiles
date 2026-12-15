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

# Local Git config keys that run a program (hooks path, filters, aliases, ...)
# or change what Git looks at (work tree, sparse checkout, included files).
const AGENT_AUDIT_GIT_KEYS = '^(core\.(hookspath|fsmonitor|sshcommand|pager|editor|worktree|sparsecheckout)|include\..+|includeif\..+|alias\..+|filter\..+|diff\..+\.textconv|credential\..+|url\..+)$'

# Keys that make the answer of Git about the dotfiles source untrustworthy: a
# filter (status would run it), an include (it can bring a filter), another work
# tree or a sparse checkout (status would look elsewhere).
const AGENT_AUDIT_SOURCE_KEYS = '^(core\.(worktree|sparsecheckout)|include\..+|includeif\..+|filter\..+)$'

# chezmoi template functions that run a program (the secret managers, `output`).
# `chezmoi verify` and `chezmoi status` render the templates, so a source that
# calls one would run it with your privileges. Matched inside an action only
# (the pattern spells its two opening braces as classes: a literal pair would open a template action here).
const CHEZMOI_EXEC_ACTION = '[{][{][^}]*\b(output|secret|secretJSON|onepassword\w*|bitwarden\w*|keepassxc\w*|gopass\w*|pass|passFields|passRaw|passhole\w*|lastpass\w*|lpass\w*|vault|keeper\w*|dashlane\w*|doppler\w*|ejson\w*|rbw\w*|protonPass\w*|awsSecretsManager\w*|azureKeyVault\w*|ioreg)\b'
const CHEZMOI_COMMENT = '(?s)[{][{]-?\s*/\*.*?\*/\s*-?[}][}]'

# Directory of the reviewed baselines. The nono profiles grant no write access to
# it or to any parent (checked with `nono why --self`): `~/.local/bin` and
# `~/.local/state/mise` are read-only, `~/.local` and `~/.local/state` are not
# granted. Do not add a grant for it, and do not move it under ~/.cache or ~/.claude,
# which the profiles make writable. ~/.cargo is read-only in the sandbox now (the
# agent has its own CARGO_HOME), but it is not a place for state either.
def audit-state-dir []: nothing -> string {
    $nu.home-dir | path join ".local" "state" "agent-audit"
}

# One marker per repository, named after the hash of its canonical path.
def audit-marker-path [source: string]: nothing -> string {
    audit-state-dir | path join $"($source | hash sha256).json"
}

# Git on the dotfiles source, with what a writable .git could use to lie or to run
# code switched off: no replace refs (they rewrite history for Git), no fsmonitor,
# no sparse checkout, no optional lock, and the work tree is the source itself
# whatever core.worktree says.
def --wrapped source-git [source: string, ...args: string] {
    ^git -C $source --work-tree $source --no-replace-objects --no-optional-locks -c core.fsmonitor=false -c core.sparseCheckout=false ...$args
}

# What makes the dotfiles source not what a reviewer saw at HEAD, as {kind, item}
# rows: local config that fools or runs Git, and every difference between the work
# tree and HEAD, untracked and ignored files included (chezmoi reads them all).
# The work tree is compared with a throw-away index built from HEAD: the real one
# can hide a change (assume-unchanged, skip-worktree, a restored mtime and size).
# Reads only: it never runs what it lists (no filter, no fsmonitor).
def source-problems [source: string]: nothing -> table<kind: string, item: string> {
    mut rows = []
    let config = (source-git $source config --local --list -z | split row (char nul) | where {|r| $r | is-not-empty })
    let keys = ($config | each {|r| {key: ($r | lines | first), entry: ($r | str replace --all "\n" "=")} })
    let untrusted = ($keys | where {|k| $k.key =~ $AGENT_AUDIT_SOURCE_KEYS })
    for k in $untrusted { $rows = ($rows | append {kind: "dotfiles-config", item: $k.entry}) }

    # A filter runs on status, an include may bring one: the tree is not read.
    if ($untrusted | where {|k| $k.key =~ '^(filter\.|include)' } | is-not-empty) {
        return ($rows | append {kind: "skipped", item: $"dotfiles not checked: ($source) defines a filter or an include"})
    }

    let scratch = (mktemp --directory)
    let index = ($scratch | path join "index")
    let read = (with-env {GIT_INDEX_FILE: $index} { do { source-git $source read-tree HEAD } | complete })
    if $read.exit_code != 0 {
        rm --recursive --force $scratch
        return ($rows | append {kind: "skipped", item: $"dotfiles not checked: cannot read HEAD of ($source)"})
    }
    let status = (
        with-env {GIT_INDEX_FILE: $index} {
            source-git $source status --porcelain=v1 -z --untracked-files=all --ignored=matching
        }
        | split row (char nul)
        | where {|e| ($e | str length) > 3 }
        # .DS_Store is Finder noise that chezmoi ignores.
        | where {|e| ($e | str substring 3.. | path basename) != ".DS_Store" }
    )
    rm --recursive --force $scratch
    for e in $status { $rows = ($rows | append {kind: "dotfiles", item: $e}) }
    $rows
}

# The reviewed baseline of a source: {state, commit, detail}. state is "missing"
# (never marked), "invalid" (detail says why) or "valid" (commit is an ancestor of
# HEAD or HEAD itself, in this repository). History that was rewritten is not
# trusted: a rebased, amended or unrelated HEAD makes the baseline invalid.
def reviewed-baseline [source: string]: nothing -> record<state: string, commit: string, detail: string> {
    let marker = (audit-marker-path $source)
    let invalid = {|why| {state: "invalid", commit: "", detail: $"($marker): ($why)"} }
    if not ($marker | path exists) { return {state: "missing", commit: "", detail: ""} }
    if ($marker | path type) != "file" { return (do $invalid "not a regular file") }

    let data = (try { open --raw $marker | from json } catch { null })
    if ($data | describe) !~ '^record' { return (do $invalid "not a JSON object") }
    let commit = ($data.commit? | default "")
    if ($commit | describe) != "string" or $commit !~ '^[0-9a-f]{40}([0-9a-f]{24})?$' {
        return (do $invalid "commit is not a full commit SHA")
    }
    if ($data.version? | default 0) != 1 { return (do $invalid "unknown format version") }
    if ($data.repo? | default "") != $source { return (do $invalid $"recorded for another repository \(($data.repo? | default '')\)") }

    let roots = (do { source-git $source rev-list --max-parents=0 HEAD } | complete)
    let recorded = ($data.roots? | default [])
    if $roots.exit_code != 0 or ($roots.stdout | lines | sort) != ($recorded | sort) {
        return (do $invalid "root commits differ: another repository at the same path")
    }
    if (do { source-git $source cat-file -e $"($commit)^{commit}" } | complete | get exit_code) != 0 {
        return (do $invalid $"commit ($commit) is not in the repository \(deleted, or history rewritten\)")
    }
    if (do { source-git $source merge-base --is-ancestor $commit HEAD } | complete | get exit_code) != 0 {
        return (do $invalid $"commit ($commit | str substring 0..<10) is not an ancestor of HEAD \(rebase, amend, reset or another branch\): review, then mark again")
    }
    {state: "valid", commit: $commit, detail: ($data.marked_at? | default "")}
}

# Files of the source whose templates call a function that runs a program, after
# the comments are removed. Not a boundary (the reviewed source is): a tripwire for
# the day a template starts to run something, which makes `chezmoi verify` unsafe.
def chezmoi-exec-templates [source: string]: nothing -> list<string> {
    source-git $source ls-files -z
    | split row (char nul)
    | where {|f| $f | is-not-empty }
    # Only what chezmoi renders: other files are copied as they are (a test may
    # contain template text in a string).
    | where {|f| $f =~ '(^|/)[^/]*\.tmpl$|^\.chezmoitemplates/|^\.chezmoiignore$|^\.chezmoiexternal\.' }
    | where {|f|
        let text = (try { open --raw ($source | path join $f) | decode utf-8 } catch { "" })
        ($text | str replace --all --regex $CHEZMOI_COMMENT "") =~ $CHEZMOI_EXEC_ACTION
    }
}

# Checks `--mark-reviewed` makes before it records anything; the marker is for a
# commit, so the tree must be exactly that commit. Returns what is recorded.
def audit-mark-prepare [source: string]: nothing -> record<commit: string, roots: list<string>, subject: string> {
    if (do { source-git $source symbolic-ref --quiet HEAD } | complete | get exit_code) != 0 {
        error make {msg: "agent-audit: HEAD is detached: check out the branch you reviewed, then mark it"}
    }
    let problems = (source-problems $source)
    if ($problems | is-not-empty) {
        let list = ($problems | each {|p| $"  ($p.kind): ($p.item)" } | str join (char nl))
        error make {msg: $"agent-audit: the dotfiles are not exactly HEAD, nothing marked. Commit or discard first:\n($list)"}
    }
    let exec = (chezmoi-exec-templates $source)
    if ($exec | is-not-empty) {
        error make {msg: $"agent-audit: templates call functions that run programs, review them by hand and see the README before marking: ($exec | str join ', ')"}
    }
    {
        commit: (source-git $source rev-parse --verify 'HEAD^{commit}' | str trim)
        roots: (source-git $source rev-list --max-parents=0 HEAD | lines | sort)
        subject: (source-git $source log -1 "--format=%h %an %s" | str trim)
    }
}

# Write the marker: a temporary file in the same directory, then a rename, so a
# reader sees the old marker or the new one, never half of one. Never follows a
# link: the directory and the marker must not be symbolic links.
def audit-mark-write [source: string, mark: record<commit: string, roots: list<string>>]: nothing -> string {
    let dir = (audit-state-dir)
    if ($dir | path exists) and ($dir | path type) != "dir" {
        error make {msg: $"agent-audit: ($dir) is not a directory \(or is a link\), nothing marked"}
    }
    mkdir $dir
    if $nu.os-info.name != "windows" { ^chmod 700 $dir }
    let marker = (audit-marker-path $source)
    if ($marker | path exists) and ($marker | path type) != "file" {
        error make {msg: $"agent-audit: ($marker) is not a regular file, nothing marked"}
    }
    let tmp = $"($marker).tmp"
    {version: 1, repo: $source, roots: $mark.roots, commit: $mark.commit, marked_at: (date now | format date "%+")}
    | to json
    | save --force $tmp
    mv --force $tmp $marker
    $marker
}

# --mark-reviewed: a human records HEAD of the dotfiles as reviewed. It is not
# agent-safe on purpose: refused inside a sandbox (the variable of nono, or a home
# directory that cannot be listed), without a terminal, and for another repository.
def audit-mark-reviewed []: nothing -> record {
    if ($env.NONO_CAP_FILE? | is-not-empty) or (try { ls $nu.home-dir | ignore; false } catch { true }) {
        error make {msg: "agent-audit: --mark-reviewed is refused inside a sandbox: run it in your own terminal"}
    }
    if not (is-terminal --stdin) {
        error make {msg: "agent-audit: --mark-reviewed asks for a confirmation and needs a terminal"}
    }
    let top = (do { ^git rev-parse --show-toplevel } | complete)
    if $top.exit_code != 0 { error make {msg: "agent-audit: run it inside the dotfiles repository"} }
    let here = ($top.stdout | str trim | path expand)
    let source = (^chezmoi source-path | str trim | path expand)
    if $here != $source {
        error make {msg: $"agent-audit: ($here) is not the chezmoi source \(($source)\): run it in the dotfiles repository"}
    }

    let mark = (audit-mark-prepare $source)
    let previous = (reviewed-baseline $source)
    print -e $"Reviewed baseline now: ($previous.state)(if $previous.state == 'valid' { ' ' + $previous.commit })"
    if $previous.state == "valid" and $previous.commit != $mark.commit {
        print -e "Commits you are about to approve:"
        print -e (source-git $source log "--format=  %h %an %s" $"($previous.commit)..HEAD" | str trim --right)
    }
    print -e $"Mark ($mark.commit) as reviewed: ($mark.subject)"
    if (input "Did you review everything up to this commit? [y/N] " | str trim | str lowercase) not-in ["y" "yes"] {
        error make {msg: "agent-audit: nothing marked"}
    }
    let marker = (audit-mark-write $source $mark)
    print -e $"agent-audit: marked ($mark.commit)\n  ($marker)"
    {commit: $mark.commit, marker: $marker}
}

# After an agent session: list what would run code with your privileges later.
# Run it OUTSIDE the sandbox, inside the repository. Returns {kind, item}:
# Git hooks, local Git config keys, changed/untracked/ignored tool config files,
# and ~/.claude when it differs from chezmoi (the Claude profile may write there).
# Not agent-safe, so it is not in modules/agent-tools.nu.
# It never runs what it lists: `git status` gets core.fsmonitor=false and is
# skipped when the local config defines a filter (status runs clean filters).
#
# --mark-reviewed: after YOU reviewed the dotfiles, record their HEAD as the
# reviewed baseline (outside the sandbox, in a terminal, in the dotfiles
# repository, tree clean). Later runs list the commits after it, and compare
# ~/.claude only while HEAD is that baseline.
def agent-audit [--mark-reviewed]: nothing -> any {
    if $mark_reviewed { return (audit-mark-reviewed) }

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
    # templates, which can run commands: a source that is not exactly a reviewed
    # commit is listed and chezmoi is not run on it. The source is trusted when
    #   - its work tree is HEAD (source-problems: no filter, no fsmonitor), and
    #   - HEAD is the reviewed baseline (agent-audit --mark-reviewed), or, with no
    #     baseline ever marked, has nothing the upstream does not have.
    # A baseline that is set but invalid never falls back to the upstream.
    let source = (^chezmoi source-path | str trim | path expand)
    let problems = (source-problems $source)
    $rows = ($rows | append $problems)
    mut source_dirty = ($problems | is-not-empty)

    # Only without a filter or an include: the history is read, not the files.
    if ($problems | where kind == "skipped" | is-empty) {
        let baseline = (reviewed-baseline $source)
        # An agent can commit in the sandbox (test T4) but cannot push, so a clean
        # tree is not enough: commits after the baseline are reviewed too.
        let unreviewed = match $baseline.state {
            "valid" => {
                let after = (source-git $source log "--format=%h %an %s" $"($baseline.commit)..HEAD" | lines)
                $after | each {|c| {kind: "dotfiles-commit", item: $c} }
            }
            "invalid" => [{kind: "dotfiles-baseline", item: $"reviewed baseline not trusted, ~/.claude skipped: ($baseline.detail)"}]
            _ => {
                # The upstream is only a fallback: an agent can move the remote-tracking
                # refs in .git, which a marker outside the repository does not allow.
                let upstream = (do { source-git $source rev-parse --abbrev-ref --symbolic-full-name '@{u}' } | complete)
                let unpushed = if $upstream.exit_code == 0 {
                    source-git $source log "--format=%h %an %s" '@{u}..HEAD' | lines
                } else {
                    ["no reviewed baseline and no upstream: agent commits cannot be told apart (review, then agent-audit --mark-reviewed)"]
                }
                $unpushed | each {|c| {kind: "dotfiles-commit", item: $c} }
            }
        }
        $rows = ($rows | append $unreviewed)
        if ($unreviewed | is-not-empty) { $source_dirty = true }
    } else {
        $source_dirty = true
    }

    # The Claude profile grants read-write on ~/.claude. Only files chezmoi
    # manages are compared, and only when rendering the source is safe. A clean,
    # reviewed source does not say ~/.claude equals it: that is what the
    # comparison is for (an unapplied commit shows up too).
    let claude = ($nu.home-dir | path join ".claude")
    let exec = if $source_dirty { [] } else { chezmoi-exec-templates $source }
    if $source_dirty {
        $rows = ($rows | append {kind: "skipped", item: "~/.claude not compared: review the dotfiles changes first (chezmoi would render them)"})
    } else if ($exec | is-not-empty) {
        $rows = ($rows | append {kind: "skipped", item: $"~/.claude not compared: templates call functions that run programs \(($exec | str join ', ')\)"})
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
