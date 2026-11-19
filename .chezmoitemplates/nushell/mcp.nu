{{- $win := eq .chezmoi.os "windows" -}}
{{- $shims := ternary (joinPath (env "LOCALAPPDATA") "mise" "shims") (joinPath .chezmoi.homeDir ".local" "share" "mise" "shims") $win -}}
# Minimal configuration for `nu --mcp` (agent MCP server in Zed), off by default (nushell_mcp).
# Managed by chezmoi: edit .chezmoitemplates/nushell/mcp.nu in the dotfiles repository.
# Must never print: stdout is the MCP channel. It does not load config.nu: no
# aliases, no interactive commands, only the agent-safe module below.
use std/util "path add"

path add ...([
    {{ $shims | toJson }}
    ($nu.home-dir | path join ".local" "bin")
    ($nu.home-dir | path join ".cargo" "bin")
] | where {|d| $d | path exists })

$env.config.show_banner = false

use modules/agent-tools.nu *
