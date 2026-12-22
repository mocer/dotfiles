{{- $windows := eq .chezmoi.os "windows" -}}
{{- /* The mise shims: ~/AppData/Local/mise on Windows, built from the home directory (never from LOCALAPPDATA, which Zed's sandbox redirects). */ -}}
{{- $shims := joinPath .chezmoi.homeDir ".local" "share" "mise" "shims" -}}
{{- if $windows -}}
{{-   $shims = joinPath .chezmoi.homeDir "AppData" "Local" "mise" "shims" -}}
{{- end -}}
# Minimal configuration for `nu --mcp` (agent MCP server in Zed), on by default on
# macOS and Linux, opt-in on Windows (.chezmoitemplates/nushell-mcp).
# Managed by chezmoi: edit .chezmoitemplates/nushell/mcp.nu in the dotfiles repository.
# Must never print: stdout is the MCP channel. `--config` replaces config.nu, but
# `nu --mcp` still loads the user autoload and the vendor autoload (unlike
# `nu -c`): the interactive commands (system_upgrade, agent-audit, ...) and the
# shell hooks would be exposed. The Zed entry therefore also passes --config-home
# and XDG_DATA_HOME, both an empty directory (agent-run.nu creates it on macOS and
# Linux; on Windows Nushell creates it), so this file and the agent-safe module
# below are all that loads (MISE_DATA_DIR keeps the mise shims resolving: mise
# derives its data directory from XDG_DATA_HOME too).
# `just check-mcp` fails when the server exposes anything else.
{{- if $windows }}
#
# Windows: there is no nono and no sandbox guard. The server runs with the user's
# privileges; Zed's `confirm` on `evaluate` is the only gate, and it is an
# authorization prompt, not a sandbox.
{{- else }}
#
# Sandbox guard (macOS, Linux): evaluate is allowed without a prompt in the agent
# settings, so this server must never run unsandboxed, whatever client starts it
# (Zed, Claude, a terminal). Same test as agent-run.nu: NONO_CAP_FILE is set AND
# the home directory is not listable (a variable alone can be set by anyone).
# Otherwise one line goes to stderr and the process exits: nothing on stdout.
if ($env.NONO_CAP_FILE? | is-empty) or (try { ls $nu.home-dir | ignore; true } catch { false }) {
    print -e "mcp.nu: refusing to start outside a nono sandbox (start it through agent-run.nu)"
    exit 1
}
{{- end }}

use std/util "path add"

path add ...([
    {{ $shims | toJson }}
    ($nu.home-dir | path join ".local" "bin")
    ($nu.home-dir | path join ".cargo" "bin")
] | where {|d| $d | path exists })

$env.config.show_banner = false

use modules/agent-tools.nu *
