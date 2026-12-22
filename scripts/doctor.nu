# Verify the main development environment prerequisites. Entry point of `just doctor`.
# Runs every check, prints one line each, and exits 1 when any check failed.
#
# --skip-activation: do not require mise to be activated in the calling shell
#                    (used by scripts that run outside an interactive session).

const LINKED_TOOLS = ["nu" "deno" "sccache"]
# Started by agent-run.nu (Zed entry "Claude (nono)"), which starts nono through its
# link; not installed on Windows.
const NODE_LINKED_TOOLS = ["nu"]
const UNIX_LINKED_TOOLS = ["claude-agent-acp" "nono"]
const NONO_TOOL = "github:nolabs-ai/nono"
const VENDOR_FILES = ["10-starship.nu" "20-zoxide.nu" "30-atuin.nu" "40-carapace.nu" "90-mise.nu"]
const NU_TOOL = "aqua:nushell/nushell"
const SOURCE = path self | path dirname | path dirname

use agent-guard-source.nu [source-hash stamp-path]

def main [--skip-activation] {
    mut results = []

    # The role decides what applies: a headless node has no Rust, Python or agent stack.
    # No role (a machine initialised before roles existed) is a failure, not a guess.
    let data = (machine-data)
    let role = ($data | get -o role | default null)
    $results = ($results | append (check ($role != null) $"role is set \(($role | default 'unset')\)" "chezmoi init"))
    let node = ($role == "node")
    let windows = ($nu.os-info.name == "windows")
    let na_reason = if $node { "headless node" } else { "Windows" }

    let commands = if $node { ["mise" "chezmoi" "just" "nu"] } else { ["mise" "chezmoi" "rustup" "uv" "just" "nu"] }
    for cmd in $commands {
        $results = ($results | append (check (which $cmd | is-not-empty) $"($cmd) on PATH"))
    }

    if not $skip_activation {
        # `mise doctor --json` (documented flag) reports shell activation in its "activated" key.
        # `mise doctor` exits 1 when it finds a problem but still prints the JSON.
        # A mise version without the key is a warning, not a failure.
        let doctor = (^mise doctor --json | complete)
        let activated = (try { $doctor.stdout | from json | get activated? } catch { null })
        let line = if $activated == null {
            {ok: true, warn: true, label: "mise activated in this shell: cannot determine, key not present in this mise version", hint: ""}
        } else {
            check $activated "mise activated in this shell" "just nushell-init, then open a new shell"
        }
        $results = ($results | append $line)
    }

    let missing = (^mise ls --missing | complete | get stdout | str trim)
    $results = ($results | append (check ($missing | is-empty) "no mise tool missing" "mise install"))

    let bin_dir = ($nu.home-dir | path join ".local" "bin")
    let linked = if $node { $NODE_LINKED_TOOLS } else if $windows { $LINKED_TOOLS } else { $LINKED_TOOLS | append $UNIX_LINKED_TOOLS }
    for tool in $linked {
        $results = ($results | append (check-link $tool $bin_dir))
    }

    let autoload = ($nu.data-dir | path join "vendor" "autoload")
    for file in $VENDOR_FILES {
        $results = ($results | append (check ($autoload | path join $file | path exists) $"vendor autoload ($file)" "just nushell-init"))
    }

    # `~/.cargo/bin/rust-analyzer` is a rustup proxy that exists even without the component.
    if $node {
        $results = ($results | append (not-applicable "rust-analyzer" $na_reason))
    } else {
        let analyzer = (do { ^rust-analyzer --version } | complete)
        $results = ($results | append (check ($analyzer.exit_code == 0) "rust-analyzer runs" "rustup component add rust-analyzer"))
    }

    let running = (version | get version)
    let pinned = (open ($nu.home-dir | path join ".config" "mise" "config.toml") | get tools | get $NU_TOOL)
    $results = ($results | append (check ($running == $pinned) $"nu ($running) matches the pin ($pinned)" "just upgrade-nu <version>"))

    $results = ($results | append (duplicate-key-warnings))
    $results = ($results | append (locale-warnings ($data | get -o locale | default "")))

    $results = ($results | append (check ($nu.home-dir | path join ".config" "git" "ignore" | path exists) "global Git ignore"))

    # Agent sandbox (nono): a warning, not a failure, until it is the default way to run agents.
    # dev-frontier exists only with profile poste, which is also what ~/.claude/CLAUDE.md marks.
    let claude = ($nu.home-dir | path join ".claude")
    if $node or $windows {
        $results = ($results | append (not-applicable "agent stack (nono, launcher, agent-guard, nono profiles)" $na_reason))
    } else {
        let poste = ($claude | path join "CLAUDE.md" | path exists)
        let profiles = ($nu.home-dir | path join ".config" "nono" "profiles")
        let wanted = (if $poste { ["dev-base" "dev-tools" "dev-local" "dev-frontier"] } else { ["dev-base" "dev-tools" "dev-local"] })
        $results = ($results | append (nono-warnings ($nu.home-dir | path join ".local" "bin" "nono")))
        $results = ($results | append (warn-unless ($nu.home-dir | path join ".local" "bin" "agent-run.nu" | path exists) "agent-run.nu launcher" "chezmoi apply"))
        if $poste {
            $results = ($results | append (warn-unless ($nu.home-dir | path join ".local" "bin" "agent-creds.nu" | path exists) "agent-creds.nu (credential helper of the launcher)" "chezmoi apply"))
        }
        $results = ($results | append (guard-warnings))
        for name in $wanted {
            $results = ($results | append (warn-unless ($profiles | path join $"($name).json" | path exists) $"nono profile ($name)" "chezmoi apply"))
        }
        # The agent has its own CARGO_HOME (agent-run.nu): no profile may still grant
        # the shared Cargo caches, and nothing may set another CARGO_HOME for it.
        $results = ($results | append (cargo-grant-warnings $profiles $wanted))
        $results = ($results | append (cargo-home-warnings))
    }

    # The Nushell MCP server must expose only the agent-safe module (nu --mcp loads
    # the interactive autoload unless isolated). Only when the guarded mcp.nu, the
    # launcher and nono are all deployed; the check starts the real server.
    let mcp_nu = ($nu.default-config-dir | path join "mcp.nu")
    if $node {
        $results = ($results | append (not-applicable "Nushell MCP server" $na_reason))
    } else if $windows {
        # Opt-in on Windows (nushell_mcp = true): no nono there, so the check starts the server
        # directly. Without the opt-in nothing is configured and there is nothing to verify.
        if ($data | get -o nushell_mcp | default false) == true {
            let mcp_check = (do { ^nu scripts/check-mcp.nu --deployed } | complete)
            $results = ($results | append (check ($mcp_check.exit_code == 0) "Nushell MCP server (Windows, opt-in, unsandboxed) exposes only agent-safe commands" "just check-mcp"))
        } else {
            $results = ($results | append (not-applicable "Nushell MCP server" "Windows without nushell_mcp = true"))
        }
    } else if ($mcp_nu | path exists) and ($nu.home-dir | path join ".local" "bin" "nono" | path exists) and ($nu.home-dir | path join ".local" "bin" "agent-run.nu" | path exists) {
        let mcp_check = (do { ^nu scripts/check-mcp.nu } | complete)
        $results = ($results | append (check ($mcp_check.exit_code == 0) "Nushell MCP server exposes only agent-safe commands" "just check-mcp"))
    }

    # Zed's own agent sandboxes its terminal and fetch tools with bwrap on Linux clients.
    if ($nu.os-info.name == "linux") and not $node {
        $results = ($results | append (bwrap-warnings))
    }

    # Agent toolkit: only machines of profile poste have ~/.claude/CLAUDE.md.
    if $node {
        $results = ($results | append (not-applicable "agent toolkit (~/.claude)" $na_reason))
    } else if ($claude | path join "CLAUDE.md" | path exists) {
        let skills = ($claude | path join "skills")
        let deprecations = ($skills | path join "nushell-local" "deprecations.md")
        $results = ($results | append (check ($skills | path join "nushell" "SKILL.md" | path exists) "agent skill nushell" "chezmoi apply"))
        $results = ($results | append (check ($deprecations | path exists) "agent skill nushell-local (deprecations.md)" "chezmoi apply"))

        # A stale list is a warning: it only says what was reviewed, not that it is wrong.
        if ($deprecations | path exists) {
            let listed = (open --raw $deprecations | lines | where {|l| $l =~ '^Nushell \d+\.\d+\.\d+' } | get -o 0 | default "" | parse --regex '(\d+\.\d+\.\d+)' | get -o 0.capture0 | default "unknown")
            if $listed != $pinned {
                $results = ($results | append {ok: true, warn: true, label: $"deprecations.md is for Nushell ($listed), pinned is ($pinned): review deprecations.md for the new version", hint: ""})
            }
        }
    }

    for r in $results {
        if ($r.na? | default false) {
            print $"n/a   ($r.label)"
        } else if ($r.warn? | default false) {
            print $"warn  ($r.label)"
        } else if $r.ok {
            print $"ok    ($r.label)"
        } else {
            let hint = if ($r.hint | is-empty) { "" } else { $"  -> ($r.hint)" }
            print $"FAIL  ($r.label)($hint)"
        }
    }

    let failed = ($results | where ok == false | length)
    if $failed > 0 {
        print -e $"\n($failed) check\(s\) failed."
        exit 1
    }
    print "\nAll checks passed."
}

