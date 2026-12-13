# Entry point of `just agent-clean`: remove the temporary files nono left behind.
#
# nono creates `nono-shim-*` (the `open` shim and a 24 MB copy of itself),
# `nono-url-sock-*` (the socket of that shim) and `.nono-<hex>.json` (the capability
# file) in its TMPDIR, and removes them only when it exits normally. Zed ends the
# agent by killing its process group, so every session used to leave them in
# ~/.cache/agent-tmp. Since agent-run.nu gives each launch ~/.cache/nono-run/<pid>
# (AGENT_RUN_NONO_TMP), new leftovers are the directories of dead pids there, which
# the next launch removes by itself; this recipe cleans what the old layout left
# and what is still there.
#
# Dry run by default: it lists what it would remove and the space it frees.
# `--apply` removes it. It refuses while any `nono` process runs (a leftover has no
# owner to ask: only "nothing runs" proves it is stale) and when it cannot list
# processes. Only the names above are touched; symbolic links are reported and left.
#
# `--caches` adds the three caches of the agent, whole directories: ~/.cache/sccache-agent,
# ~/.cache/cargo-target-agent and ~/.cache/cargo-home-agent (its CARGO_HOME). The
# next session rebuilds them: the first build downloads the crates again and
# compiles without sccache hits. With `--apply` it first stops the agent's sccache
# server (port 4227; nothing runs, so this is a safety net) and says so. Never touched:
# ~/.cargo, ~/.rustup, ~/.cache/sccache and ~/.cargo/target (yours).
# macOS and Linux.

const STALE_TMP_DIR = '^nono-(shim|url-sock)-[A-Za-z0-9]+$'
const STALE_CAP_FILE = '^\.nono-[0-9a-f]{16}\.json$'
const AGENT_CACHES = ["sccache-agent" "cargo-target-agent" "cargo-home-agent"]
const AGENT_SCCACHE_PORT = "4227"

def main [
    --apply   # remove the files (default: only list them)
    --caches  # also the agent caches: sccache-agent, cargo-target-agent, cargo-home-agent
]: nothing -> table {
    if $nu.os-info.name == "windows" {
        error make {msg: "agent-clean: nono has no Windows version, nothing to clean"}
    }
    let running = (nono-processes)
    if ($running | is-not-empty) {
        error make {msg: $"agent-clean: nono is running \(pid ($running | str join ', ')\): close the agents \(Zed\) first, then run it again"}
    }

    let tmp = ($nu.home-dir | path join ".cache" "agent-tmp")
    let run = ($nu.home-dir | path join ".cache" "nono-run")
    let found = (candidates $tmp $run ($nu.home-dir | path join ".cache") $caches)
    let sized = ($found | each {|c| $c | upsert kb (if $c.action == "remove" { size-kb $c.path } else { 0 }) })
    # `append 0`: `math sum` fails on an empty list, and nothing to remove is a normal answer.
    let total_kb = ($sized | where action == "remove" | get kb | append 0 | math sum)

    if $apply {
        if ($sized | where kind == "agent-cache" | where action == "remove" | is-not-empty) { stop-agent-sccache }
        for c in ($sized | where action == "remove") { rm --recursive --force $c.path }
    }
    let verb = (if $apply { "removed" } else { "would remove" })
    let count = ($sized | where action == "remove" | length)
    print -e $"agent-clean: ($verb) ($count) item\(s), ($total_kb / 1024 | math round --precision 1) MB"
    if not $apply and $count > 0 {
        let flags = (if $caches { "--caches --apply" } else { "--apply" })
        print -e $"agent-clean: nothing was removed; run `just agent-clean ($flags)`"
    }
    let skipped = ($sized | where action == "skip")
    if ($skipped | is-not-empty) { print -e $"agent-clean: ($skipped | length) symbolic link\(s) left alone" }
    $sized | select action kind path kb
}

# Pids of the running nono processes. An error when ps cannot answer: nothing may be
# removed on a guess.
def nono-processes []: nothing -> list<string> {
    let r = (try { do { ^ps -axo pid=,comm= } | complete } catch {|e| {exit_code: 127, stdout: "", stderr: $e.msg} })
    if $r.exit_code != 0 {
        error make {msg: $"agent-clean: cannot list the processes, refusing to remove anything: ($r.stderr | str trim)"}
    }
    $r.stdout | lines
    | parse --regex '^\s*(?<pid>\d+)\s+(?<comm>.+)$'
    | where {|p| ($p.comm | path basename) == "nono" }
    | get pid
}

def candidates [tmp: string, run: string, cache_root: string, caches: bool]: nothing -> table {
    let legacy = (if ($tmp | path exists) {
        ls --all --full-paths $tmp
        | each {|e|
            let name = ($e.name | path basename)
            let kind = (if $name =~ $STALE_TMP_DIR { "temp-dir" } else if $name =~ $STALE_CAP_FILE { "cap-file" } else { null })
            if $kind == null { null } else if $e.type == "symlink" {
                {action: "skip", kind: $kind, path: $e.name}
            } else if ($kind == "temp-dir" and $e.type == dir) or ($kind == "cap-file" and $e.type == file) {
                {action: "remove", kind: $kind, path: $e.name}
            }
        }
        | compact
    } else { [] })
    # Nothing runs (checked by the caller), so every launch directory is a leftover.
    let launches = (if ($run | path exists) {
        ls --all --full-paths $run
        | where {|e| ($e.name | path basename) =~ '^\d+$' }
        | each {|e| {action: (if $e.type == "symlink" { "skip" } else { "remove" }), kind: "launch-dir", path: $e.name} }
    } else { [] })
    $legacy | append $launches | append (if $caches { agent-caches $cache_root } else { [] })
}

# The agent caches that exist, whole directories (a symbolic link is reported and left).
def agent-caches [cache_root: string]: nothing -> table {
    $AGENT_CACHES | each {|name|
        let path = ($cache_root | path join $name)
        let kind = ($path | path type | default "")
        if $kind == "symlink" {
            {action: "skip", kind: "agent-cache", path: $path}
        } else if $kind == "dir" {
            {action: "remove", kind: "agent-cache", path: $path}
        }
    } | compact
}

# Nothing runs (checked before), so the agent's sccache server should not either; stop
# it anyway, on its own port, so no server keeps writing into a cache being removed.
def stop-agent-sccache []: nothing -> nothing {
    let link = ($nu.home-dir | path join ".local" "bin" "sccache")
    let sccache = (if ($link | path exists) { $link } else { which sccache | get -o 0.path | default "" })
    if ($sccache | is-empty) {
        print -e "agent-clean: sccache not found, no server to stop"
        return
    }
    let r = (with-env {SCCACHE_SERVER_PORT: $AGENT_SCCACHE_PORT} {
        try { do { ^$sccache --stop-server } | complete } catch {|e| {exit_code: 127, stdout: "", stderr: $e.msg} }
    })
    if $r.exit_code == 0 {
        print -e $"agent-clean: stopped the agent sccache server on port ($AGENT_SCCACHE_PORT)"
    } else {
        print -e $"agent-clean: no agent sccache server answered on port ($AGENT_SCCACHE_PORT) \(nothing to stop\)"
    }
}

def size-kb [path: string]: nothing -> int {
    let r = (do { ^du -sk $path } | complete)
    if $r.exit_code == 0 { $r.stdout | split row "\t" | first | into int } else { 0 }
}
