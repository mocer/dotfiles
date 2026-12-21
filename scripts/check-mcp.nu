# Entry point of `just check-mcp`: fail when the Nushell MCP server exposes more
# than the agent-safe module.
#
# `nu --mcp` loads the user and vendor autoload (interactive commands such as
# system_upgrade and agent-audit, shell hooks) even with --config, unlike `nu -c`,
# so the result of `-c` proves nothing: this speaks JSON-RPC to the real server,
# started the way the Zed settings start it (keep the arguments in step with
# .chezmoitemplates/zed/settings.json) and through the launcher, because mcp.nu
# refuses to start outside a nono sandbox. Run it from a repository under the
# repositories root (the launcher grants the working directory).
# macOS and Linux only: the server is never configured on Windows (no nono).

def main []: nothing -> nothing {
    if $nu.os-info.name == "windows" {
        print -e "check-mcp: skipped on Windows (no nono: the server is never configured there)"
        return
    }

    let nu_bin = ($nu.home-dir | path join ".local" "bin" "nu")
    let launcher = ($nu.home-dir | path join ".local" "bin" "agent-run.nu")
    let mcp = ($nu.default-config-dir | path join "mcp.nu")
    let modules = ($nu.default-config-dir | path join "modules" "agent-tools.nu")
    let mcp_home = ($nu.home-dir | path join ".cache" "agent-tmp" "nu-mcp")
    let mise_home = ($nu.home-dir | path join ".local" "share" "mise")
    for f in [$nu_bin $launcher $mcp $modules] {
        if not ($f | path exists) { error make {msg: $"check-mcp: ($f) not found (chezmoi apply)"} }
    }

    # What mcp.nu must give: the std library plus `path add` plus the agent-tools
    # module, loaded without any config (`-c` is right for THIS, not for the server).
    let expected = (
        ^$nu_bin --no-config-file -c $'use std/util "path add"; use "($modules)" *; scope commands | where type == custom | get name | sort | to json'
        | from json
    )

    let requests = [
        {jsonrpc: "2.0", id: 1, method: "initialize", params: {protocolVersion: "2024-11-05", capabilities: {}, clientInfo: {name: "check-mcp", version: "0"}}}
        {jsonrpc: "2.0", method: "notifications/initialized"}
        {jsonrpc: "2.0", id: 2, method: "tools/call", params: {name: "evaluate", arguments: {input: "scope commands | where type == custom | get name | sort | to json"}}}
        {jsonrpc: "2.0", id: 3, method: "tools/call", params: {name: "evaluate", arguments: {input: "do { ^just --version } | complete | get exit_code | to json"}}}
    ] | each {|r| $r | to json --raw } | str join (char nl)

    # Same environment as the Zed entry: XDG_DATA_HOME moves the vendor autoload,
    # and with it mise's data directory, hence MISE_DATA_DIR (else every shim fails).
    let run = (
        $"($requests)\n"
        | with-env {XDG_DATA_HOME: $mcp_home, MISE_DATA_DIR: $mise_home} {
            ^$nu_bin --no-config-file $launcher dev-tools $nu_bin --config $mcp --config-home $mcp_home --mcp
        }
        | complete
    )

    let replies = (
        $run.stdout | lines
        | where {|l| $l | str starts-with "{" }
        | each {|l| try { $l | from json } catch { null } }
    )
    let reply = ($replies | where {|r| ($r | default {} | get -o id) == 2 } | get -o 0)
    let shim_reply = ($replies | where {|r| ($r | default {} | get -o id) == 3 } | get -o 0)
    if $reply == null {
        error make {msg: $"check-mcp: no answer from the server \(exit ($run.exit_code)\): ($run.stderr | lines | last 3 | str join ' / ')"}
    }
    let text = ($reply | get -o result.content.0.text)
    if ($reply | get -o result.isError | default false) or $text == null {
        error make {msg: $"check-mcp: the server returned an error: ($reply | to json --raw | str substring 0..300)"}
    }
    # The tool answers with a NUON record; its `output` is the JSON list asked for.
    let actual = ($text | from nuon | get output | from json)

    # Anything on stderr that is not a log line is output of a loaded autoload file.
    # Outside a sandbox the launcher starts `nono run`, which prints its banner there
    # (inside one it execs directly and prints nothing).
    let noise = (
        strip-nono-banner ($run.stderr | lines)
        | where {|l| ($l | is-not-empty) and not ($l =~ '\s(INFO|DEBUG|WARN|ERROR|TRACE)\s') }
    )

    # A mise shim tool must run inside the server: the shims break when the data
    # directory moves without MISE_DATA_DIR (exit code of `just --version`).
    let shim_exit = (try { $shim_reply | get result.content.0.text | from nuon | get output | from json } catch { null })

    let extra = ($actual | where {|c| $c not-in $expected })
    let missing = ($expected | where {|c| $c not-in $actual })
    if ($extra | is-not-empty) or ($missing | is-not-empty) or ($noise | is-not-empty) or $shim_exit != 0 {
        if $shim_exit != 0 { print -e $"check-mcp: `just --version` failed inside the server \(exit ($shim_exit | default 'no answer')\): mise shims do not resolve" }
        if ($extra | is-not-empty) { print -e $"check-mcp: unexpected commands in the server: ($extra | str join ', ')" }
        if ($missing | is-not-empty) { print -e $"check-mcp: missing commands: ($missing | str join ', ')" }
        if ($noise | is-not-empty) { print -e $"check-mcp: unexpected stderr: ($noise | first 3 | str join ' | ')" }
        exit 1
    }
    print -e $"check-mcp: ok, the server exposes only the agent-safe commands \(($actual | length)\)"
}

# nono prints a banner on stderr when it starts the sandbox: from the "nono vX.Y.Z"
# line to "Applying sandbox...". Drop exactly that block and nothing else; when
# either end is missing the lines are returned untouched, so a changed banner fails
# the check instead of hiding output.
def strip-nono-banner [lines: list<string>]: nothing -> list<string> {
    let indexed = ($lines | enumerate)
    let start = ($indexed | where {|l| $l.item =~ '^\s*nono v\d' } | get -o 0.index)
    let end = ($indexed | where {|l| $l.item =~ '^\s*Applying sandbox\.\.\.\s*$' } | get -o 0.index)
    if $start == null or $end == null or $end < $start { return $lines }
    $indexed | where {|l| $l.index < $start or $l.index > $end } | get item
}
