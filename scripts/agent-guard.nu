# Build tools/agent-guard and install it as ~/.local/bin/agent-guard. Written once:
# the chezmoi script run_onchange_after_15-agent-guard.nu.tmpl and `just agent-guard`
# both call it.
#
# agent-creds.nu runs the credential helper through this binary (a process-group
# guard: timeout, end of the agent, end of the supervisor). It runs OUTSIDE any
# sandbox: the agent never starts it, so no nono profile grants it.
#
# A missing cargo or a failed build is a warning and exit 0, so the other chezmoi
# scripts still run (`just doctor` reports the missing binary and agent-creds.nu
# falls back to calling the helper directly). --strict makes it an error: that is
# what `just agent-guard` uses.
#
# After an install it writes the hash of the sources it built to
# ~/.local/state/agent-guard/source.sha256 (see agent-guard-source.nu): a failed build
# only warns and exits 0, so chezmoi would not retry until the sources change, and
# `just doctor` uses the stamp to notice a binary older than the sources.
#
# macOS and Linux only: the guard uses Unix process groups.

use std/util "path add"
use agent-guard-source.nu [source-hash stamp-path]

const SOURCE = path self | path dirname | path dirname

def main [--strict] {
    if $nu.os-info.name == "windows" {
        print -e "agent-guard: Unix only, nothing to build"
        return
    }
    path add ($nu.home-dir | path join ".cargo" "bin")
    try {
        install
    } catch {|e|
        print -e $"warn  agent-guard not installed: ($e.msg)"
        if $strict { exit 1 }
    }
}

def install [] {
    if (which cargo | is-empty) {
        error make {msg: "cargo not found (rustup installs it in ~/.cargo/bin)"}
    }
    let manifest = ($SOURCE | path join "tools" "agent-guard" "Cargo.toml")

    let build = (^cargo build --release --locked --manifest-path $manifest | complete)
    if $build.exit_code != 0 {
        let tail = ($build.stderr | ansi strip | lines | where {|l| $l | is-not-empty } | last 5 | str join " / ")
        error make {msg: $"cargo build failed: ($tail)"}
    }
    # The target directory is whatever the Cargo configuration says, not a fixed path.
    let target_dir = (^cargo metadata --format-version 1 --no-deps --manifest-path $manifest | from json | get target_directory)
    let built = ($target_dir | path join "release" "agent-guard")
    if not ($built | path exists) {
        error make {msg: $"cargo reported success but ($built) does not exist"}
    }

    let bin_dir = ($nu.home-dir | path join ".local" "bin")
    mkdir $bin_dir
    let tmp = ($bin_dir | path join "agent-guard.tmp")
    cp $built $tmp
    ^chmod 755 $tmp
    ^mv -f $tmp ($bin_dir | path join "agent-guard")
    # What `just doctor` compares: a failed build later leaves this stamp behind the sources.
    let stamp = (stamp-path)
    mkdir ($stamp | path dirname)
    source-hash $SOURCE | save --force $stamp
    print $"agent-guard installed: ($bin_dir | path join 'agent-guard')"
}
