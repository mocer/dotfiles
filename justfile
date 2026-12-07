# Recipes run through Nushell on every OS: same syntax on macOS, Linux, Windows.
# Multi-line logic lives in scripts/*.nu, not here.
set shell := ["nu", "-c"]
set windows-shell := ["nu", "-c"]

# Display the available dotfiles maintenance tasks.
default:
    @just --list

# Refresh the stable ~/.local/bin links used by native applications and Cargo.
refresh-links:
    nu scripts/refresh-links.nu

# Regenerate the Nushell vendor autoload files (mise, starship, zoxide, atuin, carapace).
nushell-init:
    nu scripts/nushell-init.nu

# Verify the main development environment prerequisites.
doctor:
    nu scripts/doctor.nu

# Fail when the Nushell MCP server exposes more than the agent-safe module (macOS, Linux; run in a repository under the repositories root).
check-mcp:
    nu scripts/check-mcp.nu

# Upgrade tools (Nushell is held), sync the bumped mise config back, refresh generated state.
upgrade:
    nu scripts/upgrade.nu

# Move Nushell to <version>; restores the previous version if any check fails.
upgrade-nu version:
    nu scripts/upgrade-nu.nu {{version}}

# Write a Markdown report of `nu --ide-check` diagnostics (scripts and rendered config, or the given paths).
nu-lint *paths:
    nu scripts/nu-lint.nu {{paths}}

# Regression tests of the agent launcher environment (sccache) and of agent-audit (reviewed baseline); temporary directories only (macOS, Linux).
test-agent:
    nu scripts/test-agent.nu