# The chezmoi data of this machine (role, profiles, locale, ...), or an empty record when
# chezmoi cannot say. Asks chezmoi, so a custom --config is honoured.
def machine-data []: nothing -> record {
    let data = (do { ^chezmoi data --format json } | complete)
    if $data.exit_code != 0 { return {} }
    try { $data.stdout | from json } catch { {} }
}

# A locale set in chezmoi.toml (`locale`) that this system does not have is a warning: the
# shell would start with LANG, LC_ALL pointing at nothing. Empty means the system's own
# locale is kept, nothing to check. Linux: `locale -a` (names compared without case and
# without the dash of the codeset: it_IT.UTF-8 is listed as it_IT.utf8). macOS: the
# directory of that name under /usr/share/locale. Windows: not applicable (the variables
# are not set there).
def locale-warnings [locale: string]: nothing -> list<record> {
    if ($locale | is-empty) { return [] }
    let os = $nu.os-info.name
    if $os == "windows" { return [(not-applicable $"locale ($locale)" "Windows")] }
    let norm = {|s| $s | str lowercase | str replace --all "-" "" }
    let present = if $os == "macos" {
        ["/usr/share/locale" $locale] | path join | path exists
    } else {
        let out = (do { ^locale -a } | complete)
        ($out.exit_code == 0) and (($out.stdout | lines | each {|l| do $norm $l }) | any {|l| $l == (do $norm $locale) })
    }
    if $present { [] } else {
        [{ok: true, warn: true, label: $"locale ($locale) from chezmoi.toml is not installed on this system: install it or change `locale` under [data]", hint: ""}]
    }
}

