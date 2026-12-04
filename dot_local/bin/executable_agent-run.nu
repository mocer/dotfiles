# Run an agent (or any command) inside a nono kernel sandbox.
#
# Every launcher goes through this file: Zed (agent entries, MCP servers), a
# terminal, future tools. The boundary is the kernel (Seatbelt, Landlock) and
# lives in the nono profile, so it does not depend on which launcher started the
# agent or on the agent's own permission rules.
#
# Usage (start it with the stable nu, no config: it must never print):
#   nu --no-config-file agent-run.nu <profile> <command> [args...]
#
# Profiles are in ~/.config/nono/profiles (dev-base, dev-tools, dev-local,
# dev-frontier). --allow-cwd grants the directory the agent was started in, at
# the level the profile sets (read-write). Everything after <profile> is passed
# through, flags included. nono replaces this process (`exec`), so stdin and
# stdout reach the agent untouched: ACP and MCP speak over them.

use std/util "path add"

# AWS profile whose credential_process feeds profile dev-frontier.
const AWS_PROFILE_FRONTIER = "claude-code"

def --wrapped main [
    profile: string      # nono profile name
    ...command: string   # command and arguments of the agent
]: nothing -> nothing {

    # --allow-cwd grants the start directory, so only a project inside the
    # repositories root (GHR_ROOT, as ghr uses it) is accepted. Checked first:
    # nothing is created and no credential helper runs before a refusal.
    # Fallback: agent-run.nu runs without config, GHR_ROOT may not be inherited.
    let root_parts = ($env.GHR_ROOT? | default "~/Repos" | path expand | path split)
    let home_parts = ($nu.home-dir | path expand | path split)
    let cwd = ($env.PWD | path expand)
    let cwd_parts = ($cwd | path split)

    # A root that is home or one of its parents would accept the whole home.
    if ($home_parts | first ([($root_parts | length) ($home_parts | length)] | math min)) == $root_parts {
        error make {msg: $"GHR_ROOT (($root_parts | path join)) is home or above it: refusing to sandbox"}
    }

    # ghr layout is <root>/<host>/<owner>/<repo>: anything above a repository
    # (the root, a host, an owner) would grant every repository below it.
    const REPO_DEPTH = 3
    let inside = (
        ($cwd_parts | length) >= (($root_parts | length) + $REPO_DEPTH)
        and ($cwd_parts | first ($root_parts | length)) == $root_parts
    )
    if not $inside {
        error make {msg: $"refusing to sandbox ($cwd): open a repository under (($root_parts | path join))/<host>/<owner>/<repo>"}
    }

    if $nu.os-info.name == "windows" {
        error make {msg: "agent-run.nu: not supported yet on Windows (WSL2 later)"}
    }
    if ($command | is-empty) {
        error make {msg: "agent-run.nu: no command given. Usage: agent-run.nu <profile> <command> [args...]"}
    }

    # Already inside a nono sandbox: Zed hands its context servers to the ACP
    # agent, which starts them itself, so this process runs inside the agent's
    # sandbox. nono cannot nest (test E2), and the child inherits the parent
    # boundary, so the command runs directly. A variable alone can be set by
    # anyone: the home directory, which no profile grants, must also be
    # unreadable, otherwise this is not a sandbox and nothing starts.
    if ($env.NONO_CAP_FILE? | is-not-empty) {
        let sandboxed = (try { ls $nu.home-dir | ignore; false } catch { true })
        if not $sandboxed {
            error make {msg: "agent-run.nu: NONO_CAP_FILE is set but the home directory is readable: refusing to start unsandboxed"}
        }
        # Empty directory the Nushell MCP server uses as config and data home (see
        # the Zed settings): agent-tmp is the one cache the sandbox may write.
        mkdir ($nu.home-dir | path join ".cache" "agent-tmp" "nu-mcp")
        exec ($command | first) ...($command | skip 1)
    }

    # GUI launchers (Zed) may start with a minimal PATH: nono is a mise shim.
    let dirs = ([
        ($nu.home-dir | path join ".local" "share" "mise" "shims")
        ($nu.home-dir | path join ".local" "bin")
    ] | where {|dir| $dir | path exists })
    if ($dirs | is-not-empty) { path add ...$dirs }

    if (which nono | is-empty) {
        error make {msg: "agent-run.nu: nono not found on PATH (mise install)"}
    }

    # The agent's build state (own sccache, target dir, TMPDIR, server port, size
    # limit): see agent-env. The directories must exist before the sandbox starts.
    let env_vars = (agent-env $nu.home-dir)
    mkdir $env_vars.SCCACHE_DIR $env_vars.CARGO_TARGET_DIR $env_vars.TMPDIR
    # Empty config and data home of `nu --mcp` (--config-home, XDG_DATA_HOME in the
    # Zed settings): without it the server loads the interactive autoload. It must
    # exist and stay empty, or Nushell writes an env.nu into it.
    mkdir ($env_vars.TMPDIR | path join "nu-mcp")
    load-env $env_vars

    # Fail closed: when the credentials cannot be refreshed, nothing starts.
    # A profile may also be given as a file path: its name is the file stem.
    if ($profile | path parse | get stem) == "dev-frontier" {
        load-aws-credentials $AWS_PROFILE_FRONTIER
    }

    exec nono run --profile $profile --allow-cwd -- ...$command
}

