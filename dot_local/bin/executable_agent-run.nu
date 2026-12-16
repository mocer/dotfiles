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

# Credential helper work (parsing ~/.aws/config, running it, renewal) is in this
# sibling script, run as a subprocess: its output is read in memory.
const CREDS_SCRIPT = (path self | path dirname | path join "agent-creds.nu")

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

    # nono is called by its stable link, never through PATH or a mise shim: a GUI
    # launcher (Zed) starts with a minimal PATH, and a shim would resolve a version
    # at every start. The link follows the pin of the mise configuration (just
    # refresh-links). Checked before anything else is started, credentials included.
    let nono = ($nu.home-dir | path join ".local" "bin" "nono")
    if not ($nono | path exists) or (do { ^test -x $nono } | complete | get exit_code) != 0 {
        error make {msg: $"agent-run.nu: ($nono) is missing or not executable: run just refresh-links (after mise install if nono is not installed), nothing started"}
    }

    # The mise shims and ~/.local/bin are for the child: the sandboxed command and the
    # Nushell MCP server run rg, just, ... through the shims, and a minimal PATH (Zed)
    # does not have them.
    let dirs = ([
        ($nu.home-dir | path join ".local" "share" "mise" "shims")
        ($nu.home-dir | path join ".local" "bin")
    ] | where {|dir| $dir | path exists })
    if ($dirs | is-not-empty) { path add ...$dirs }

    # The agent's build state (own sccache, target dir, TMPDIR, server port, size
    # limit): see agent-env. The directories must exist before the sandbox starts.
    let env_vars = (agent-env $nu.home-dir $cwd)
    mkdir $env_vars.SCCACHE_DIR $env_vars.CARGO_TARGET_DIR $env_vars.CARGO_HOME $env_vars.TMPDIR
    # Empty config and data home of `nu --mcp` (--config-home, XDG_DATA_HOME in the
    # Zed settings): without it the server loads the interactive autoload. It must
    # exist and stay empty, or Nushell writes an env.nu into it.
    mkdir ($env_vars.TMPDIR | path join "nu-mcp")
    load-env $env_vars

    stop-foreign-sccache $cwd $env_vars.SCCACHE_SERVER_PORT

    # Fail closed: when the credentials cannot be refreshed, nothing starts.
    # A profile may also be given as a file path: its name is the file stem.
    #
    # AGENT_RUN_CREDENTIALS selects how they reach the sandbox:
    #   renew (default): a read-only credentials file kept fresh by a background
    #          supervisor that stops with the agent (agent-creds.nu).
    #   static: environment variables, valid until they expire (the previous
    #          behaviour, kept as the rollback: AGENT_RUN_CREDENTIALS=static).
    let mode = ($env.AGENT_RUN_CREDENTIALS? | default "renew")
    if $mode not-in ["static" "renew"] {
        error make {msg: $"agent-run.nu: AGENT_RUN_CREDENTIALS is '($mode)': use static or renew"}
    }
    # AGENT_RUN_NONO_TMP selects where nono puts its own temporary files (the
    # `open` shim and its helper copy, the shim's socket, the capability file):
    #   private (default): a directory per launch, ~/.cache/nono-run/<pid>, outside
    #          the agent's TMPDIR; the agent keeps TMPDIR=~/.cache/agent-tmp. The pid
    #          tells whether a leftover belongs to a live session (see nono-tmp-*).
    #   shared: nono uses TMPDIR (~/.cache/agent-tmp) as before (the rollback).
    let tmp_mode = ($env.AGENT_RUN_NONO_TMP? | default "private")
    if $tmp_mode not-in ["private" "shared"] {
        error make {msg: $"agent-run.nu: AGENT_RUN_NONO_TMP is '($tmp_mode)': use private or shared"}
    }
    mut grants = []
    if ($profile | path parse | get stem) == "dev-frontier" {
        if $mode == "renew" {
            $grants = ["--read-file" (start-credential-renewal $AWS_PROFILE_FRONTIER)]
        } else {
            load-aws-credentials $AWS_PROFILE_FRONTIER
        }
    }

    # nono creates its temporary directories with the TMPDIR it runs with, and the
    # sandbox always gets write access to that TMPDIR (policy group
    # system_write_macos), so they stay agent-writable wherever they are; what
    # changes is that they are no longer mixed with the agent's own files, and that
    # a leftover carries the pid of its launch. The command gets the agent TMPDIR
    # back through env (it execs: stdin and stdout reach the agent untouched).
    mut run_command = $command
    if $tmp_mode == "private" {
        $env.TMPDIR = (prepare-nono-tmp $nu.home-dir $nu.pid)
        $run_command = ["/usr/bin/env" $"TMPDIR=($env_vars.TMPDIR)" ...$command]
    }

    exec $nono run --profile $profile --allow-cwd ...$grants -- ...$run_command
}

