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
# Windows has no nono and no launcher: the server is started directly, the way the
# Zed entry starts it, and the check also covers tool discovery, a failing call, a
# call promoted to a background job and its result, and the exit of the server when
# its stdin closes (see check-windows).

const SOURCE = path self | path dirname | path dirname

def main [
    --source   # Windows: always render mcp.nu and the module from this source tree, ignoring deployed files
    --deployed # Windows: always use the deployed mcp.nu and module (what Zed runs); fail if missing
]: nothing -> nothing {
    if $source and $deployed { error make {msg: "check-mcp: --source and --deployed are mutually exclusive"} }
    if $nu.os-info.name == "windows" {
        check-windows (if $source { "source" } else if $deployed { "deployed" } else { "auto" })
        return
    }
    if $source or $deployed {
        error make {msg: "check-mcp: --source and --deployed apply to Windows only; on macOS and Linux the check always uses the deployed files"}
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

# Windows: no nono, no launcher. `mode` is what the files come from:
#   deployed  the deployed mcp.nu and module (what Zed runs); fails when missing
#   source    both rendered from this source tree into a temporary directory, ignoring
#             deployed files (validates source changes, nothing needs to be applied)
#   auto      deployed when both exist, otherwise source
# Always a unique empty --config-home / XDG_DATA_HOME, so the check never touches a
# running Zed server and the leftover-process test below can recognize its own server
# by that path. The temporary directory is removed on every exit path.
def check-windows [mode: string]: nothing -> nothing {
    let nu_bin = ($nu.home-dir | path join ".local" "bin" "nu.exe")
    if not ($nu_bin | path exists) { error make {msg: $"check-mcp: ($nu_bin) not found \(chezmoi apply\)"} }
    let mise_home = ($nu.home-dir | path join "AppData" "Local" "mise")
    let deployed = ($nu.default-config-dir | path join "mcp.nu")
    let deployed_modules = ($nu.default-config-dir | path join "modules" "agent-tools.nu")
    let have_deployed = ($deployed | path exists) and ($deployed_modules | path exists)
    if $mode == "deployed" and not $have_deployed {
        error make {msg: $"check-mcp: --deployed needs ($deployed) and ($deployed_modules) \(chezmoi apply\)"}
    }
    let use_deployed = $mode == "deployed" or ($mode == "auto" and $have_deployed)

    let work = ($env.TEMP | path join $"check-mcp-(random chars --length 8)")
    let mcp_home = ($work | path join "home")
    mkdir $work

    # Nushell has no `finally`: catch, clean up, then raise the same error again.
    let outcome = try {
        windows-checks $nu_bin $mise_home $work $mcp_home $use_deployed $mode $deployed $deployed_modules
    } catch {|e|
        cleanup-work $work $mcp_home
        error make $e.raw
    }
    cleanup-work $work $mcp_home

    if ($outcome.problems | is-not-empty) {
        $outcome.problems | each {|p| print -e $"check-mcp: ($p)" } | ignore
        exit 1
    }
    print -e $outcome.summary
}

# Kill any server still running with this check's --config-home, then remove the
# directory (a process holding files in it would make the removal fail).
def cleanup-work [work: string, mcp_home: string]: nothing -> nothing {
    ps -l | where {|p| ($p.command | default "") | str contains $mcp_home } | each {|p| kill --force $p.pid } | ignore
    rm -rf $work
}

def windows-checks [nu_bin: string, mise_home: string, work: string, mcp_home: string, use_deployed: bool, mode: string, deployed: string, deployed_modules: string]: nothing -> record {
    let source = if $use_deployed {
        {mcp: $deployed, modules: $deployed_modules, from: "deployed"}
    } else {
        mkdir ($work | path join "modules")
        for pair in [["nushell/mcp.nu" "mcp.nu"] ["nushell/modules/agent-tools.nu" "modules/agent-tools.nu"]] {
            let r = ($'{{ template "($pair.0)" . }}' | ^chezmoi execute-template --source $SOURCE | complete)
            if $r.exit_code != 0 { error make {msg: $"check-mcp: cannot render ($pair.0): ($r.stderr)"} }
            $r.stdout | save --raw --force ($work | path join $pair.1)
        }
        {mcp: ($work | path join "mcp.nu"), modules: ($work | path join "modules" "agent-tools.nu"), from: "rendered from the source (not applied)"}
    }

    # What mcp.nu must give: the std library plus `path add` plus the agent-tools module.
    let expected = (
        ^$nu_bin --no-config-file -c $"use std/util \"path add\"; use '($source.modules)' *; scope commands | where type == custom | get name | sort | to json"
        | from json
    )

    let ev = {|id: int, code: string| {jsonrpc: "2.0", id: $id, method: "tools/call", params: {name: "evaluate", arguments: {input: $code}}} }
    let requests = [
        {jsonrpc: "2.0", id: 1, method: "initialize", params: {protocolVersion: "2024-11-05", capabilities: {}, clientInfo: {name: "check-mcp", version: "0"}}}
        {jsonrpc: "2.0", method: "notifications/initialized"}
        {jsonrpc: "2.0", id: 2, method: "tools/list"}
        (do $ev 3 "scope commands | where type == custom | get name | sort | to json")
        (do $ev 4 "do { ^just --version } | complete | get exit_code | to json")
        (do $ev 5 "error make {msg: 'check-mcp-boom'}")
        (do $ev 6 "$env.NU_MCP_PROMOTE_AFTER = 1sec; 'ok'")
        (do $ev 7 "sleep 3sec; 'check-mcp-bg-result'")
        (do $ev 8 "$env.NU_MCP_PROMOTE_AFTER = 30sec; 'ok'")
        (do $ev 9 "job recv --timeout 20sec")
        {jsonrpc: "2.0", id: 10, method: "tools/call", params: {name: "list_commands", arguments: {}}}
        {jsonrpc: "2.0", id: 11, method: "tools/call", params: {name: "command_help", arguments: {name: "path add"}}}
    ] | each {|r| $r | to json --raw }

    # stdin is fed slowly and stays open while the background job runs; closing it is
    # what Zed does to stop a stdio server, and the server must exit by itself.
    let started = (date now)
    let run = (
        ($requests | each {|l| {line: $l, wait: 300ms} } | append {line: "", wait: 7sec})
        | each {|s| sleep $s.wait; $s.line }
        | to text
        | with-env {XDG_DATA_HOME: $mcp_home, MISE_DATA_DIR: $mise_home} {
            ^$nu_bin --config $source.mcp --config-home $mcp_home --mcp
        }
        | complete
    )
    let elapsed = ((date now) - $started)

    let replies = (
        $run.stdout | lines
        | where {|l| $l | str starts-with "{" }
        | each {|l| try { $l | from json } catch { null } }
        | where {|r| $r != null }
    )
    let reply = {|id| $replies | where {|r| ($r | get -o id) == $id } | get -o 0 }
    let text = {|id| do $reply $id | get -o result.content.0.text | default "" }
    let failed = {|id| do $reply $id | get -o result.isError | default false }

    mut problems = []
    if (do $reply 1) == null { $problems = ($problems | append $"no initialize answer \(exit ($run.exit_code)\): ($run.stderr | lines | last 3 | str join ' / ')") }
    let tools = (do $reply 2 | get -o result.tools.name | default [])
    for t in ["evaluate" "list_commands" "command_help"] {
        if $t not-in $tools { $problems = ($problems | append $"tool ($t) not exposed \(tools/list: ($tools | str join ', ')\)") }
    }

    let actual = (try { do $text 3 | from nuon | get output | from json } catch { [] })
    let extra = ($actual | where {|c| $c not-in $expected })
    let missing = ($expected | where {|c| $c not-in $actual })
    if ($extra | is-not-empty) { $problems = ($problems | append $"unexpected commands in the server (autoload leaked): ($extra | str join ', ')") }
    if ($missing | is-not-empty) { $problems = ($problems | append $"missing commands: ($missing | str join ', ')") }

    let shim_exit = (try { do $text 4 | from nuon | get output | from json } catch { null })
    if $shim_exit != 0 { $problems = ($problems | append $"`just --version` failed inside the server \(exit ($shim_exit | default 'no answer')\): mise shims do not resolve") }

    if not (do $failed 5) or not ((do $text 5) =~ 'check-mcp-boom') { $problems = ($problems | append $"an error in evaluate is not reported as an error with its message: (do $reply 5 | to json --raw | str substring 0..300)") }
    if not ((do $text 7) =~ 'promoted to background job') { $problems = ($problems | append $"a call over NU_MCP_PROMOTE_AFTER was not promoted to a background job: (do $text 7 | str substring 0..200)") }
    if not ((do $text 9) =~ 'check-mcp-bg-result') { $problems = ($problems | append $"the background job result did not come back through `job recv`: (do $text 9 | str substring 0..200)") }
    if (do $failed 10) or ((do $text 10) !~ 'path add') { $problems = ($problems | append "list_commands did not list `path add`") }
    if (do $failed 11) or ((do $text 11) !~ 'path add') { $problems = ($problems | append "command_help did not answer for `path add`") }

    # Anything on stderr that is not a log line is output of a loaded autoload file.
    let noise = ($run.stderr | lines | where {|l| ($l | is-not-empty) and not ($l =~ '\s(INFO|DEBUG|WARN|ERROR|TRACE)\s') and not ($l =~ '^\s') and not ($l =~ '^Environment config file created at: ') and not ($l =~ '^(server|ProtocolVersion|capabilities|extensions|Implementation|website_url|quit_reason)') })
    if ($noise | is-not-empty) { $problems = ($problems | append $"unexpected stderr: ($noise | first 3 | str join ' | ')") }

    # The server must have exited on its own when stdin closed: exit 0 and no process
    # of this check left (it is recognized by its unique --config-home).
    if $run.exit_code != 0 { $problems = ($problems | append $"the server exited with ($run.exit_code) after stdin closed") }
    sleep 500ms
    let left = (ps -l | where {|p| ($p.command | default "") | str contains $mcp_home })
    if ($left | is-not-empty) {
        $problems = ($problems | append $"server process left after stdin closed: ($left | get pid | str join ', ')")
        $left | each {|p| kill --force $p.pid } | ignore
    }

    {
        problems: $problems
        summary: $"check-mcp: ok on Windows \(mode: ($mode), ($source.from)\): ($actual | length) agent-safe commands, tools listed, error and background job round trip, clean exit after ($elapsed | format duration sec)"
    }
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
