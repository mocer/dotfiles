# Recipes run through Nushell on every OS: same syntax on macOS, Linux, Windows.
# Multi-line logic lives in scripts/*.nu, not here.
set shell := ["nu", "-c"]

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

# Fail when the Nushell MCP server exposes more than the agent-safe module (macOS, Linux: run in a repository under the repositories root; Windows: opt-in server, also tests errors, background jobs and exit).
check-mcp:
    nu scripts/check-mcp.nu

# Render the Zed settings and mcp.nu for every OS and nushell_mcp setting and check the MCP entry (needs only chezmoi).
test-mcp-render:
    nu scripts/test-mcp-render.nu

# Render .chezmoiignore and .chezmoiremove per OS and profile and check where agent-run.nu and agent-creds.nu are deployed (needs only chezmoi).
test-agent-scope:
    nu scripts/test-agent-scope.nu

# Upgrade tools (Nushell is held), sync the bumped mise config back, refresh generated state.
upgrade:
    nu scripts/upgrade.nu

# Move Nushell to <version>; restores the previous version if any check fails.
upgrade-nu version:
    nu scripts/upgrade-nu.nu {{ version }}

# Write a Markdown report of `nu --ide-check` diagnostics (scripts and rendered config, or the given paths).
nu-lint *paths:
    nu scripts/nu-lint.nu {{ paths }}

# Remove the temporary files nono left behind in ~/.cache/agent-tmp and ~/.cache/nono-run; --caches adds the agent caches (sccache, target, CARGO_HOME) (dry run; add --apply to delete; refuses while nono runs) (macOS, Linux).
agent-clean *flags:
    nu scripts/agent-clean.nu {{ flags }}

# Check what nono leaves behind after each way a run can end; run OUTSIDE the sandbox, with Zed closed for --via launcher (macOS, Linux).
test-nono-tmp *flags:
    nu scripts/test-nono-tmp.nu {{ flags }}

# Regression tests of the agent launcher environment (sccache) and of agent-audit (reviewed baseline); temporary directories only; --only '<regex>' runs the cases whose name matches (macOS, Linux).
test-agent *flags:
    nu scripts/test-agent.nu {{ flags }}

# Build tools/agent-guard and install ~/.local/bin/agent-guard (what the chezmoi script does; macOS, Linux).
agent-guard:
    nu scripts/agent-guard.nu --strict