# Per-launch temporary directory of nono: ~/.cache/nono-run/<pid>. The launcher
# process becomes nono (exec keeps the pid), so a directory whose pid is gone is a
# leftover of a session that ended without cleaning up (Zed kills the process group;
# nono removes its directories only when it exits normally). Those are removed here,
# before the new one is made. Only numeric directory names are considered, and a
# symbolic link is never followed.
def prepare-nono-tmp [home: string, pid: int]: nothing -> string {
    let root = ($home | path join ".cache" "nono-run")
    mkdir $root
    ^chmod 700 $root
    for d in (ls --full-paths $root | where type == dir | get name) {
        let owner = (try { $d | path basename | into int } catch { null })
        if $owner != null and $owner != $pid and not (pid-alive $owner) {
            rm --recursive --force $d
        }
    }
    let dir = ($root | path join ($pid | into string))
    # The pid may have been used by an earlier launch that left its directory.
    rm --recursive --force $dir
    mkdir $dir
    ^chmod 700 $dir
    $dir
}

def pid-alive [pid: int]: nothing -> bool {
    (do { ^kill -0 ($pid | into string) } | complete | get exit_code) == 0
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
#
# CARGO_HOME is the agent's own (registry index, downloaded crates, git checkouts,
# cargo-cache): nothing under your ~/.cargo is writable in the sandbox. Cargo still
# reads ~/.cargo/config.toml (rustc-wrapper) because $HOME is an ancestor of the
# repository, and rustup finds its toolchains through RUSTUP_HOME (~/.rustup,
# read-only) whatever CARGO_HOME is. CARGO_HOME/bin is not on PATH, so `cargo install`
# does not work in the sandbox. mise exports no CARGO_HOME today, so this value is
# the only one; a CARGO_HOME in a mise [env] (also from a parent config such as
# ~/Repos/mise.toml) would change that, and `just doctor` checks for it.
def agent-env [home: string, project: string]: nothing -> record {
    let cache = ($home | path join ".cache")
    # One target directory per project, below the directory the profiles grant: the
    # grant covers the subdirectories, but not their parent (~/.cache). `cargo clean`
    # removes the target directory itself and Cargo then creates it again, which
    # needs write access to its parent: a target that is the granted directory
    # could never be recreated inside the sandbox (Operation not permitted).
    let slug = $"($project | path basename)-($project | hash sha256 | str substring 0..<8)"
    {
        TMPDIR: ($cache | path join "agent-tmp")
        SCCACHE_DIR: ($cache | path join "sccache-agent")
        CARGO_TARGET_DIR: ($cache | path join "cargo-target-agent" $slug)
        CARGO_HOME: ($cache | path join "cargo-home-agent")
        SCCACHE_SERVER_PORT: "4227"
        SCCACHE_IDLE_TIMEOUT: "600"
        SCCACHE_CACHE_SIZE: "10G"
    }
}

# A sccache server outlives its session (idle timeout) and keeps the sandbox of
# the project that started it: a session in another project would reach it
# through the same port and its compilations would fail (the server cannot read
# the new sources). A server whose working directory is not inside this project
# is stopped, here, outside the sandbox; its cache is on disk and the next
# compilation starts a new one. Servers of the same project are left alone, they
# are shared by that project's agents and tool servers. Two projects open at the
# same time are not supported: the second one stops the server of the first.
# Needs lsof (macOS, Linux); without it nothing is done.
def stop-foreign-sccache [project: string, port: string]: nothing -> nothing {
    if (which lsof | is-empty) or (which sccache | is-empty) { return }
    let listening = {||
        do { ^lsof -nP $"-iTCP:($port)" -sTCP:LISTEN -Fp } | complete
        | get stdout | lines | where {|l| $l =~ '^p\d+$' } | each {|l| $l | str substring 1.. }
    }
    for pid in (do $listening) {
        let comm = (try { do { ^ps -o comm= -p $pid } | complete | get stdout | str trim } catch { "" })
        if not ($comm | str ends-with "sccache") {
            print -e $"agent-run.nu: port ($port) is used by '($comm)', which is not sccache (or ps failed): nothing stopped"
            continue
        }
        let cwd = (
            try { do { ^lsof -nP -a -p $pid -d cwd -Fn } | complete | get stdout } catch { "" }
            | lines | where {|l| $l starts-with "n" } | get -o 0 | default "n" | str substring 1..
        )
        if ($cwd | is-not-empty) and (path-inside $cwd $project) { continue }
        with-env {SCCACHE_SERVER_PORT: $port} { do { ^sccache --stop-server } | complete | ignore }
        # The port is free again before the sandbox starts, or the warning says so.
        mut tries = 0
        while ($tries < 10) and (do $listening | is-not-empty) { sleep 500ms; $tries += 1 }
        if (do $listening | is-not-empty) {
            print -e $"agent-run.nu: the sccache server of (if ($cwd | is-empty) { '?' } else { $cwd }) still listens on ($port): stop it \(sccache --stop-server with SCCACHE_SERVER_PORT=($port)\)"
        } else {
            print -e $"agent-run.nu: stopped the sccache server of (if ($cwd | is-empty) { 'an unknown project' } else { $cwd }) on port ($port): it belongs to another project"
        }
    }
}

# Is <dir> the project directory or below it?
def path-inside [dir: string, project: string]: nothing -> bool {
    let d = ($dir | path expand | path split)
    let p = ($project | path expand | path split)
    ($d | length) >= ($p | length) and ($d | first ($p | length)) == $p
}

# Run agent-creds.nu (outside the sandbox) and return its stdout; its stderr is
# passed on to ours (the expiry line), and a failure stops the launcher.
def creds-script [...args: string]: nothing -> string {
    let r = (do { ^$nu.current-exe --no-config-file $CREDS_SCRIPT ...$args } | complete)
    if $r.exit_code != 0 {
        error make {msg: ($r.stderr | ansi strip | str trim | default "agent-creds.nu failed")}
    }
    if ($r.stderr | is-not-empty) { print -e ($r.stderr | str trim --right) }
    $r.stdout
}

# ~/.claude/settings.json sets AWS_PROFILE, which beats the static keys, and the
# sandbox cannot read ~/.aws. A secret-free config of the same profile name
# (chezmoi: dot_config/nono/aws-config.tmpl) feeds that profile from the
# environment (static) or from AGENT_AWS_CREDENTIALS_FILE (renew), so
# settings.json and claude-acp stay untouched.
def --env use-sandbox-aws-config [region: string]: nothing -> nothing {
    let aws_config = ($nu.home-dir | path join ".config" "nono" "aws-config")
    if not ($aws_config | path exists) {
        error make {msg: $"agent-run.nu: ($aws_config) not found \(chezmoi apply\), nothing started"}
    }
    $env.AWS_REGION = $region
    $env.AWS_CONFIG_FILE = $aws_config
    $env.AWS_SHARED_CREDENTIALS_FILE = "/dev/null"
}

# Static mode: run the credential_process of an AWS profile here, outside the
# sandbox, and put the short-lived credentials in the environment of the process
# started next. The helper's state (refresh token, config) stays unreadable inside
# the sandbox. The helper's output is never printed: only the expiry goes to stderr.
def --env load-aws-credentials [aws_profile: string]: nothing -> nothing {
    let creds = (creds-script "fetch" $aws_profile | from json)
    $env.AWS_ACCESS_KEY_ID = $creds.AccessKeyId
    $env.AWS_SECRET_ACCESS_KEY = $creds.SecretAccessKey
    $env.AWS_SESSION_TOKEN = $creds.SessionToken
    $env.AWS_CREDENTIAL_EXPIRATION = $creds.Expiration
    use-sandbox-aws-config $creds.Region
    print -e $"agent-run.nu: AWS credentials expire at ($creds.Expiration)"
}

# Start `agent-creds.nu supervise` detached: no stdin, stdout and stderr appended to
# <dir>/supervisor.log. Process control goes through agent-guard, never through a
# shell (bash, dash and zsh differ without a tty). It stays in OUR process group on
# purpose: a SIGKILL to the group (what Zed sends to an agent) then reaches it too.
# That is all the group does: if we end normally or become nono through exec, the
# supervisor keeps running and stops by itself when the agent's pid is gone. (Only the
# guard that runs the credential helper leaves the group, so that it can stop the helper.)
# Fallback, the only shell left in production: without ~/.local/bin/agent-guard (not
# built yet) the supervisor still has to start, so it goes through `sh -c '... &'` as
# before the guard existed, and the log says so. `chezmoi apply` or `just agent-guard`
# builds the guard.
def start-supervisor [dir: string, pid: string, aws_profile: string]: nothing -> nothing {
    let guard = ($nu.home-dir | path join ".local" "bin" "agent-guard")
    let log = ($dir | path join "supervisor.log")
    if ($guard | path exists) {
        let started = (do { ^$guard --background --stdout $log --stderr $log -- $nu.current-exe --no-config-file $CREDS_SCRIPT supervise $dir $pid $aws_profile } | complete)
        # Fail closed: without a supervisor the credentials would expire unnoticed.
        if $started.exit_code != 0 {
            error make {msg: $"the credential supervisor did not start: ($started.stderr | str trim)"}
        }
        return
    }
    $"((date now) | format date '%Y-%m-%dT%H:%M:%S%z') agent-guard missing: the supervisor was started through sh, run chezmoi apply\n" | save --append $log
    ^sh -c 'exec "$0" --no-config-file "$1" supervise "$2" "$3" "$4" </dev/null >>"$2/supervisor.log" 2>&1 &' $nu.current-exe $CREDS_SCRIPT $dir $pid $aws_profile
}

# Renew mode: the first credentials come from `agent-creds.nu start` (nothing starts
# when it fails), then a supervisor keeps the file fresh in the background until
# this process (which becomes the agent through `exec`, same pid) is gone. The
# supervisor has no stdin, stdout or stderr of ours: ACP and MCP speak over them.
# Returns the credentials file, which the caller grants read-only to nono.
def --env start-credential-renewal [aws_profile: string]: nothing -> string {
    let pid = ($nu.pid | into string)
    let session = (creds-script "start" $aws_profile $pid | from json)
    start-supervisor $session.dir $pid $aws_profile
    $env.AGENT_AWS_CREDENTIALS_FILE = $session.file
    use-sandbox-aws-config $session.region
    $session.file
}
