# Agent-safe commands, shared by the interactive shell and `nu --mcp` (mcp.nu).
# Managed by chezmoi: edit .chezmoitemplates/nushell/modules/agent-tools.nu.
#
# Rule: only non-interactive, non-destructive commands that return data.
# No TUI, no `def --env`, nothing that changes machine state. Messages go to
# stderr (`print -e`): stdout is the MCP channel. Personal interactive commands
# (system_upgrade, repo, sk*) stay in autoload/functions.nu.
#
# Load it explicitly when the config is not (agents, `nu -c`):
#   nu -c 'use <nushell-config-dir>/modules/agent-tools.nu *; repo-dump'

# True when the file looks binary: a NUL byte in the first 8 KiB (same heuristic as Git).
def is-binary [file: path]: nothing -> bool {
    (open --raw $file | into binary | first 8192 | bytes index-of 0x[00]) != -1
}

# Dump the textual files of the current repository into one file in the temp
# directory. Prints the location on stderr and returns the path.
export def repo-dump []: nothing -> path {
    let stamp = (date now | format date "%Y%m%d-%H%M%S")
    let out = ($nu.temp-dir | path join $"($env.PWD | path basename)-($stamp).txt")
    let excludes = [
        ".git" ".jj" "node_modules" "target" "dist" "build"
        ".direnv" ".mise" ".cache" ".next" "coverage"
    ]

    let tree = if (which eza | is-not-empty) {
        ^eza --tree --git-ignore --level=5 | complete | get stdout
    } else {
        glob "**/*" --depth 5 | path relative-to $env.PWD | str join "\n"
    }

    let files = (
        ^fd --type file --hidden ...($excludes | each {|e| ["--exclude" $e] } | flatten) .
        | lines
        | where {|f| not (is-binary $f) }
    )

    let sections = ($files | each {|f|
        let body = if (which bat | is-not-empty) {
            ^bat --plain --color=never --paging=never $f
        } else {
            open --raw $f | decode utf-8
        }
        $"\n\n===== FILE: ($f) =====\n($body)\n===== END FILE: ($f) ====="
    })

    [
        "===== REPOSITORY =====" $env.PWD ""
        "===== TREE =====" $tree ""
        "===== FILES =====" ...$sections
    ] | str join "\n" | save -f $out

    print -e $"Dump done: ($out)"
    $out
}