# Build environment of every sandboxed agent, as a record (nothing is created or
# started here, so a test can read it).
#
# Build artifacts of an agent are never reused by builds outside the sandbox (a
# planted object file or proc macro would run later with your privileges), so the
# agent has its own cache and target directory. The sccache server runs inside
# the sandbox on its own port, because rustc runs proc macros. One agent session
# at a time: the server may outlive it (idle timeout).
#
# SCCACHE_CACHE_SIZE caps the agent cache (the interactive one has the limit of
# ~/.cargo/config.toml, sccache_cache_size). sccache reads it only when the
# server starts: a server already running on the port keeps its old limit until
# it exits. Cargo's [env] does not override a variable that is already set, so
# the 50G of ~/.cargo/config.toml (read-only in the sandbox) never reaches the
# agent's sccache.
#
# The sccache client and server talk through a Unix socket in the temp dir: a
# private TMPDIR keeps that grant away from the sockets of other applications
# (the shared one is under /var/folders). The profiles grant it, sockets included.
def agent-env [home: string]: nothing -> record {
    let cache = ($home | path join ".cache")
    {
        TMPDIR: ($cache | path join "agent-tmp")
        SCCACHE_DIR: ($cache | path join "sccache-agent")
        CARGO_TARGET_DIR: ($cache | path join "cargo-target-agent")
        SCCACHE_SERVER_PORT: "4227"
        SCCACHE_IDLE_TIMEOUT: "600"
        SCCACHE_CACHE_SIZE: "10G"
    }
}

# Run the credential_process of an AWS profile here, outside the sandbox, and put
# the short-lived credentials in the environment of the process started next.
# The helper's state (refresh token, config) stays unreadable inside the sandbox.
# The helper's output is never printed: only the expiry goes to stderr.
def --env load-aws-credentials [aws_profile: string]: nothing -> nothing {
    let config = ($nu.home-dir | path join ".aws" "config")
    if not ($config | path exists) {
        error make {msg: $"agent-run.nu: ($config) not found"}
    }
    # Nushell has no INI parser: read the `key = value` lines of the profile section.
    let lines = (open --raw $config | lines | str trim)
    let start = ($lines | enumerate | where item == $"[profile ($aws_profile)]" | get -o 0.index)
    if $start == null {
        error make {msg: $"agent-run.nu: no [profile ($aws_profile)] in ($config)"}
    }
    let section = (
        $lines
        | skip ($start + 1)
        | take while {|l| not ($l | str starts-with "[") }
        | parse --regex '^(?<key>[^#;=\s]+)\s*=\s*(?<value>.*)$'
        | reduce --fold {} {|row, acc| $acc | upsert $row.key $row.value }
    )
    if ($section.credential_process? | default "" | is-empty) {
        error make {msg: $"agent-run.nu: no credential_process for AWS profile ($aws_profile) in ($config)"}
    }

    let region = ($section.region? | default "")
    if ($region | is-empty) {
        error make {msg: $"agent-run.nu: no region for AWS profile ($aws_profile) in ($config)"}
    }

    # Command words: a double-quoted word may contain spaces.
    let words = (
        $section.credential_process
        | parse --regex '"(?<quoted>[^"]*)"|(?<plain>\S+)'
        | each {|w| if ($w.quoted | is-not-empty) { $w.quoted } else { $w.plain } }
    )
    let result = (do { ^($words | first) ...($words | skip 1) } | complete)
    if $result.exit_code != 0 {
        let hint = ($result.stderr | ansi strip | lines | where {|l| $l | is-not-empty } | last 3 | str join " / ")
        error make {msg: $"agent-run.nu: credential helper failed \(exit ($result.exit_code)\), nothing started. ($hint)"}
    }

    let creds = (try { $result.stdout | from json } catch { null })
    let needed = ["AccessKeyId" "SecretAccessKey" "SessionToken" "Expiration"]
    if $creds == null or ($needed | any {|k| ($creds | get -o $k | default "" | is-empty) }) {
        error make {msg: "agent-run.nu: the credential helper returned no usable credentials, nothing started"}
    }

    $env.AWS_ACCESS_KEY_ID = $creds.AccessKeyId
    $env.AWS_SECRET_ACCESS_KEY = $creds.SecretAccessKey
    $env.AWS_SESSION_TOKEN = $creds.SessionToken
    $env.AWS_REGION = $region
    $env.AWS_CREDENTIAL_EXPIRATION = $creds.Expiration

    # ~/.claude/settings.json sets AWS_PROFILE, which beats the static keys above,
    # and the sandbox cannot read ~/.aws. A secret-free config of the same profile
    # name (chezmoi: dot_config/nono/aws-config.tmpl) turns the keys into that
    # profile, so settings.json and claude-acp stay untouched.
    let aws_config = ($nu.home-dir | path join ".config" "nono" "aws-config")
    if not ($aws_config | path exists) {
        error make {msg: $"agent-run.nu: ($aws_config) not found \(chezmoi apply\), nothing started"}
    }
    $env.AWS_CONFIG_FILE = $aws_config
    $env.AWS_SHARED_CREDENTIALS_FILE = "/dev/null"
    print -e $"agent-run.nu: AWS credentials expire at ($creds.Expiration)"
}
