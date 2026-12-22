# Entry point of `just test-mcp-render`: render the Zed settings and mcp.nu templates
# for every OS and every `nushell_mcp` setting, and fail on any difference from what
# the Nushell MCP integration promises. Needs only chezmoi; writes nothing outside a
# temporary directory and never applies anything.
#
# The OS is switched inside a wrapper template (`set .chezmoi.os`), so one machine
# renders all three. Expected, per OS and `nushell_mcp` (unset / false / true):
#   macOS, Linux  on / off / on, through agent-run.nu and nono; macOS allows the three tools
#   Windows       off / off / on, Nushell directly, no nono; evaluate confirm, the others allow

const SOURCE = path self | path dirname | path dirname

def main []: nothing -> nothing {
    mut failures = []
    for os in ["windows" "darwin" "linux"] {
        # Deployment scope: the AppData tree (mcp.nu included) is a target on Windows only.
        let ignored = (render-ignore $os | lines | where {|l| $l == "AppData" } | is-not-empty)
        if $ignored == ($os == "windows") { $failures = ($failures | append $"($os): AppData is (if $ignored { 'ignored' } else { 'managed' }), so AppData/Roaming/nushell/mcp.nu has the wrong scope") }
        for setting in [null false true] {
            let label = $"($os), nushell_mcp = ($setting | default 'unset')"
            let on = if $setting == null { $os != "windows" } else { $setting }
            let settings = (render $os $setting "zed/settings.json" | strip-comments | from json)
            let server = ($settings | get -o context_servers.nushell)
            let tools = ($settings | get -o agent.tool_permissions.tools | default {})
            let args = ($server | get -o args | default [])
            let text = ($server | to json --raw)

            if $on != ($server != null) { $failures = ($failures | append $"($label): server entry presence is wrong") }
            if not $on {
                if ($tools | columns | where {|c| $c starts-with "mcp:nushell" } | is-not-empty) { $failures = ($failures | append $"($label): tool rules without a server") }
                continue
            }

            # Same on every OS: the isolation of the server.
            for flag in ["--config" "--config-home" "--mcp"] {
                if $flag not-in $args { $failures = ($failures | append $"($label): missing ($flag)") }
            }
            if ($server | get -o env.XDG_DATA_HOME | default "" | is-empty) { $failures = ($failures | append $"($label): XDG_DATA_HOME missing") }
            if ($server | get -o env.MISE_DATA_DIR | default "" | is-empty) { $failures = ($failures | append $"($label): MISE_DATA_DIR missing") }

            if $os == "windows" {
                if not ($server.command | str ends-with "nu.exe") { $failures = ($failures | append $"($label): command is not nu.exe: ($server.command)") }
                if ($args | first) != "--config" { $failures = ($failures | append $"($label): Nushell must be started directly, args: ($args)") }
                if ($text =~ '(?i)nono|agent-run|wsl|powershell|cmd\.exe') { $failures = ($failures | append $"($label): launcher or wrapper in the entry: ($text)") }
                if not ($server.env.MISE_DATA_DIR | str replace --all '\' '/' | str ends-with "AppData/Local/mise") { $failures = ($failures | append $"($label): MISE_DATA_DIR: ($server.env.MISE_DATA_DIR)") }
                let want = {"mcp:nushell:evaluate": "confirm", "mcp:nushell:list_commands": "allow", "mcp:nushell:command_help": "allow"}
                for t in ($want | columns) {
                    if ($tools | get -o $t | get -o default) != ($want | get $t) { $failures = ($failures | append $"($label): ($t) must be ($want | get $t)") }
                }
                if ($tools | columns | length) != 3 { $failures = ($failures | append $"($label): unexpected tool rules: ($tools | columns)") }
                if ($settings.agent.tool_permissions.default != "confirm") { $failures = ($failures | append $"($label): the global permission default changed") }

                let mcp = (render $os $setting "nushell/mcp.nu")
                if ($mcp =~ 'NONO_CAP_FILE|refusing to start') { $failures = ($failures | append $"($label): mcp.nu has the nono guard") }
                if not ($mcp =~ 'AppData\W+Local\W+mise\W+shims') { $failures = ($failures | append $"($label): mcp.nu lacks the Windows mise shims") }
                if not ($mcp =~ 'use modules/agent-tools.nu') { $failures = ($failures | append $"($label): mcp.nu does not load the shared module") }
            } else {
                if not ($args | any {|a| $a | str ends-with "agent-run.nu" }) { $failures = ($failures | append $"($label): launcher missing") }
                if "dev-tools" not-in $args { $failures = ($failures | append $"($label): nono profile dev-tools missing") }
                let tool_default = {|t| $tools | get -o $t | get -o default }
                if $os == "darwin" {
                    for t in ["evaluate" "list_commands" "command_help"] {
                        if (do $tool_default $"mcp:nushell:($t)") != "allow" { $failures = ($failures | append $"($label): ($t) must be allow") }
                    }
                } else if ($tools | is-not-empty) {
                    $failures = ($failures | append $"($label): Linux must have no tool rules: ($tools | columns)")
                }
                let mcp = (render $os $setting "nushell/mcp.nu")
                if not ($mcp =~ 'NONO_CAP_FILE') { $failures = ($failures | append $"($label): mcp.nu lost the nono guard") }
            }
        }
    }

    if ($failures | is-not-empty) {
        $failures | each {|f| print -e $"test-mcp-render: FAIL ($f)" }
        exit 1
    }
    print -e "test-mcp-render: ok (3 OS x 3 settings, AppData scope)"
}

# Render a named template with .chezmoi.os replaced. The real machine data supplies
# the rest (profile poste and the Bedrock ARNs are needed for the Zed settings).
def render [os: string, setting: any, name: string]: nothing -> string {
    let wrapper = $'{{ $d := deepCopy . }}{{ $_ := set $d.chezmoi "os" "($os)" }}{{ template "($name)" $d }}'
    let override = if $setting == null { [] } else { [--override-data ({nushell_mcp: $setting} | to json --raw)] }
    let r = ($wrapper | ^chezmoi execute-template --source $SOURCE ...$override | complete)
    if $r.exit_code != 0 { error make {msg: $"test-mcp-render: chezmoi failed for ($name) ($os): ($r.stderr)"} }
    $r.stdout
}

# Render .chezmoiignore with .chezmoi.os replaced: the file is a template, and the
# `with` makes its own references to `.` see the overridden data.
def render-ignore [os: string]: nothing -> string {
    let body = (open --raw ($SOURCE | path join ".chezmoiignore"))
    let wrapper = $'{{ $d := deepCopy . }}{{ $_ := set $d.chezmoi "os" "($os)" }}{{ with $d }}($body){{ end }}'
    let r = ($wrapper | ^chezmoi execute-template --source $SOURCE | complete)
    if $r.exit_code != 0 { error make {msg: $"test-mcp-render: chezmoi failed for .chezmoiignore ($os): ($r.stderr)"} }
    $r.stdout
}

# The Zed settings are JSON with comments and trailing commas; keep it simple: drop
# whole-line comments and the commas before a closing brace or bracket.
def strip-comments []: string -> string {
    $in | lines | where {|l| not ($l | str trim | str starts-with "//") } | str join (char nl)
    | str replace --all --regex ',(\s*[}\]])' '$1'
}