# Zed's agent sandbox on Linux needs a non-setuid `bwrap` on PATH: without it the native
# agent's terminal and fetch tools run unsandboxed and only Zed's confirmations guard them.
# A warning, not a failure (an agent session can still be useful).
def bwrap-warnings []: nothing -> list<record> {
    let doc = "https://zed.dev/docs/ai/sandboxing"
    let found = (which bwrap | get -o 0.path)
    if $found == null {
        return [{ok: true, warn: true, label: $"bwrap not found on PATH: Zed's agent terminal and fetch run unsandboxed \(install bubblewrap; see ($doc)\)", hint: ""}]
    }
    # The link is followed (path expand), then the owner-execute column of the mode string
    # (`rwsr-xr-x`): `s` (or `S`) there is the setuid bit. Nushell only, no external stat.
    let mode = (try { ls -lD ($found | path expand) | get mode.0 } catch { "" })
    if ($mode | str length) < 3 {
        return [{ok: true, warn: true, label: $"cannot read the mode of bwrap ($found): check it is not setuid-root \(see ($doc)\)", hint: ""}]
    }
    let setuid = (($mode | str substring 2..2) in ["s" "S"])
    if $setuid {
        [{ok: true, warn: true, label: $"bwrap ($found) is setuid-root, which Zed refuses to run: install a non-setuid Bubblewrap \(see ($doc)\)", hint: ""}]
    } else {
        []
    }
}

