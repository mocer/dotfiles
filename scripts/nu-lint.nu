# Write a Markdown report of `nu --ide-check` diagnostics. Entry point of `just nu-lint`.
#
# Without paths: scripts/*.nu, dot_local/bin/*.nu (the launchers) and the rendered
# Nushell configuration.
# With paths: those files, or the *.nu files inside those directories, so other
# repositories can be linted too.
#
# The report is generated and disposable. It never touches deprecations.md of the
# nushell-local skill: that list is curated by hand.
#
# Exit code 1 when at least one error-level diagnostic is found.
#
# Usage: nu scripts/nu-lint.nu [paths...] [--out <file>]

use nu-check.nu [ide-check render-config]

const SCRIPTS = path self | path dirname
# Deprecations were verified as not reported by --ide-check on this version only.
const VERIFIED = "0.117.0"

def main [...paths: path, --out: path] {
    let nu_exe = $nu.current-exe
    let version = (^$nu_exe --version | str trim)
    let stamp = (date now | format date "%Y%m%d-%H%M%S")
    let target = ($out | default ($nu.temp-dir | path join $"nu-lint-($stamp).md"))

    let tmp = ($nu.temp-dir | path join $"nu-lint-(random uuid)")
    mkdir $tmp
    # `name` is what the report shows, `file` what nu checks.
    let targets = try {
        if ($paths | is-empty) { default-targets $tmp } else { path-targets $paths }
    } catch {|err|
        rm -rf $tmp
        error make {msg: $err.msg}
    }

    let results = ($targets | each {|t|
        {name: $t.name, file: $t.file, diagnostics: (ide-check $nu_exe $t.file)}
    })
    let report = (render-report $results $version)
    rm -rf $tmp

    $report | save -f $target
    print -e $"Lint report: ($target)"

    let errors = ($results | get diagnostics | flatten | where severity == "Error" | length)
    if $errors > 0 {
        print $target
        exit 1
    }
    $target
}

# scripts/*.nu and dot_local/bin/*.nu of this repository and the rendered
# configuration files.
def default-targets [tmp: path]: nothing -> table {
    let scripts = (glob ($SCRIPTS | path join "*.nu") | each {|f| {name: $"scripts/($f | path basename)", file: $f} })
    let launchers = (glob ($SCRIPTS | path dirname | path join "dot_local" "bin" "*.nu") | each {|f| {name: $"dot_local/bin/($f | path basename)", file: $f} })
    let config = (render-config $nu.default-config-dir $tmp | each {|e| {name: $"config/($e.name)", file: $e.file} })
    $scripts | append $launchers | append $config
}

# Files, or the *.nu files below directories, given on the command line.
def path-targets [paths: list<path>]: nothing -> table {
    $paths | each {|p|
        if not ($p | path exists) { error make {msg: $"no such path: ($p)"} }
        if ($p | path type) == "dir" {
            glob ($p | path join "**" "*.nu") --exclude ["**/.git/**" "**/node_modules/**" "**/target/**"]
        } else { [$p] }
    } | flatten | uniq | each {|f| {name: $f, file: $f} }
}

def render-report [results: table, version: string]: nothing -> string {
    let deprecations = if $version ends-with $VERIFIED {
        $"not reported by `--ide-check` on ($VERIFIED): check them against deprecations.md of the nushell-local skill"
    } else {
        $"unknown: not verified on ($version) \(only on ($VERIFIED)\); check whether `--ide-check` reports deprecations"
    }

    let summary = ($results | each {|r|
        let errors = ($r.diagnostics | where severity == "Error" | length)
        let warnings = ($r.diagnostics | where severity == "Warning" | length)
        $"| `($r.name)` | ($errors) | ($warnings) |"
    })

    let sections = ($results | where {|r| $r.diagnostics | is-not-empty } | each {|r|
        let bytes = (open --raw $r.file | into binary)
        let lines = ($bytes | decode utf-8 | lines)
        let items = ($r.diagnostics | each {|d|
            let pos = (position $bytes $d.span.start)
            let source = ($lines | get -o ($pos.line - 1) | default "" | str trim)
            $"- **($d.severity)** ($pos.line):($pos.column): ($d.message)\n\n  ```nu\n  ($source)\n  ```"
        } | str join "\n")
        $"## `($r.name)`\n\n($items)"
    })

    [
        "# Nushell lint report"
        ""
        $"- Date: (date now | format date '%Y-%m-%d %H:%M:%S')"
        $"- Nushell: ($version)"
        $"- Deprecations: ($deprecations)"
        $"- Files: ($results | length)"
        ""
        "## Summary"
        ""
        "| File | Errors | Warnings |"
        "| ---- | ------ | -------- |"
        ...$summary
        ""
        ...($sections | each {|s| [$s ""] } | flatten)
    ] | str join "\n"
}

# Line and column (1-based) of a byte offset.
def position [bytes: binary, offset: int]: nothing -> record<line: int, column: int> {
    let before = ($bytes | first $offset | decode utf-8 | split row "\n")
    {line: ($before | length), column: (($before | last | str length --grapheme-clusters) + 1)}
}
