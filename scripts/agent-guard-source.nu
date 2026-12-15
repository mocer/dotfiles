# Hash of the sources of tools/agent-guard, shared by agent-guard.nu (writes it after a
# successful install) and doctor.nu (compares it). It must stay the same computation as
# .chezmoitemplates/agent-guard-hash, which makes chezmoi rebuild: the script that builds
# first, then Cargo.toml, Cargo.lock and src/**/*.rs, in sorted order, each file's
# sha256 appended to the previous string, and a sha256 of the whole.

# Where the hash of the last successful build is kept (outside the repository).
export def stamp-path []: nothing -> string {
    $nu.home-dir | path join ".local" "state" "agent-guard" "source.sha256"
}

# The hash of the sources under <root> (the dotfiles source directory).
export def source-hash [root: string]: nothing -> string {
    let crate = ($root | path join "tools" "agent-guard")
    let files = (
        [($crate | path join "Cargo.toml") ($crate | path join "Cargo.lock")]
        | append (glob ($crate | path join "src" "**" "*.rs"))
        | sort
    )
    let seed = (open --raw ($root | path join "scripts" "agent-guard.nu") | hash sha256)
    $files | reduce --fold $seed {|file, acc| $acc + (open --raw $file | hash sha256) } | hash sha256
}