# A check that does not apply on this kind of machine: reported, never missing.
def not-applicable [what: string, why: string]: nothing -> record {
    {ok: true, na: true, label: $"($what): not applicable on ($why)", hint: ""}
}

def check [ok: bool, label: string, hint: string = ""]: nothing -> record {
    {ok: $ok, label: $label, hint: $hint}
}

# Like `check`, but a missing item is only a warning (it never fails the run).
def warn-unless [ok: bool, label: string, hint: string]: nothing -> record {
    if $ok { {ok: true, label: $label, hint: ""} } else { {ok: true, warn: true, label: $"($label): missing, run ($hint)", hint: ""} }
}

# Rendered profiles that still grant ~/.cargo/registry or ~/.cargo/git (any mode): an
# older apply. A profile that is not rendered yet is reported by the check above.
def cargo-grant-warnings [profiles: string, wanted: list<string>]: nothing -> list<record> {
    $wanted | each {|name|
        let file = ($profiles | path join $"($name).json")
        let grants = (if ($file | path exists) { try { open $file | get -o filesystem | default {} | to json --raw } catch { "" } } else { "" })
        if $grants =~ '\.cargo/(registry|git)' {
            {ok: true, warn: true, label: $"nono profile ($name) still grants ~/.cargo/registry or ~/.cargo/git: run chezmoi apply", hint: ""}
        }
    } | compact
}

# `mise env` where the dotfiles are (the working directory: just runs the script in the
# source directory) must not set CARGO_HOME: the launcher's value for the agent would
# be one of two. Only the name is looked at, never a value.
def cargo-home-warnings []: nothing -> list<record> {
    let names = (try { ^mise env --json | from json | columns } catch { [] })
    if "CARGO_HOME" in $names {
        [{ok: true, warn: true, label: "mise env sets CARGO_HOME here (value not shown): the agent's own CARGO_HOME, set by the launcher, may be overridden where mise is active; remove it from the mise [env], also in a parent mise.toml", hint: ""}]
    } else { [] }
}

# The version mise requests for <tool>, wherever the configuration declares it; null when
# it is not declared (for example nono on Windows).
def mise-pin [tool: string]: nothing -> any {
    let out = (^mise ls --json $tool | complete)
    if $out.exit_code != 0 { return null }
    try { $out.stdout | from json | get -o 0.requested_version } catch { null }
}

# A tool key declared in more than one mise configuration file: mise silently keeps one
# of them, so a leftover file (for example an old conf.d/cargo.toml) hides a bump.
# Warning with the key names only.
def duplicate-key-warnings []: nothing -> list<record> {
    let out = (^mise config ls --json | complete)
    if $out.exit_code != 0 { return [] }
    let home = ($nu.home-dir | path join ".config" "mise")
    let dups = ($out.stdout | from json
        | where {|c| ($c.path | path expand | str starts-with ($home | path expand)) }
        | each {|c| $c.tools | wrap tool | insert file ($c.path | path basename) }
        | flatten
        | group-by tool
        | transpose tool rows
        | where {|r| ($r.rows | length) > 1 }
        | each {|r| $"($r.tool) \(($r.rows.file | str join ', '))" })
    if ($dups | is-empty) {
        [{ok: true, label: "no tool declared in two mise configuration files", hint: ""}]
    } else {
        [{ok: true, warn: true, label: $"tool declared in more than one file of ~/.config/mise: ($dups | str join '; ')", hint: ""}]
    }
}

