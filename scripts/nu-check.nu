# Nushell diagnostics shared by upgrade-nu.nu and nu-lint.nu.
#
# Both need `nu --ide-check` and the chezmoi-rendered Nushell configuration, but
# react differently (upgrade-nu fails, nu-lint writes a report). This module only
# returns data and never fails on a diagnostic.

# Files rendered by chezmoi into the Nushell config directory.
export const CONFIG_FILES = ["env.nu" "config.nu" "lsp.nu" "mcp.nu" "autoload/functions.nu" "modules/agent-tools.nu"]

# Diagnostics of `nu --ide-check` as {file, severity, message, span} rows.
# Hints (type information for the editor) are not diagnostics and are dropped.
# Note: on Nushell 0.117.0 deprecations are not reported by --ide-check.
export def ide-check [nu_exe: string, file: path]: nothing -> table {
    let out = (^$nu_exe --ide-check 100 $file | complete)
    $out.stdout | lines
    | where {|line| $line | str starts-with "{" }
    | each {|line| $line | from json }
    | where {|entry| ($entry.type? | default "") == "diagnostic" }
    | each {|entry| {file: $file, severity: $entry.severity, message: $entry.message, span: $entry.span} }
    # --ide-check can print the same diagnostic twice.
    | uniq
}

# Render CONFIG_FILES with chezmoi into <dir>, keeping the subdirectories.
# A flat copy would break the relative `use` of autoload/functions.nu and let
# basenames collide. Returns the rendered paths keyed by their config-relative name.
export def render-config [config_dir: path, dir: path]: nothing -> table {
    $CONFIG_FILES | each {|name|
        let rendered = ($dir | path join $name)
        mkdir ($rendered | path dirname)
        ^chezmoi cat ($config_dir | path join $name) | save -f $rendered
        {name: $name, file: $rendered}
    }
}
