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

# Every deployment target of the mcp.nu template, and the one OS where a client manages it.
const MCP_TARGETS = [
    {path: ".config/nushell/mcp.nu", os: "linux"}
    {path: "AppData/Roaming/nushell/mcp.nu", os: "windows"}
    {path: "Library/Application Support/nushell/mcp.nu", os: "darwin"}
]

def main []: nothing -> nothing {
    mut failures = []

    # The list above must be every mcp.nu target in the source tree (a new one needs a rule).
    let found = (do { cd $SOURCE; glob "**/mcp.nu.tmpl" --exclude ["**/.git/**"] } | each {|f| $f | path relative-to $SOURCE | str replace --all '\' '/' | target-name } | sort)
    if $found != ($MCP_TARGETS | get path | sort) { $failures = ($failures | append $"mcp.nu targets in the source: ($found), the test knows ($MCP_TARGETS | get path)") }

    for os in ["windows" "darwin" "linux"] {
        # Deployment scope: the AppData tree (mcp.nu included) is a target on Windows only.
        let ignored = (render-ignore $os "client" | lines | where {|l| $l == "AppData" } | is-not-empty)
        if $ignored == ($os == "windows") { $failures = ($failures | append $"($os): AppData is (if $ignored { 'ignored' } else { 'managed' }), so AppData/Roaming/nushell/mcp.nu has the wrong scope") }

        # A client manages exactly the target of its own OS; a node (a headless machine with no agent) none.
        for role in ["client" "node"] {
            let rules = (render-ignore $os $role)
            let managed = ($MCP_TARGETS | get path | where {|t| not (is-ignored $rules $t) })
            let want = if $role == "client" { $MCP_TARGETS | where os == $os | get path } else { [] }
            if $managed != $want { $failures = ($failures | append $"($os), role ($role): mcp.nu targets not ignored: ($managed), expected ($want)") }
        }
        for setting in [null false true] {
            let label = $"($os), nushell_mcp = ($setting | default 'unset')"
            let on = if $setting == null { $os != "windows" } else { $setting }
            let settings = (render $os $setting "zed/settings.json" | strip-comments | from json)
            let server = ($settings | get -o context_servers.nushell)
            let tools = ($settings | get -o agent.tool_permissions.tools | default {})
            let args = ($server | get -o args | default [])
            let text = ($server | to json --raw)

            # The agent terminal's mise data directory (Windows only): the real one, built from the
            # home directory. render redirects LOCALAPPDATA like Zed's sandbox does, so a value
            # derived from it would contain Packages.
            let terminal_mise = ($settings | get -o terminal.env.MISE_DATA_DIR)
            if $os == "windows" {
                if $terminal_mise == null { $failures = ($failures | append $"($label): terminal.env.MISE_DATA_DIR missing") } else {
                    if not ($terminal_mise | str replace --all '\' '/' | str ends-with "AppData/Local/mise") { $failures = ($failures | append $"($label): terminal.env.MISE_DATA_DIR: ($terminal_mise)") }
                    if $terminal_mise =~ 'Packages' { $failures = ($failures | append $"($label): terminal.env.MISE_DATA_DIR comes from the sandbox: ($terminal_mise)") }
                    if $server != null and $terminal_mise != ($server | get -o env.MISE_DATA_DIR) { $failures = ($failures | append $"($label): terminal.env.MISE_DATA_DIR ($terminal_mise) differs from the MCP entry's") }
                }
            } else if ($settings | get -o terminal.env) != null {
                $failures = ($failures | append $"($label): terminal.env must be Windows only")
            }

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
    print -e "test-mcp-render: ok (3 OS x 3 settings, AppData scope, mcp.nu targets x 2 roles, terminal MISE_DATA_DIR)"
}

# Render a named template with .chezmoi.os replaced. The real machine data supplies
# the rest (profile poste and the Bedrock ARNs are needed for the Zed settings).
def render [os: string, setting: any, name: string]: nothing -> string {
    # "unset" must really be unset: a machine that has nushell_mcp in its own data would otherwise leak it in.
    let unset = if $setting == null { '{{ $_ := unset $d "nushell_mcp" }}' } else { "" }
    let wrapper = $'{{ $d := deepCopy . }}($unset){{ $_ := set $d.chezmoi "os" "($os)" }}{{ template "($name)" $d }}'
    let override = if $setting == null { [] } else { [--override-data ({nushell_mcp: $setting} | to json --raw)] }
    # LOCALAPPDATA is what Zed's sandbox redirects into an AppContainer profile directory.
    let sandboxed = 'C:\Users\sandbox\AppData\Local\Packages\sandbox.0000\AC'
    let r = (with-env {LOCALAPPDATA: $sandboxed} { $wrapper | ^chezmoi execute-template --source $SOURCE ...$override | complete })
    if $r.exit_code != 0 { error make {msg: $"test-mcp-render: chezmoi failed for ($name) ($os): ($r.stderr)"} }
    $r.stdout
}

# Render .chezmoiignore with .chezmoi.os replaced: the file is a template, and the
# `with` makes its own references to `.` see the overridden data. The role is not a data
# override: the validation behind `includeTemplate "role"` rejects role node outside
# Linux (and with the poste profile), so the `$role :=` line is replaced by a constant.
# Everything that reads `$role` afterwards is the real file.
def render-ignore [os: string, role: string]: nothing -> string {
    let line = '{{- $role := includeTemplate "role" . -}}'
    let source = (open --raw ($SOURCE | path join ".chezmoiignore"))
    if not ($source | str contains $line) { error make {msg: "test-mcp-render: the $role line of .chezmoiignore changed"} }
    let body = ($source | str replace $line $'{{- $role := "($role)" -}}')
    let wrapper = $'{{ $d := deepCopy . }}{{ $_ := set $d.chezmoi "os" "($os)" }}{{ with $d }}($body){{ end }}'
    let r = ($wrapper | ^chezmoi execute-template --source $SOURCE | complete)
    if $r.exit_code != 0 { error make {msg: $"test-mcp-render: chezmoi failed for .chezmoiignore ($os) ($role): ($r.stderr)"} }
    $r.stdout
}

# Whether a target path is ignored: a rule that is the path itself or one of its parent
# directories (the only kind of rule that concerns these targets).
def is-ignored [rules: string, path: string]: nothing -> bool {
    $rules | lines | where {|l| $l != "" and not ($l starts-with "#") }
    | any {|rule| $path == $rule or ($path | str starts-with $"($rule)/") }
}

# The target path of a source file: `dot_` becomes `.` and `.tmpl` goes.
def target-name []: string -> string {
    $in | str replace --regex '\.tmpl$' '' | split row "/" | each {|c| $c | str replace --regex '^dot_' '.' } | str join "/"
}

# The Zed settings are JSON with comments and trailing commas; keep it simple: drop
# whole-line comments and the commas before a closing brace or bracket.
def strip-comments []: string -> string {
    $in | lines | where {|l| not ($l | str trim | str starts-with "//") } | str join (char nl)
    | str replace --all --regex ',(\s*[}\]])' '$1'
}