# agent-guard (built by chezmoi from tools/agent-guard): agent-creds.nu runs the credential
# helper through it. Without it the helper runs with no limit and is not stopped when the
# agent ends. The installed version must be the one of the source.
def guard-warnings []: nothing -> list<record> {
    let fix = "chezmoi apply, or just agent-guard"
    let bin = ($nu.home-dir | path join ".local" "bin" "agent-guard")
    if not ($bin | path exists) {
        return [(warn-unless false "~/.local/bin/agent-guard (process-group guard of the credential helper)" $fix)]
    }
    let wanted = (try { open --raw ($SOURCE | path join "tools" "agent-guard" "Cargo.toml") | from toml | get package.version } catch { null })
    if $wanted == null { return [] }
    let running = (do { ^$bin --version } | complete | get stdout | parse --regex 'agent-guard (\S+)' | get -o 0.capture0 | default "unknown")
    if $running != $wanted {
        return [{ok: true, warn: true, label: $"agent-guard ($running) does not match the source ($wanted): run ($fix)", hint: ""}]
    }
    # The version number does not move when the code does: compare what was built.
    let stamp = (stamp-path)
    let built = (try { open --raw $stamp | str trim } catch { "" })
    if $built != (source-hash $SOURCE) {
        [{ok: true, warn: true, label: "agent-guard is older than tools/agent-guard: run just agent-guard", hint: ""}]
    } else {
        [{ok: true, label: $"agent-guard ($running) matches the source", hint: ""}]
    }
}

# What the launcher needs from ~/.local/bin/nono, as warnings (nono is not yet the only
# way to run agents): the link exists, its target is still installed (mise prunes an
# old version after an upgrade), and its version is the pin of the mise configuration.
# The link-versus-mise check of `check-link` says whether it follows what mise
# resolves; this one says whether what runs is what the configuration pins.
def nono-warnings [link: string]: nothing -> list<record> {
    let fix = "just refresh-links"
    if ($link | path type | default "") == "" {
        return [(warn-unless false "~/.local/bin/nono" $fix)]
    }
    if not ($link | path exists) {
        return [{ok: true, warn: true, label: $"~/.local/bin/nono points to a missing install \(pruned by mise?\): run mise install, then ($fix)", hint: ""}]
    }
    let pin = (mise-pin $NONO_TOOL)
    if $pin == null { return [] }
    let running = (do { ^$link --version } | complete | get stdout | parse --regex '(\d+\.\d+\.\d+)' | get -o 0.capture0 | default "unknown")
    if $running == $pin {
        [{ok: true, label: $"nono ($running) matches the pin ($pin)", hint: ""}]
    } else {
        [{ok: true, warn: true, label: $"nono ($running) does not match the pin ($pin): run mise install, then ($fix); or bump the pin", hint: ""}]
    }
}

# The stable link must match what mise resolves.
# Unix: symlink target. Windows: hard links have no readable target, compare `--version`.
def check-link [tool: string, bin_dir: string]: nothing -> record {
    let resolved = (^mise which $tool | complete)
    if $resolved.exit_code != 0 {
        return (check false $"($tool) resolved by mise" "add it to the mise configuration")
    }
    let expected = ($resolved.stdout | str trim)

    if $nu.os-info.name == "windows" {
        let link = ($bin_dir | path join $"($tool).exe")
        let same = if ($link | path exists) {
            (^$link --version | complete | get stdout | str trim) == (^$expected --version | complete | get stdout | str trim)
        } else { false }
        check $same $"($link) matches mise ($tool)" "just refresh-links"
    } else {
        let link = ($bin_dir | path join $tool)
        let actual = (^readlink $link | complete | get stdout | str trim)
        check ($actual == $expected) $"($link) -> ($expected)" "just refresh-links"
    }
}
