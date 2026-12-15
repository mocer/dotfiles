# Entry point of `just test-agent`: regression tests of the agent launcher
# environment (sccache) and of `agent-audit` (reviewed baseline).
#
# Everything runs in a temporary directory: HOME of every child process is a
# fixture, chezmoi is a stub that logs its calls, and no sccache server is
# started or stopped (agent-env only returns a record). The real reviewed marker
# (~/.local/state/agent-audit) is never read or written.
#
# Safe inside nono: nothing here needs more than the temporary directory and the
# repository. The sandbox guard of `--mark-reviewed` is tested as it is (the
# variable is set, nothing is bypassed). What needs a person at a terminal outside
# the sandbox (the confirmation prompt, the real marking) is not run here: see
# the README, "Reviewed baseline".
# macOS and Linux only: the fixture uses a POSIX shell stub.

const ROOT = (path self | path dirname | path dirname)
const LAUNCHER = ($ROOT | path join "dot_local" "bin" "executable_agent-run.nu")
const CREDS = ($ROOT | path join "dot_local" "bin" "executable_agent-creds.nu")
const CLEAN = ($ROOT | path join "scripts" "agent-clean.nu")
const AWS_CONFIG_TMPL = ($ROOT | path join "dot_config" "nono" "aws-config.tmpl")
const FUNCTIONS = ($ROOT | path join ".chezmoitemplates" "nushell" "autoload" "functions.nu")

def main [
    --only: string = ""  # run only the cases whose name matches this regular expression
]: nothing -> nothing {
    if $nu.os-info.name == "windows" {
        print -e "test-agent: skipped on Windows (POSIX shell stub, no sandbox)"
        return
    }
    let work = (mktemp --directory | path expand)
    # agent-guard starts every background process of the tests (no shell does) and runs
    # the credential helper: build it once, fail loudly.
    let guard = (try { build-guard } catch {|e| rm --recursive --force $work; error make {msg: $e.msg} })
    let results = (try { run-all $work $only $guard } catch {|e| rm --recursive --force $work; error make {msg: $e.msg} })
    chmod-writable $work
    rm --recursive --force $work

    for r in $results {
        print $"(if $r.ok { 'ok  ' } else { 'FAIL' })  ($r.name)(if $r.ok { '' } else { ': ' + $r.detail })"
    }
    let failed = ($results | where ok == false | length)
    if $failed > 0 {
        print -e $"\n($failed) of ($results | length) test\(s\) failed."
        exit 1
    }
    print $"\nAll ($results | length) tests passed."
}

# Some cases remove the write permission of a directory.
def chmod-writable [dir: string]: nothing -> nothing {
    ^chmod -R u+rwx $dir | complete | ignore
}

def run-all [work: string, only: string, guard: string]: nothing -> table {
    let bin = ($work | path join "bin")
    mkdir $bin
    write-stub $bin

    mut results = []
    for case in (cases | where {|c| $c.name =~ $only }) {
        let ctx = (fixture $work $bin $case.name $guard)
        let outcome = (try { do $case.run $ctx; null } catch {|e| $e.msg })
        reap $ctx
        $results = ($results | append {name: $case.name, ok: ($outcome == null), detail: ($outcome | default "")})
    }
    $results
}

# Build tools/agent-guard (release, locked); the binary is in the target directory Cargo reports.
def build-guard []: nothing -> string {
    let manifest = ($ROOT | path join "tools" "agent-guard" "Cargo.toml")
    let build = (^cargo build --release --locked --manifest-path $manifest | complete)
    if $build.exit_code != 0 {
        error make {msg: $"agent-guard does not build, the credential tests cannot run: ($build.stderr | ansi strip | lines | last 5 | str join ' / ')"}
    }
    let target = (^cargo metadata --format-version 1 --no-deps --manifest-path $manifest | from json | get target_directory)
    let bin = ($target | path join "release" "agent-guard")
    if not ($bin | path exists) { error make {msg: $"agent-guard built but ($bin) is missing"} }
    $bin
}

# chezmoi stub: source-path answers FAKE_SOURCE, verify exits FAKE_VERIFY_EXIT,
# every call is logged so a test can tell whether chezmoi ran at all.
def write-stub [bin: string]: nothing -> nothing {
    "#!/bin/sh\necho \"$@\" >> \"$FAKE_LOG\"\ncase \"$1\" in\n  source-path) echo \"$FAKE_SOURCE\" ;;\n  verify) exit \"${FAKE_VERIFY_EXIT:-1}\" ;;\n  status) echo ' M .claude/settings.json' ;;\nesac\n"
    | save --force ($bin | path join "chezmoi")
    ^chmod +x ($bin | path join "chezmoi")
}

# ── Fixture ──────────────────────────────────────────────────────────

# A dotfiles-like repository (one commit on main), a home and the chezmoi stub.
def fixture [work: string, bin: string, name: string, guard: string]: nothing -> record {
    let dir = ($work | path join ($name | str replace --all --regex '[^a-zA-Z0-9]+' '-'))
    let source = ($dir | path join "source")
    let home = ($dir | path join "home")
    mkdir $source ($home | path join ".claude")
    let ctx = {source: ($source | path expand), home: ($home | path expand), bin: $bin, log: ($dir | path join "chezmoi.log"), guard: $guard}
    "" | save --force $ctx.log
    mkdir ($ctx.home | path join ".local" "bin")
    cp $guard ($ctx.home | path join ".local" "bin" "agent-guard")
    g $ctx.source init --quiet --initial-branch main
    g $ctx.source config user.name tester
    g $ctx.source config user.email tester@example.com
    g $ctx.source config commit.gpgsign "false"
    put $ctx "README.md" "dotfiles\n"
    put $ctx "dot_claude/settings.json" "{}\n"
    put $ctx "dot_cargo/config.toml.tmpl" "# a comment that says output and secret\n[env]\nX = {{ .x | toJson }}\n"
    commit $ctx "initial"
    $ctx
}

def --wrapped g [dir: string, ...args: string]: nothing -> string {
    let r = (do { ^git -C $dir ...$args } | complete)
    if $r.exit_code != 0 { error make {msg: $"git ($args | str join ' ') failed: ($r.stderr | str trim)"} }
    $r.stdout | str trim
}

def put [ctx: record, file: string, text: string]: nothing -> nothing {
    mkdir ($ctx.source | path join $file | path dirname)
    $text | save --force ($ctx.source | path join $file)
}

def commit [ctx: record, message: string]: nothing -> nothing {
    g $ctx.source add --all
    g $ctx.source commit --quiet --message $message | ignore
}

def head-sha [ctx: record]: nothing -> string { g $ctx.source rev-parse HEAD }

# Run Nushell code that has the functions of agent-audit loaded, in the fixture:
# HOME, PATH (the chezmoi stub) and Git configuration are the fixture's.
def nu-in [ctx: record, code: string, --env-extra: record = {}]: nothing -> record {
    with-env ({
        HOME: $ctx.home
        PATH: ($env.PATH | prepend $ctx.bin)
        FAKE_SOURCE: $ctx.source
        FAKE_LOG: $ctx.log
        GIT_CONFIG_GLOBAL: "/dev/null"
        GIT_CONFIG_NOSYSTEM: "1"
    } | merge $env_extra) {
        cd $ctx.source
        # stdin is a pipe: a terminal would make the confirmation prompt wait.
        "" | ^nu --no-config-file -c $"source '($FUNCTIONS)'; ($code)" | complete
    }
}

# Rows of `agent-audit` as "kind: item" strings.
def audit [ctx: record, --env-extra: record = {}]: nothing -> list<string> {
    let r = (nu-in $ctx 'agent-audit | to json' --env-extra $env_extra)
    if $r.exit_code != 0 { error make {msg: $"agent-audit failed: ($r.stderr | str trim)"} }
    $r.stdout | from json | each {|row| $"($row.kind): ($row.item)" }
}

# Record HEAD as reviewed through the helpers (the same code `--mark-reviewed`
# runs after its guards), into the fixture's home.
def mark [ctx: record]: nothing -> nothing {
    let r = (nu-in $ctx $"let m = \(audit-mark-prepare '($ctx.source)'\); audit-mark-write '($ctx.source)' $m | ignore")
    if $r.exit_code != 0 { error make {msg: $"marking failed: ($r.stderr | str trim)"} }
}

def marker-path [ctx: record]: nothing -> string {
    $ctx.home | path join ".local" "state" "agent-audit" $"($ctx.source | hash sha256).json"
}

def write-marker [ctx: record, text: string]: nothing -> nothing {
    mkdir ($ctx.home | path join ".local" "state" "agent-audit")
    $text | save --force (marker-path $ctx)
}

def chezmoi-calls [ctx: record]: nothing -> list<string> {
    open --raw $ctx.log | lines | where {|l| $l | is-not-empty }
}

def expect [ok: bool, message: string]: nothing -> nothing {
    if not $ok { error make {msg: $message} }
}

def has-row [rows: list<string>, pattern: string]: nothing -> bool {
    $rows | any {|r| $r =~ $pattern }
}

# ── Credential renewal (synthetic credentials only) ──────────────────

# Synthetic credentials in the format of the helper. The values are recognisable so
# a test can look for them in output that must not contain them.
def creds-json [n: int, life: duration]: nothing -> string {
    let expiration = ((date now) + $life | date to-timezone UTC | format date "%Y-%m-%dT%H:%M:%SZ")
    {Version: 1, AccessKeyId: $"AKIATEST($n)", SecretAccessKey: $"SECRETTEST($n)", SessionToken: $"TOKENTEST($n)", Expiration: $expiration} | to json --raw
}

# The interpreter line of the fake programs of the tests (stubs): /bin/sh, or the shell
# in TEST_SH, so that the whole suite can be run under a strict POSIX shell (dash).
def sh-bang []: string -> string {
    $in | str replace --regex '^#!/bin/sh' $"#!($env.TEST_SH? | default '/bin/sh')"
}

# A credential helper stub and ~/.aws/config of the fixture. Each call answers the
# next response ("HANG" never answers and records its pid in queue/hang-pid-<call>,
# "SLOW <response>" answers after 3 s, "FAIL" exits 1, anything else is printed as it is); the last one is
# repeated. The number of calls is in helper/queue/n.
def setup-helper [ctx: record, responses: list<string>]: nothing -> nothing {
    let dir = ($ctx.home | path join "helper")
    let queue = ($dir | path join "queue")
    mkdir $queue ($ctx.home | path join ".aws")
    for r in ($responses | enumerate) { $r.item | save --force ($queue | path join ($r.index + 1 | into string)) }
    $responses | last | save --force ($queue | path join "last")
    r##'#!/bin/sh
q="$(dirname "$0")/queue"
n=$(cat "$q/n" 2>/dev/null || echo 0)
n=$((n+1))
echo $n > "$q/n"
f="$q/$n"
[ -f "$f" ] || f="$q/last"
r="$(cat "$f")"
case "$r" in "SLOW "*) sleep 3; r="${r#SLOW }" ;; esac
if [ "$r" = HANG ]; then echo $$ > "$q/hang-pid-$n"; exec sleep 61; fi
if [ "$r" = FAIL ]; then echo 'synthetic helper failure: refresh token expired' >&2; exit 1; fi
printf '%s\n' "$r"
'##
    | sh-bang
    | save --force ($dir | path join "helper.sh")
    ^chmod +x ($dir | path join "helper.sh")
    $"[profile claude-code]\nregion = eu-central-1\ncredential_process = ($dir)/helper.sh\n" | save --force ($ctx.home | path join ".aws" "config")
}

# Pids of the helper calls that hung (the stub records them), alive or not.
def hung-pids [ctx: record]: nothing -> list<int> {
    let queue = ($ctx.home | path join "helper" "queue")
    if not ($queue | path exists) { return [] }
    glob ($queue | path join "hang-pid-*") | each {|f| try { open --raw $f | str trim | into int } catch { null } } | compact
}

def helper-calls [ctx: record]: nothing -> int {
    let n = ($ctx.home | path join "helper" "queue" "n")
    if ($n | path exists) { open --raw $n | str trim | into int } else { 0 }
}

def run-creds [ctx: record, ...args: string]: nothing -> record {
    with-env {HOME: $ctx.home} { ^nu --no-config-file $CREDS ...$args | complete }
}

# Start a command in the background (no stdin, output to <home>/bg.log) and return
# its pid. It stays in our process group. Process control goes through agent-guard,
# never through a shell. `reap` kills what a case left running.
def --wrapped spawn-bg [ctx: record, ...argv: string]: nothing -> int {
    let log = ($ctx.home | path join "bg.log")
    let out = (with-env {HOME: $ctx.home} { do { ^$ctx.guard --background --stdout $log --stderr $log -- ...$argv } | complete })
    if $out.exit_code != 0 { error make {msg: $"agent-guard --background failed: ($out.stderr | str trim)"} }
    let pid = ($out.stdout | str trim | into int)
    $"($pid)\n" | save --append ($ctx.home | path join "pids")
    $pid
}

# Direct children of a process (pgrep -P), as pids.
def children [pid: int]: nothing -> list<int> {
    let out = (do { ^pgrep -P ($pid | into string) } | complete)
    if $out.exit_code != 0 { return [] }
    $out.stdout | lines | where {|l| $l | is-not-empty } | each {|l| $l | into int }
}

def reap [ctx: record]: nothing -> nothing {
    let pids = ($ctx.home | path join "pids")
    if ($pids | path exists) {
        for p in (open --raw $pids | lines | where {|l| $l | is-not-empty }) { do { ^kill -9 $p } | complete | ignore }
    }
}

def alive [pid: int]: nothing -> bool {
    (do { ^kill -0 ($pid | into string) } | complete | get exit_code) == 0
}

def wait-until [what: string, cond: closure, timeout: duration = 15sec]: nothing -> any {
    let end = ((date now) + $timeout)
    while (date now) < $end {
        if (do $cond) { return }
        sleep 100ms
    }
    error make {msg: $"timeout waiting for: ($what)"}
}

# The agent of a test: a process that lives until reaped.
def fake-agent [ctx: record]: nothing -> int { spawn-bg $ctx "sleep" "300" }

# Simulate a sleeping machine: freeze the supervisor once its loop runs (it has logged
# its start and planned a tick), wait <total>, resume it.
def sleep-supervisor [pid: int, log: string, total: duration]: nothing -> nothing {
    wait-until "the supervisor loop to run" {|| (try { open --raw $log } catch { "" }) =~ "supervisor started" } 10sec
    sleep 300ms
    ^kill -STOP ($pid | into string)
    sleep $total
    ^kill -CONT ($pid | into string)
}

def session-dir [ctx: record, pid: int]: nothing -> string {
    $ctx.home | path join ".local" "state" "agent-creds" ($pid | into string)
}

def cred-file [ctx: record, pid: int]: nothing -> string { (session-dir $ctx $pid) | path join "credentials.json" }

# Key id in the credentials file of a session, or "" while it is unreadable.
def current-key [ctx: record, pid: int]: nothing -> string {
    try { open (cred-file $ctx $pid) | get AccessKeyId } catch { "" }
}

def mode-of [path: string]: nothing -> string {
    let r = (do { ^stat -f %Lp $path } | complete)
    if $r.exit_code == 0 { $r.stdout | str trim } else { ^stat -c %a $path | str trim }
}

# The launcher and its sibling script under the names they have once installed, a
# `nono` stub at ~/.local/bin/nono, where the launcher finds it (never through PATH)
# (logs its arguments, then runs the command after `--`: no sandbox)
# and an agent that echoes one line of stdin and reports which credentials it got.
# The rendered AWS config uses the real credential_process line of the template.
def launcher-fixture [ctx: record]: nothing -> record {
    let lbin = ($ctx.home | path join "lbin")
    let stubs = ($ctx.home | path join "stubs")
    let repo = ($ctx.home | path join "Repos" "h" "o" "p")
    let nono_bin = ($ctx.home | path join ".local" "bin" "nono")
    mkdir $lbin $stubs $repo ($ctx.home | path join ".config" "nono") ($nono_bin | path dirname)
    cp $LAUNCHER ($lbin | path join "agent-run.nu")
    cp $CREDS ($lbin | path join "agent-creds.nu")
    "#!/bin/sh\necho \"$@\" > \"$FAKE_NONO_LOG\"\nprintf \"%s %s\" \"$$\" \"$TMPDIR\" > \"$FAKE_NONO_LOG.proc\"\nif [ -d \"$CARGO_HOME\" ]; then s=exists; else s=missing; fi\nprintf \"%s %s\" \"$CARGO_HOME\" \"$s\" > \"$FAKE_NONO_LOG.cargo\"\nwhile [ \"$1\" != \"--\" ]; do shift; done\nshift\nexec \"$@\"\n" | sh-bang | save --force $nono_bin
    "#!/bin/sh\nread l\necho \"got:$l\"\nn=0\nif [ -n \"$AGENT_AWS_CREDENTIALS_FILE\" ]; then\n  cp=\"$(sed -n 's/^credential_process = //p' \"$AWS_CONFIG_FILE\")\"\n  n=$(sh -c \"$cp\" | grep -c AKIATEST)\nfi\necho \"creds-file:$n\"\necho \"static-key:$AWS_ACCESS_KEY_ID\"\n" | sh-bang | save --force ($stubs | path join "agent.sh")
    "#!/bin/sh\necho \"tmpdir:$TMPDIR\"\n" | sh-bang | save --force ($stubs | path join "tmp.sh")
    ^chmod +x $nono_bin ($stubs | path join "agent.sh") ($stubs | path join "tmp.sh")
    let line = (open --raw $AWS_CONFIG_TMPL | lines | where {|l| $l starts-with "credential_process = " } | first)
    $"[profile claude-code]\nregion = eu-central-1\n($line)\n" | save --force ($ctx.home | path join ".config" "nono" "aws-config")
    {lbin: $lbin, stubs: $stubs, repo: $repo, nono_bin: $nono_bin, nono_log: ($ctx.home | path join "nono.log"), proc_log: ($ctx.home | path join "nono.log.proc"), cargo_log: ($ctx.home | path join "nono.log.cargo")}
}

def run-launcher [ctx: record, l: record, profile: string, --env-extra: record = {}, --stdin: string = "", --agent: string = "agent.sh"]: nothing -> record {
    let vars = ({
        HOME: $ctx.home
        GHR_ROOT: ($ctx.home | path join "Repos")
        # No sccache on the path: the launcher then never looks at the port of a real server.
        PATH: $"($l.stubs):/usr/bin:/bin"
        FAKE_NONO_LOG: $l.nono_log
        AWS_ACCESS_KEY_ID: ""
        AGENT_AWS_CREDENTIALS_FILE: ""
    } | merge ($env_extra | reject --optional AGENT_RUN_CREDENTIALS))
    # The caller's own mode must not leak into a test: it is removed, and set only
    # when the test asks for one (no mode = the launcher's default).
    let mode = ($env_extra | get --optional AGENT_RUN_CREDENTIALS)
    let assign = (if $mode == null { [] } else { [$"AGENT_RUN_CREDENTIALS=($mode)"] })
    with-env $vars {
        cd $l.repo
        $stdin | ^env -u NONO_CAP_FILE -u AGENT_RUN_CREDENTIALS ...$assign $nu.current-exe --no-config-file ($l.lbin | path join "agent-run.nu") $profile ($l.stubs | path join $agent) | complete
    }
}

# A pid that belonged to a process that has ended.
def dead-pid [ctx: record]: nothing -> int {
    let pid = (spawn-bg $ctx "true")
    wait-until "the short process to end" {|| not (alive $pid) } 5sec
    $pid
}

# agent-clean in the fixture: HOME, and a `ps` stub that lists the given nono
# processes (none by default) or fails.
def run-clean [ctx: record, --ps: string = "", --apply, --caches]: nothing -> record {
    let bin = ($ctx.home | path join "psbin")
    mkdir $bin
    $"#!/bin/sh\n($ps)\n" | sh-bang | save --force ($bin | path join "ps")
    ^chmod +x ($bin | path join "ps")
    let flag = ([(if $apply { "--apply" }) (if $caches { "--caches" })] | compact | str join " ")
    with-env {HOME: $ctx.home, PATH: $"($bin):/usr/bin:/bin"} {
        ^$nu.current-exe --no-config-file -c $"source \"($CLEAN)\"; main ($flag) | to json" | complete
    }
}

# What the old layout, and a crashed session, leave in the fixture home.
def stale-tmp-fixture [ctx: record]: nothing -> record {
    let tmp = ($ctx.home | path join ".cache" "agent-tmp")
    let run = ($ctx.home | path join ".cache" "nono-run")
    let decoy = ($ctx.home | path join "decoy")
    mkdir ($tmp | path join "nono-shim-AbC123") ($tmp | path join "nono-url-sock-Xy9z") ($tmp | path join "nu-mcp") ($run | path join "123456") ($run | path join "notes") $decoy
    "x" | save --force ($tmp | path join "nono-shim-AbC123" "open")
    "x" | save --force ($tmp | path join ".nono-0123456789abcdef.json")
    "x" | save --force ($tmp | path join ".nono-0123456789abcdef.json.agent-test")
    "keep" | save --force ($decoy | path join "precious")
    ^ln -s $decoy ($tmp | path join "nono-shim-Link99")
    {tmp: $tmp, run: $run, decoy: $decoy}
}

# The agent caches, and what is yours and must never be touched, in the fixture home;
# a sccache stub at ~/.local/bin/sccache logs the port and the arguments of each call.
def caches-fixture [ctx: record]: nothing -> record {
    let cache = ($ctx.home | path join ".cache")
    let agent = {
        sccache_agent: ($cache | path join "sccache-agent")
        target: ($cache | path join "cargo-target-agent" "proj-12345678")
        cargo_home: ($cache | path join "cargo-home-agent")
    }
    let yours = {
        sccache: ($cache | path join "sccache")
        registry: ($ctx.home | path join ".cargo" "registry")
        cargo_target: ($ctx.home | path join ".cargo" "target")
        rustup: ($ctx.home | path join ".rustup")
    }
    for d in (($agent | values) | append ($yours | values)) {
        mkdir $d
        "x" | save --force ($d | path join "file")
    }
    mkdir ($ctx.home | path join ".local" "bin")
    let stub = ($ctx.home | path join ".local" "bin" "sccache")
    "#!/bin/sh\necho \"$SCCACHE_SERVER_PORT $*\" >> \"$HOME/sccache.calls\"\n" | sh-bang | save --force $stub
    ^chmod +x $stub
    {agent: $agent, yours: $yours, calls: ($ctx.home | path join "sccache.calls")}
}

def start-supervisor [ctx: record, pid: int, ...flags: string]: nothing -> int {
    let dir = (session-dir $ctx $pid)
    spawn-bg $ctx $nu.current-exe --no-config-file $CREDS supervise $dir ($pid | into string) claude-code ...$flags
}

# ── Cases ────────────────────────────────────────────────────────────

def cases []: nothing -> list<record> {
    [
        # sccache: the launcher environment ---------------------------------
        {name: "sccache: agent limit is 10G, the rest of the agent environment is kept", run: {|ctx|
            let agent = (nu --no-config-file -c $"source '($LAUNCHER)'; agent-env '/home/u' '/home/u/Repos/h/o/proj' | to json" | from json)
            expect ($agent.SCCACHE_CACHE_SIZE == "10G") $"SCCACHE_CACHE_SIZE is ($agent.SCCACHE_CACHE_SIZE)"
            expect ($agent.SCCACHE_DIR == "/home/u/.cache/sccache-agent") $"SCCACHE_DIR is ($agent.SCCACHE_DIR)"
            expect ($agent.SCCACHE_SERVER_PORT == "4227") $"port is ($agent.SCCACHE_SERVER_PORT)"
            expect ($agent.CARGO_TARGET_DIR =~ '^/home/u/\.cache/cargo-target-agent/proj-[0-9a-f]{8}$') $"target is ($agent.CARGO_TARGET_DIR)"
            # cargo clean removes the target dir itself: it must not be the granted directory.
            expect ($agent.CARGO_TARGET_DIR != "/home/u/.cache/cargo-target-agent") "target is the granted directory itself"
            let other = (nu --no-config-file -c $"source '($LAUNCHER)'; agent-env '/home/u' '/home/u/Repos/h/o/other' | get CARGO_TARGET_DIR" | str trim)
            expect ($other != $agent.CARGO_TARGET_DIR) "two projects share a target directory"
            expect ($agent.SCCACHE_IDLE_TIMEOUT == "600") "idle timeout changed"
            expect ($agent.TMPDIR == "/home/u/.cache/agent-tmp") "TMPDIR changed"
        }}
        {name: "sccache: main loads exactly that record before nono starts", run: {|ctx|
            let text = (open --raw $LAUNCHER)
            expect ($text =~ 'load-env \$env_vars') "main does not load the record"
            expect ($text =~ '(?s)load-env \$env_vars.*exec \$nono run') "the environment is not set before nono starts"
            expect (($text | split row 'SCCACHE_CACHE_SIZE' | length) == 3) "SCCACHE_CACHE_SIZE must be set in agent-env only (once, plus its comment)"
        }}
        {name: "sccache: a server is of the project when its directory is the project or below it", run: {|ctx|
            let inside = {|dir, project| nu --no-config-file -c $"source '($LAUNCHER)'; path-inside '($dir)' '($project)' | to json" | from json }
            expect (do $inside "/r/h/o/p" "/r/h/o/p") "same directory is not inside"
            expect (do $inside "/r/h/o/p/crates/x" "/r/h/o/p") "subdirectory is not inside"
            expect (not (do $inside "/r/h/o/p2" "/r/h/o/p")) "a sibling with the same prefix is inside"
            expect (not (do $inside "/r/h/o/q" "/r/h/o/p")) "another project is inside"
            expect (not (do $inside "/r/h/o" "/r/h/o/p")) "a parent is inside"
        }}
        {name: "sccache: the launcher stops a foreign server before nono starts", run: {|ctx|
            let text = (open --raw $LAUNCHER)
            expect ($text =~ '(?s)stop-foreign-sccache \$cwd.*exec \$nono run') "not called before nono starts"
        }}
        {name: "sccache: interactive cache is separate and unchanged (50G default, 4226 never mentioned by the agent)", run: {|ctx|
            let cargo = (open --raw ($ROOT | path join "dot_cargo" "config.toml.tmpl"))
            expect ($cargo =~ 'SCCACHE_DIR = .*"\.cache" "sccache" \|') "interactive SCCACHE_DIR changed"
            expect ($cargo =~ 'default "50G"') "interactive size default changed"
            expect (not ($cargo =~ '10G|sccache-agent|4227')) "agent settings leaked into ~/.cargo/config.toml"
            expect ((open ($ROOT | path join ".chezmoidata.toml") | get sccache_cache_size) == "50G") "data default changed"
            let agent = (nu --no-config-file -c $"source '($LAUNCHER)'; agent-env '/h' '/h/Repos/h/o/proj' | to json" | from json)
            expect ($agent.SCCACHE_DIR != "/h/.cache/sccache" and $agent.CARGO_TARGET_DIR != "/h/.cargo/target") "agent shares a directory"
            expect ($agent.SCCACHE_SERVER_PORT != "4226") "agent shares the interactive port"
            expect (($agent | columns | where {|c| $c =~ '^SCCACHE' } | sort) == ["SCCACHE_CACHE_SIZE" "SCCACHE_DIR" "SCCACHE_IDLE_TIMEOUT" "SCCACHE_SERVER_PORT"]) "unexpected SCCACHE variables"
        }}

        # credential renewal: synthetic credentials, fake agent, no sandbox, no AWS ---
        {name: "creds C1: first credentials are published (file 600, directory 700) and nothing is printed", run: {|ctx|
            setup-helper $ctx [(creds-json 1 1hr)]
            let agent = (fake-agent $ctx)
            let r = (run-creds $ctx start claude-code ($agent | into string))
            expect ($r.exit_code == 0) $"start failed: ($r.stderr)"
            let secrets = '(AKIATEST|SECRETTEST|TOKENTEST)'
            expect (not (($r.stdout + $r.stderr) =~ $secrets)) "start printed a credential"
            let file = (cred-file $ctx $agent)
            expect (($r.stdout | from json | get file) == $file) "the file path is not reported"
            expect ((mode-of $file) == "600") $"file mode is (mode-of $file)"
            expect ((mode-of (session-dir $ctx $agent)) == "700") "directory mode is not 700"
            let doc = (open --raw $file | from json)
            expect ($doc.Version == 1 and $doc.AccessKeyId == "AKIATEST1") "the file does not hold the credentials"
            expect (($doc | columns | sort) == ["AccessKeyId" "Expiration" "SecretAccessKey" "SessionToken" "Version"]) "unexpected fields in the file"
        }}
        {name: "creds C2/C7: the helper fails (refresh token unavailable): controlled failure, nothing created", run: {|ctx|
            setup-helper $ctx ["FAIL"]
            let agent = (fake-agent $ctx)
            let r = (run-creds $ctx start claude-code ($agent | into string))
            expect ($r.exit_code == 1) $"exit code is ($r.exit_code)"
            expect ($r.stderr =~ 'credential helper failed') "no explanation"
            expect ($r.stderr =~ 'refresh token expired') "the helper's own message is not shown"
            expect (not ($ctx.home | path join ".local" "state" "agent-creds" | path exists)) "a session was created"
        }}
        {name: "creds C3: unusable helper output (not JSON, missing field, bad or past Expiration): nothing starts", run: {|ctx|
            let agent = (fake-agent $ctx)
            let bad = [
                "this is not json"
                ((creds-json 1 1hr | from json | reject SessionToken) | to json --raw)
                ((creds-json 1 1hr | from json | upsert Expiration "tomorrow-ish") | to json --raw)
                (creds-json 1 (-1min))
            ]
            for text in $bad {
                setup-helper $ctx [$text]
                let r = (run-creds $ctx start claude-code ($agent | into string))
                expect ($r.exit_code == 1) $"exit ($r.exit_code) for: ($text | str substring 0..20)"
                expect (not (($r.stdout + $r.stderr) =~ 'SECRETTEST|TOKENTEST')) "a credential was printed"
                expect (not (session-dir $ctx $agent | path exists)) "a session was created"
            }
        }}
        {name: "creds C4: renewal is scheduled from the Expiration, before it", run: {|ctx|
            # Expires in 8 s, lead 5 s: due after about 3 s, and well before 8 s.
            setup-helper $ctx [(creds-json 1 8sec) (creds-json 2 1hr)]
            let agent = (fake-agent $ctx)
            expect ((run-creds $ctx start claude-code ($agent | into string)).exit_code == 0) "start failed"
            let t0 = (date now)
            start-supervisor $ctx $agent "--lead" "5sec" "--step" "100ms" | ignore
            wait-until "the second credentials" {|| (current-key $ctx $agent) == "AKIATEST2" } 7sec
            let took = ((date now) - $t0)
            expect ($took > 1.5sec) $"renewed after ($took): not scheduled by the Expiration"
            expect ($took < 7sec) $"renewed after ($took): not before the expiry"
            expect ((helper-calls $ctx) == 2) $"helper called ((helper-calls $ctx)) times"
        }}
        {name: "creds C5: the file is replaced atomically (always complete JSON while it is renewed)", run: {|ctx|
            # Lead longer than any validity: always due, one renewal every ~step.
            let responses = (1..120 | each {|n| creds-json $n (59min + ($n * 1sec)) })
            setup-helper $ctx $responses
            let agent = (fake-agent $ctx)
            expect ((run-creds $ctx start claude-code ($agent | into string)).exit_code == 0) "start failed"
            start-supervisor $ctx $agent "--lead" "2hr" "--step" "50ms" | ignore
            wait-until "the first renewal" {|| (current-key $ctx $agent) != "AKIATEST1" } 10sec
            let file = (cred-file $ctx $agent)
            let reads = (1..300 | each {|_|
                sleep 10ms
                try {
                    let d = (open --raw $file | from json)
                    if $d.SessionToken == null or $d.Expiration == null { "" } else { $d.AccessKeyId }
                } catch { "" }
            })
            let broken = ($reads | where {|k| $k == "" } | length)
            expect ($broken == 0) $"($broken) reads saw a missing or partial file"
            expect (($reads | uniq | length) > 2) "the file was not replaced during the reads"
        }}
        {name: "creds C6: temporary helper failures are retried and the file is never corrupted", run: {|ctx|
            setup-helper $ctx [(creds-json 1 6sec) "FAIL" "FAIL" (creds-json 4 1hr)]
            let agent = (fake-agent $ctx)
            expect ((run-creds $ctx start claude-code ($agent | into string)).exit_code == 0) "start failed"
            let before = (open --raw (cred-file $ctx $agent))
            start-supervisor $ctx $agent "--lead" "5sec" "--step" "50ms" "--backoff" "300ms" | ignore
            mut seen_bad = false
            let end = ((date now) + 12sec)
            while (current-key $ctx $agent) != "AKIATEST4" and (date now) < $end {
                if (try { open --raw (cred-file $ctx $agent) | from json | get AccessKeyId; false } catch { true }) { $seen_bad = true }
                sleep 50ms
            }
            expect (not $seen_bad) "the file was unreadable during the failures"
            expect ((current-key $ctx $agent) == "AKIATEST4") "the supervisor did not recover"
            expect ((helper-calls $ctx) == 4) $"helper called ((helper-calls $ctx)) times: failures not retried once each"
            expect ($before =~ 'AKIATEST1') "fixture"
        }}
        {name: "creds C6: retries are bounded: the supervisor gives up and leaves no credentials", run: {|ctx|
            # Failures before the expiry never stop the supervisor: it gives up only
            # after the expiry (+ grace) and `--attempts` failed renewals since then.
            setup-helper $ctx [(creds-json 1 3sec) "FAIL"]
            let agent = (fake-agent $ctx)
            expect ((run-creds $ctx start claude-code ($agent | into string)).exit_code == 0) "start failed"
            let sup = (start-supervisor $ctx $agent "--lead" "5sec" "--step" "50ms" "--backoff" "100ms" "--attempts" "3" "--grace" "0sec")
            wait-until "the supervisor to stop" {|| not (alive $sup) } 15sec
            # 1 start, the failures before the 3 s expiry (backoff 100 ms, 200 ms, then 300 ms),
            # 3 after it: bounded from both sides.
            let calls = (helper-calls $ctx)
            expect ($calls >= 4 and $calls <= 25) $"helper called ($calls) times, expected 4 to 25"
            expect (not (session-dir $ctx $agent | path exists)) "credentials were left behind"
            # The reason survives the directory, without a credential, and status shows it.
            let kept = ($ctx.home | path join ".local" "state" "agent-creds" "last-failure.log")
            expect ($kept | path exists) "the log of the failure was not kept"
            expect ((open --raw $kept) =~ "gave up after 3 attempts since the expiry") "the reason is not in the kept log"
            let s = (run-creds $ctx status)
            expect ($s.stderr =~ "last failure" and $s.stderr =~ "refresh token expired") $"status does not show it: ($s.stderr)"
            expect (not (((open --raw $kept) + $s.stderr) =~ "AKIATEST|SECRETTEST|TOKENTEST")) "a credential in the failure log"
        }}
        {name: "creds C10: after a simulated sleep past expiry + grace the supervisor renews at the first tick", run: {|ctx|
            setup-helper $ctx [(creds-json 1 3sec) (creds-json 2 1hr)]
            let agent = (fake-agent $ctx)
            expect ((run-creds $ctx start claude-code ($agent | into string)).exit_code == 0) "start failed"
            let sup = (start-supervisor $ctx $agent "--lead" "1sec" "--step" "100ms" "--grace" "1sec")
            sleep-supervisor $sup (session-dir $ctx $agent | path join "supervisor.log") 6sec
            wait-until "the new credentials after the wake" {|| (current-key $ctx $agent) == "AKIATEST2" } 5sec
            expect (alive $sup) "the supervisor stopped instead of renewing"
            expect ((helper-calls $ctx) == 2) $"helper called ((helper-calls $ctx)) times"
            let log = (open --raw (session-dir $ctx $agent | path join "supervisor.log"))
            expect (($log | lines | where {|l| $l =~ 'expired .* ago .*renewing now' } | length) == 1) $"the expired line is not there exactly once: ($log)"
            expect ($log =~ 'machine asleep') "a real suspension is not called a sleep"
            expect ($log =~ "renewed, new credentials expire") "no renewed line"
            expect (not ($log =~ "AKIATEST|SECRETTEST|TOKENTEST")) "a credential in the log"
        }}
        {name: "creds C11: after a simulated sleep, a failing helper is retried a bounded number of times, then the supervisor gives up", run: {|ctx|
            setup-helper $ctx [(creds-json 1 3sec) "FAIL"]
            let agent = (fake-agent $ctx)
            expect ((run-creds $ctx start claude-code ($agent | into string)).exit_code == 0) "start failed"
            let sup = (start-supervisor $ctx $agent "--lead" "1sec" "--step" "100ms" "--grace" "1sec" "--backoff" "100ms" "--attempts" "3")
            sleep-supervisor $sup (session-dir $ctx $agent | path join "supervisor.log") 6sec
            wait-until "the supervisor to give up" {|| not (alive $sup) } 10sec
            expect ((helper-calls $ctx) == 4) $"helper called ((helper-calls $ctx)) times, expected 1 start + 3 attempts"
            expect (not (session-dir $ctx $agent | path exists)) "credentials were left behind"
            let kept = ($ctx.home | path join ".local" "state" "agent-creds" "last-failure.log")
            let text = (open --raw $kept)
            expect ($text =~ "gave up after 3 attempts since the expiry") $"the attempts are not named: ($text)"
            expect ($text =~ "refresh token expired") "the helper's message is not in the log"
            expect ($text =~ 'expired .* ago \(machine asleep\?\)') "no expired line saying the machine slept"
            expect (not ($text =~ "AKIATEST|SECRETTEST|TOKENTEST")) "a credential in the failure log"
        }}
        {name: "creds C12b: after a simulated sleep, a helper that keeps returning the expired cached credentials is bounded too", run: {|ctx|
            setup-helper $ctx [(creds-json 1 3sec) (creds-json 9 (-1min))]
            let agent = (fake-agent $ctx)
            expect ((run-creds $ctx start claude-code ($agent | into string)).exit_code == 0) "start failed"
            let sup = (start-supervisor $ctx $agent "--lead" "1sec" "--step" "100ms" "--grace" "1sec" "--backoff" "100ms" "--attempts" "3")
            sleep-supervisor $sup (session-dir $ctx $agent | path join "supervisor.log") 6sec
            wait-until "the supervisor to give up" {|| not (alive $sup) } 10sec
            expect ((helper-calls $ctx) == 4) $"helper called ((helper-calls $ctx)) times, expected 1 start + 3 attempts"
            expect (not (session-dir $ctx $agent | path exists)) "credentials were left behind"
            let text = (open --raw ($ctx.home | path join ".local" "state" "agent-creds" "last-failure.log"))
            expect ($text =~ "gave up after 3 attempts since the expiry" and $text =~ "already expired") $"reason: ($text)"
            expect (not ($text =~ "AKIATEST|SECRETTEST|TOKENTEST")) "a credential in the failure log"
        }}
        {name: "creds C13: a helper that never answers is stopped after --helper-timeout, counted as a failed attempt, and bounded", run: {|ctx|
            setup-helper $ctx [(creds-json 1 3sec) "HANG"]
            let agent = (fake-agent $ctx)
            expect ((run-creds $ctx start claude-code ($agent | into string)).exit_code == 0) "start failed"
            let sup = (start-supervisor $ctx $agent "--lead" "5sec" "--step" "50ms" "--backoff" "100ms" "--attempts" "2" "--grace" "0sec" "--helper-timeout" "500ms")
            wait-until "the supervisor to give up" {|| not (alive $sup) } 25sec
            let text = (open --raw ($ctx.home | path join ".local" "state" "agent-creds" "last-failure.log"))
            expect ((helper-calls $ctx) >= 3) $"helper called ((helper-calls $ctx)) times: ($text)"
            expect ($text =~ "did not answer within") $"the timeout is not in the log: ($text)"
            expect ($text =~ "gave up after 2 attempts since the expiry") $"reason: ($text)"
            expect (not (session-dir $ctx $agent | path exists)) "credentials were left behind"
            let hung = (hung-pids $ctx)
            expect (($hung | length) >= 3) $"the helper did not hang as planned: ($hung)"
            for p in $hung { wait-until $"the hung helper ($p) to be gone" {|| not (alive $p) } 5sec }
        }}
        {name: "creds C14: the agent dies while the helper hangs: the helper is stopped, the supervisor ends, no failure is logged", run: {|ctx|
            setup-helper $ctx [(creds-json 1 1hr) "HANG"]
            let agent = (fake-agent $ctx)
            expect ((run-creds $ctx start claude-code ($agent | into string)).exit_code == 0) "start failed"
            # Lead longer than the validity: the first tick calls the helper.
            let sup = (start-supervisor $ctx $agent "--lead" "2hr" "--step" "50ms" "--helper-timeout" "0sec")
            wait-until "the helper to hang" {|| (hung-pids $ctx | is-not-empty) } 10sec
            let hung = (hung-pids $ctx)
            let log = (session-dir $ctx $agent | path join "supervisor.log")
            ^kill -9 ($agent | into string)
            mut seen = ""
            let end = ((date now) + 10sec)
            while (alive $sup) and (date now) < $end {
                let now_text = (try { open --raw $log } catch { "" })
                if $now_text != "" { $seen = $now_text }
                sleep 10ms
            }
            expect (not (alive $sup)) "the supervisor did not end with the agent"
            expect (not ($seen =~ "renewal failed")) $"a failure was logged: ($seen)"
            expect (not ($ctx.home | path join ".local" "state" "agent-creds" "last-failure.log" | path exists)) "the supervisor gave up instead of ending with the agent"
            for p in $hung { wait-until $"the hung helper ($p) to be gone" {|| not (alive $p) } 5sec }
        }}
        {name: "creds C15: without agent-guard one warning is logged and renewal still works", run: {|ctx|
            rm ($ctx.home | path join ".local" "bin" "agent-guard")
            setup-helper $ctx [(creds-json 1 3sec) (creds-json 2 1hr)]
            let agent = (fake-agent $ctx)
            expect ((run-creds $ctx start claude-code ($agent | into string)).exit_code == 0) "start failed"
            let sup = (start-supervisor $ctx $agent "--lead" "2sec" "--step" "100ms")
            wait-until "the new credentials" {|| (current-key $ctx $agent) == "AKIATEST2" } 8sec
            expect (alive $sup) "the supervisor stopped"
            let log = (open --raw (session-dir $ctx $agent | path join "supervisor.log"))
            expect (($log | lines | where {|l| $l =~ "agent-guard missing" } | length) == 1) $"expected one warning: ($log)"
        }}
        {name: "creds C16: an expiry that passes during a slow successful call is not a sleep", run: {|ctx|
            setup-helper $ctx [(creds-json 1 2sec) $"SLOW (creds-json 2 1hr)"]
            let agent = (fake-agent $ctx)
            expect ((run-creds $ctx start claude-code ($agent | into string)).exit_code == 0) "start failed"
            start-supervisor $ctx $agent "--lead" "1sec" "--step" "100ms" | ignore
            wait-until "the new credentials" {|| (current-key $ctx $agent) == "AKIATEST2" } 10sec
            let log = (open --raw (session-dir $ctx $agent | path join "supervisor.log"))
            expect (not ($log =~ "machine asleep")) $"a slow call was taken for a sleep: ($log)"
        }}
        {name: "creds C17: a slow failing call across the expiry counts as an attempt since the expiry and is not a sleep", run: {|ctx|
            setup-helper $ctx [(creds-json 1 2sec) "SLOW FAIL" (creds-json 3 1hr)]
            let agent = (fake-agent $ctx)
            expect ((run-creds $ctx start claude-code ($agent | into string)).exit_code == 0) "start failed"
            start-supervisor $ctx $agent "--lead" "1sec" "--step" "100ms" "--backoff" "100ms" | ignore
            wait-until "the third credentials" {|| (current-key $ctx $agent) == "AKIATEST3" } 12sec
            let log = (open --raw (session-dir $ctx $agent | path join "supervisor.log"))
            expect ($log =~ 'renewal failed \(attempt 1/6 since the expiry\)') $"the call that ended after the expiry is not an attempt since it: ($log)"
            expect ($log =~ 'credentials expired .* ago, renewing now') $"no expired line: ($log)"
            expect (not ($log =~ "machine asleep")) $"a slow call was taken for a sleep: ($log)"
        }}
        {name: "creds C18: SIGKILL to the supervisor's process group (as Zed ends an agent) does not leave the helper running", run: {|ctx|
            setup-helper $ctx [(creds-json 1 1hr) "HANG"]
            let agent = (fake-agent $ctx)
            expect ((run-creds $ctx start claude-code ($agent | into string)).exit_code == 0) "start failed"
            # agent-guard as the launcher: the supervisor leads a process group of its own,
            # as under Zed. A Nushell script is the live parent of that guard (a guard whose
            # parent is already gone refuses to start the program) and stays out of the group.
            let dir = (session-dir $ctx $agent)
            let launcher = ($ctx.home | path join "launch.nu")
            "def --wrapped main [guard: string, ...args: string] { ^$guard -- ...$args }\n" | save --force $launcher
            let outer = (spawn-bg $ctx $nu.current-exe --no-config-file $launcher $ctx.guard $nu.current-exe --no-config-file $CREDS supervise $dir ($agent | into string) claude-code "--lead" "2hr" "--step" "50ms" "--helper-timeout" "0sec")
            wait-until "the supervisor to start" {|| (children $outer | each {|g| children $g } | flatten | is-not-empty) } 10sec
            let sup = (children $outer | each {|g| children $g } | flatten | first)
            wait-until "the helper to hang" {|| (hung-pids $ctx | is-not-empty) } 10sec
            let hung = (hung-pids $ctx)
            # The guard of the helper left the supervisor's group at startup: only the
            # supervisor dies here (the outer guard's exit code does not matter).
            ^kill -KILL -- $"-($sup)"
            wait-until "the supervisor to die" {|| not (alive $sup) } 5sec
            for p in $hung { wait-until $"the hung helper ($p) to be stopped by the guard" {|| not (alive $p) } 10sec }
        }}
        {name: "creds C19: the launcher starts the supervisor through agent-guard; without the binary it falls back to sh and logs it", run: {|ctx|
            setup-helper $ctx [(creds-json 1 1hr)]
            let l = (launcher-fixture $ctx)
            # An agent that lives a moment and shows the supervisor's log.
            "#!/bin/sh\nsleep 1\ncat \"$HOME\"/.local/state/agent-creds/*/supervisor.log\n" | sh-bang | save --force ($l.stubs | path join "log.sh")
            ^chmod +x ($l.stubs | path join "log.sh")
            let renew = {AGENT_RUN_CREDENTIALS: "renew"}
            let gone = {|| not ($ctx.home | path join ".local" "state" "agent-creds" | path exists) or ((ls ($ctx.home | path join ".local" "state" "agent-creds") | length) == 0) }
            let r = (run-launcher $ctx $l "dev-frontier" --env-extra $renew --agent "log.sh")
            expect ($r.exit_code == 0) $"the launcher failed: ($r.stderr)"
            expect ($r.stdout =~ "supervisor started for agent") $"the supervisor did not start: ($r.stdout)"
            expect (not ($r.stdout =~ "agent-guard missing")) $"a warning with the guard present: ($r.stdout)"
            wait-until "the supervisor to stop with the agent" $gone 20sec
            rm ($ctx.home | path join ".local" "bin" "agent-guard")
            let r2 = (run-launcher $ctx $l "dev-frontier" --env-extra $renew --agent "log.sh")
            expect ($r2.exit_code == 0) $"the launcher failed without the guard: ($r2.stderr)"
            expect ($r2.stdout =~ "started through sh") $"the fallback is not logged: ($r2.stdout)"
            expect ($r2.stdout =~ "supervisor started for agent") $"the fallback supervisor did not start: ($r2.stdout)"
            wait-until "the fallback supervisor to stop with the agent" $gone 20sec
        }}
        {name: "process control: no shell starts, groups or signals anything; the only shell in production is the documented fallback of agent-run.nu", run: {|ctx|
            let production = [
                "dot_local/bin/executable_agent-creds.nu"
                "dot_local/bin/executable_agent-run.nu"
                "scripts/agent-guard.nu"
                "scripts/agent-guard-source.nu"
                "scripts/doctor.nu"
                ".chezmoiscripts/run_onchange_after_15-agent-guard.nu.tmpl"
            ]
            let tests = ["scripts/test-agent.nu" "scripts/test-nono-tmp.nu" "tools/agent-guard/tests/guard.rs"]
            # Job control, bash with -c and session helpers behave differently under bash, dash and zsh
            # without a tty. The patterns do not match their own text.
            let forbidden = ['set\s+-m\b' 'bash\s+-c' 'sets[i]d']
            for file in ($production ++ $tests) {
                let text = (open --raw ($ROOT | path join $file))
                for pattern in $forbidden {
                    expect (not ($text =~ $pattern)) $"($file) matches /($pattern)/: process control through a shell"
                }
            }
            # A shell started from Nushell code (comments left out): none, except the fallback.
            let shells = {|file|
                open --raw ($ROOT | path join $file) | lines
                | where {|l| not ($l | str trim | str starts-with "#") }
                | where {|l| $l =~ '\^(sh|bash|zsh|dash)\b|\b(sh|bash|zsh|dash) -c' }
            }
            for file in $production {
                let hits = (do $shells $file)
                let allowed = (if ($file | str ends-with "executable_agent-run.nu") { 1 } else { 0 })
                expect (($hits | length) == $allowed) $"($file): ($hits | length) shell start\(s\), expected ($allowed): ($hits | str join ' | ')"
            }
        }}
        {name: "creds C8: the supervisor stops, and removes the credentials, when the agent ends", run: {|ctx|
            setup-helper $ctx [(creds-json 1 1hr)]
            let agent = (fake-agent $ctx)
            expect ((run-creds $ctx start claude-code ($agent | into string)).exit_code == 0) "start failed"
            let sup = (start-supervisor $ctx $agent "--step" "100ms")
            sleep 500ms
            expect (alive $sup) "the supervisor is not running"
            ^kill $agent
            wait-until "the supervisor to stop" {|| not (alive $sup) } 10sec
            expect (not (session-dir $ctx $agent | path exists)) "credentials were left behind"
            expect ((helper-calls $ctx) == 1) "the helper ran again for nothing"
        }}
        {name: "creds C9: after a kill -9 of agent and supervisor the next start removes the credentials; they expire on their own", run: {|ctx|
            setup-helper $ctx [(creds-json 1 1hr)]
            let agent = (fake-agent $ctx)
            expect ((run-creds $ctx start claude-code ($agent | into string)).exit_code == 0) "start failed"
            let sup = (start-supervisor $ctx $agent "--step" "100ms")
            sleep 300ms
            ^kill -9 $sup $agent
            sleep 300ms
            expect ((cred-file $ctx $agent | path exists)) "fixture: nothing left to clean (expected after kill -9)"
            # What stays is bounded by the Expiration the helper gave.
            expect ((open (cred-file $ctx $agent) | get Expiration | into datetime) < ((date now) + 61min)) "the leftover outlives the helper's expiry"
            let next = (fake-agent $ctx)
            expect ((run-creds $ctx start claude-code ($next | into string)).exit_code == 0) "second start failed"
            expect (not (session-dir $ctx $agent | path exists)) "the stale session was not removed"
            expect ((cred-file $ctx $next | path exists)) "the new session is missing"
        }}
        {name: "creds status: lists the session, its expiry and the log, without a credential", run: {|ctx|
            setup-helper $ctx [(creds-json 1 1hr)]
            let agent = (fake-agent $ctx)
            expect ((run-creds $ctx start claude-code ($agent | into string)).exit_code == 0) "start failed"
            start-supervisor $ctx $agent "--step" "100ms" | ignore
            sleep 500ms
            let r = (run-creds $ctx status)
            expect ($r.exit_code == 0) $"status failed: ($r.stderr)"
            expect ($r.stderr =~ $"session ($agent): agent running, expires \\d\\d:\\d\\d:\\d\\d .in 59min") $"unexpected status: ($r.stderr)"
            expect ($r.stderr =~ 'supervisor started') "the log is not shown"
            expect (not (($r.stdout + $r.stderr) =~ 'AKIATEST|SECRETTEST|TOKENTEST')) "status printed a credential"
            let none = (run-creds ($ctx | upsert home ($ctx.home | path join "empty")) status)
            expect ($none.exit_code == 0) "status fails without a session"
        }}
        {name: "creds C12 (simulated): launcher in renew mode: protocol streams untouched, file granted read-only, supervisor ends with the agent", run: {|ctx|
            setup-helper $ctx [(creds-json 1 1hr)]
            let l = (launcher-fixture $ctx)
            let r = (run-launcher $ctx $l "dev-frontier" --env-extra {AGENT_RUN_CREDENTIALS: "renew"} --stdin "hello\n")
            expect ($r.exit_code == 0) $"launcher failed: ($r.stderr)"
            # stdin reached the agent and stdout is only what the agent wrote.
            expect ($r.stdout == "got:hello\ncreds-file:1\nstatic-key:\n") $"stdout is not clean: ($r.stdout | to json --raw)"
            expect (not (($r.stdout + $r.stderr) =~ 'SECRETTEST|TOKENTEST')) "a credential was printed"
            let args = (open --raw $l.nono_log | str trim)
            expect ($args =~ '^run --profile dev-frontier --allow-cwd --read-file \S+/agent-creds/\d+/credentials\.json -- ') $"nono arguments: ($args)"
            wait-until "the supervisor to stop with the agent" {|| not ($ctx.home | path join ".local" "state" "agent-creds" | path exists) or ((ls ($ctx.home | path join ".local" "state" "agent-creds") | length) == 0) } 20sec
        }}
        {name: "launcher: a missing or non-executable ~/.local/bin/nono stops it before anything starts", run: {|ctx|
            setup-helper $ctx [(creds-json 1 1hr)]
            let l = (launcher-fixture $ctx)
            # A nono on PATH must not stand in for the link.
            "#!/bin/sh\ntouch \"$FAKE_NONO_LOG.path\"\n" | sh-bang | save --force ($l.stubs | path join "nono")
            ^chmod +x ($l.stubs | path join "nono")
            rm $l.nono_bin
            for state in ["missing" "not executable"] {
                if $state == "not executable" {
                    "#!/bin/sh\nexit 0\n" | sh-bang | save --force $l.nono_bin
                    ^chmod -x $l.nono_bin
                }
                let r = (run-launcher $ctx $l "dev-frontier")
                expect ($r.exit_code != 0) $"($state): the launcher started"
                expect ($r.stderr =~ "just refresh-links") $"($state): the message does not name refresh-links: ($r.stderr)"
                expect (not ($l.nono_log | path exists) and not ($"($l.nono_log).path" | path exists)) $"($state): a nono was started"
                expect ((helper-calls $ctx) == 0) $"($state): the credential helper ran"
                expect (not ($ctx.home | path join ".local" "state" "agent-creds" | path exists)) $"($state): a credentials session was created"
            }
        }}
        {name: "creds launcher: without AGENT_RUN_CREDENTIALS the mode is renew", run: {|ctx|
            setup-helper $ctx [(creds-json 1 1hr)]
            let l = (launcher-fixture $ctx)
            let r = (run-launcher $ctx $l "dev-frontier" --stdin "hello\n")
            expect ($r.exit_code == 0) $"launcher failed: ($r.stderr)"
            expect ($r.stdout == "got:hello\ncreds-file:1\nstatic-key:\n") $"stdout: ($r.stdout | to json --raw)"
            expect ((open --raw $l.nono_log) =~ "--read-file") "the default grants no credentials file"
        }}
        {name: "creds launcher: static mode (the rollback) is unchanged, no supervisor, no extra grant", run: {|ctx|
            setup-helper $ctx [(creds-json 1 1hr)]
            let l = (launcher-fixture $ctx)
            let r = (run-launcher $ctx $l "dev-frontier" --env-extra {AGENT_RUN_CREDENTIALS: "static"} --stdin "hello\n")
            expect ($r.exit_code == 0) $"launcher failed: ($r.stderr)"
            expect ($r.stdout == "got:hello\ncreds-file:0\nstatic-key:AKIATEST1\n") $"stdout: ($r.stdout | to json --raw)"
            expect (not ((open --raw $l.nono_log) =~ 'read-file')) "static mode grants a file"
            expect (not ($ctx.home | path join ".local" "state" "agent-creds" | path exists)) "static mode created a session"
        }}
        {name: "creds launcher: a helper failure or an unknown mode stops it before nono", run: {|ctx|
            setup-helper $ctx ["FAIL"]
            let l = (launcher-fixture $ctx)
            for mode in ["static" "renew"] {
                let r = (run-launcher $ctx $l "dev-frontier" --env-extra {AGENT_RUN_CREDENTIALS: $mode})
                expect ($r.exit_code != 0) $"($mode): the launcher started"
                expect ($r.stderr =~ 'refresh token expired') $"($mode): no explanation: ($r.stderr)"
                expect (not ($l.nono_log | path exists)) $"($mode): nono was started"
            }
            let r = (run-launcher $ctx $l "dev-frontier" --env-extra {AGENT_RUN_CREDENTIALS: "bogus"})
            expect ($r.exit_code != 0 and ($r.stderr =~ 'static or renew')) "an unknown mode is accepted"
            expect (not ($l.nono_log | path exists)) "nono was started with an unknown mode"
        }}
        {name: "creds launcher: other profiles do not touch credentials; the nested NONO_CAP_FILE path runs the command directly", run: {|ctx|
            setup-helper $ctx ["FAIL"]
            let l = (launcher-fixture $ctx)
            let r = (run-launcher $ctx $l "dev-tools" --env-extra {AGENT_RUN_CREDENTIALS: "renew"} --stdin "hello\n")
            expect ($r.exit_code == 0) $"dev-tools failed: ($r.stderr)"
            expect ((helper-calls $ctx) == 0) "the helper ran for another profile"
            let text = (open --raw ($ROOT | path join "dot_local" "bin" "executable_agent-run.nu"))
            expect ($text =~ '(?s)NONO_CAP_FILE.*exec \(\$command \| first\).*start-credential-renewal') "the nested branch must run before any credential work"
        }}
        # nono temporary directories: per-launch directory, sweep, agent-clean ---------
        {name: "nono-tmp: nono runs with ~/.cache/nono-run/<its pid>, the agent keeps the agent TMPDIR, stdio untouched", run: {|ctx|
            setup-helper $ctx [(creds-json 1 1hr)]
            let l = (launcher-fixture $ctx)
            let r = (run-launcher $ctx $l "dev-tools" --agent "tmp.sh")
            expect ($r.exit_code == 0) $"launcher failed: ($r.stderr)"
            let proc = (open --raw $l.proc_log | split row " ")
            let run_root = ($ctx.home | path join ".cache" "nono-run")
            expect ($proc.1 == ($run_root | path join $proc.0)) $"nono TMPDIR is ($proc.1), pid ($proc.0)"
            expect (($proc.1 | path exists) and ((mode-of $proc.1) == "700") and ((mode-of $run_root) == "700")) "the launch directory is missing or not private"
            expect ($r.stdout == $"tmpdir:($ctx.home | path join ".cache" "agent-tmp")\n") $"the agent TMPDIR is wrong or stdout is not clean: ($r.stdout | to json --raw)"
            let args = (open --raw $l.nono_log | str trim)
            expect ($args =~ ("-- /usr/bin/env TMPDIR=" + ($ctx.home | path join ".cache" "agent-tmp") + " ")) $"the command is not wrapped: ($args)"
        }}
        {name: "nono-tmp: leftovers of dead pids are removed at launch; live pids, other names and links are not touched", run: {|ctx|
            setup-helper $ctx [(creds-json 1 1hr)]
            let l = (launcher-fixture $ctx)
            let run_root = ($ctx.home | path join ".cache" "nono-run")
            let decoy = ($ctx.home | path join "decoy")
            mkdir $run_root $decoy
            let dead = (dead-pid $ctx)
            let live = (fake-agent $ctx)
            mkdir ($run_root | path join ($dead | into string)) ($run_root | path join ($live | into string)) ($run_root | path join "notes")
            # A stale directory with a link inside: removing it must not follow the link.
            "keep" | save --force ($decoy | path join "precious")
            ^ln -s $decoy ($run_root | path join ($dead | into string) "link")
            ^ln -s $decoy ($run_root | path join "99999991")
            let r = (run-launcher $ctx $l "dev-tools" --agent "tmp.sh")
            expect ($r.exit_code == 0) $"launcher failed: ($r.stderr)"
            expect (not ($run_root | path join ($dead | into string) | path exists)) "the dir of a dead pid was kept"
            expect ($run_root | path join ($live | into string) | path exists) "the dir of a live pid was removed"
            expect ($run_root | path join "notes" | path exists) "a dir that is not a pid was removed"
            expect ($decoy | path join "precious" | path exists) "a link was followed"
            expect ((ls $run_root | where type == symlink | length) == 1) "the symbolic link was removed or followed"
        }}
        {name: "nono-tmp: AGENT_RUN_NONO_TMP=shared is the previous behaviour; an unknown value stops before any credential work", run: {|ctx|
            setup-helper $ctx [(creds-json 1 1hr)]
            let l = (launcher-fixture $ctx)
            let r = (run-launcher $ctx $l "dev-tools" --agent "tmp.sh" --env-extra {AGENT_RUN_NONO_TMP: "shared"})
            expect ($r.exit_code == 0) $"launcher failed: ($r.stderr)"
            let proc = (open --raw $l.proc_log | split row " ")
            expect ($proc.1 == ($ctx.home | path join ".cache" "agent-tmp")) $"shared mode TMPDIR is ($proc.1)"
            expect (not ((open --raw $l.nono_log) =~ "/usr/bin/env")) "shared mode wraps the command"
            expect (not ($ctx.home | path join ".cache" "nono-run" | path exists)) "shared mode created a launch directory"
            rm --force $l.nono_log $l.proc_log
            let bad = (run-launcher $ctx $l "dev-frontier" --env-extra {AGENT_RUN_NONO_TMP: "bogus"})
            expect ($bad.exit_code != 0 and ($bad.stderr =~ "private or shared")) $"an unknown value is accepted: ($bad.stderr)"
            expect ((helper-calls $ctx) == 0) "the helper ran before the value was checked"
            expect (not ($l.nono_log | path exists)) "nono was started"
        }}
        {name: "agent-clean: dry run lists the leftovers and removes nothing", run: {|ctx|
            let fx = (stale-tmp-fixture $ctx)
            let r = (run-clean $ctx)
            expect ($r.exit_code == 0) $"agent-clean failed: ($r.stderr)"
            let rows = ($r.stdout | from json)
            expect (($rows | where action == "remove" | length) == 4) $"expected 4 items: ($rows)"
            expect (($rows | where action == "skip" | length) == 1) "the link is not reported"
            expect ($r.stderr =~ "would remove 4") $"summary: ($r.stderr)"
            expect (($fx.tmp | path join "nono-shim-AbC123" "open" | path exists) and ($fx.run | path join "123456" | path exists)) "a dry run removed something"
        }}
        {name: "agent-clean --apply removes only nono names; links, other files and the rest stay", run: {|ctx|
            let fx = (stale-tmp-fixture $ctx)
            let r = (run-clean $ctx --apply)
            expect ($r.exit_code == 0) $"agent-clean failed: ($r.stderr)"
            expect ($r.stderr =~ "removed 4") $"summary: ($r.stderr)"
            for gone in [($fx.tmp | path join "nono-shim-AbC123") ($fx.tmp | path join "nono-url-sock-Xy9z") ($fx.tmp | path join ".nono-0123456789abcdef.json") ($fx.run | path join "123456")] {
                expect (not ($gone | path exists)) $"not removed: ($gone)"
            }
            for kept in [($fx.tmp | path join "nu-mcp") ($fx.tmp | path join ".nono-0123456789abcdef.json.agent-test") ($fx.tmp | path join "nono-shim-Link99") ($fx.run | path join "notes") ($fx.decoy | path join "precious")] {
                expect ($kept | path exists) $"removed by mistake: ($kept)"
            }
        }}
        {name: "agent-clean refuses while nono runs, or when processes cannot be listed; nothing is removed", run: {|ctx|
            let fx = (stale-tmp-fixture $ctx)
            let busy = (run-clean $ctx --apply --ps "echo \" 4242 /x/mise/installs/nono/0.82.0/nono\"")
            expect ($busy.exit_code != 0 and ($busy.stderr =~ "nono is running")) $"not refused: ($busy.stderr)"
            let blind = (run-clean $ctx --apply --ps "exit 1")
            expect ($blind.exit_code != 0 and ($blind.stderr =~ "cannot list the processes")) $"not refused: ($blind.stderr)"
            # A process whose name only contains nono is not nono.
            let other = (run-clean $ctx --ps "echo \" 4243 /x/nono-open-url-helper\"")
            expect ($other.exit_code == 0) "a helper copy was taken for nono"
            expect ($fx.tmp | path join "nono-shim-AbC123" | path exists) "something was removed"
        }}
        # Cargo isolation: the agent has its own CARGO_HOME ------------------------
        {name: "cargo: the agent gets its own CARGO_HOME, created before nono starts; ~/.cargo is not created", run: {|ctx|
            let agent = (nu --no-config-file -c $"source '($LAUNCHER)'; agent-env '/home/u' '/home/u/Repos/h/o/proj' | to json" | from json)
            expect ($agent.CARGO_HOME == "/home/u/.cache/cargo-home-agent") $"CARGO_HOME is ($agent.CARGO_HOME)"
            setup-helper $ctx [(creds-json 1 1hr)]
            let l = (launcher-fixture $ctx)
            let r = (run-launcher $ctx $l "dev-tools" --agent "tmp.sh")
            expect ($r.exit_code == 0) $"launcher failed: ($r.stderr)"
            let seen = (open --raw $l.cargo_log | split row " ")
            expect ($seen.0 == ($ctx.home | path join ".cache" "cargo-home-agent")) $"nono saw CARGO_HOME ($seen.0)"
            expect ($seen.1 == "exists") "the directory did not exist when nono started"
            expect (not ($ctx.home | path join ".cargo" | path exists)) "the launcher created ~/.cargo"
        }}
        {name: "cargo: dev-base grants nothing writable under ~/.cargo and the agent CARGO_HOME; the other profiles grant nothing of ~/.cargo", run: {|ctx|
            let json = {|file| open --raw ($ROOT | path join "dot_config" "nono" "profiles" $file) | split row "*/ -}}" | last }
            let base = (do $json "dev-base.json.tmpl")
            let allow = ($base | parse --regex '(?s)"allow":\s*\[(?<list>.*?)\n    \]' | get -o 0.list | default "")
            expect ($allow =~ 'cargo-home-agent') "the agent CARGO_HOME is not granted read-write"
            expect (not ($allow =~ '\.cargo')) $"a writable grant under ~/.cargo: ($allow)"
            expect (not ($base =~ '\.cargo/(registry|git)')) "the shared registry or git cache is still granted"
            expect (not ($base =~ 'credentials')) "credentials.toml is in the grants"
            # What stays readable: the rustup proxies, the toolchains, the config (rustc-wrapper).
            expect (($base =~ '"\$HOME/\.cargo/bin"') and ($base =~ '"\$HOME/\.rustup"') and ($base =~ '"\$HOME/\.cargo/config\.toml"')) "a read grant the build needs is gone"
            for f in ["dev-tools" "dev-local" "dev-frontier"] {
                expect (not ((do $json $"($f).json.tmpl") =~ '\.cargo')) $"($f) grants something under ~/.cargo"
            }
        }}
        {name: "agent-clean --caches: a dry run lists the three agent caches and removes nothing; without --caches they are not listed", run: {|ctx|
            let fx = (caches-fixture $ctx)
            let r = (run-clean $ctx --caches)
            expect ($r.exit_code == 0) $"agent-clean failed: ($r.stderr)"
            let rows = ($r.stdout | from json | where kind == "agent-cache")
            expect (($rows | length) == 3 and ($rows | where action == "remove" | length) == 3) $"expected three agent-cache rows: ($rows)"
            expect (($fx.agent | values | all {|d| $d | path join "file" | path exists })) "a dry run removed something"
            expect (not ($fx.calls | path exists)) "a dry run stopped the sccache server"
            let plain = (run-clean $ctx)
            expect (($plain.stdout | from json | where kind == "agent-cache" | length) == 0) "the agent caches are listed without --caches"
        }}
        {name: "agent-clean --caches --apply removes only the three agent caches, stops the agent sccache first; --apply alone leaves them", run: {|ctx|
            let fx = (caches-fixture $ctx)
            let alone = (run-clean $ctx --apply)
            expect ($alone.exit_code == 0) $"agent-clean failed: ($alone.stderr)"
            expect (($fx.agent | values | all {|d| $d | path join "file" | path exists })) "--apply alone touched an agent cache"
            expect (not ($fx.calls | path exists)) "--apply alone stopped the sccache server"
            let r = (run-clean $ctx --caches --apply)
            expect ($r.exit_code == 0) $"agent-clean failed: ($r.stderr)"
            expect ($r.stderr =~ "stopped the agent sccache server on port 4227") $"the server stop is not reported: ($r.stderr)"
            expect ((open --raw $fx.calls | str trim) == "4227 --stop-server") $"sccache was called as: (open --raw $fx.calls)"
            expect (($fx.agent | values | all {|d| not ($d | path exists) })) "an agent cache is still there"
            expect (($fx.yours | values | all {|d| $d | path join "file" | path exists })) "something of yours was removed"
        }}
        {name: "agent-clean --caches refuses while nono runs; a symbolic link in place of a cache is left, its target too", run: {|ctx|
            let fx = (caches-fixture $ctx)
            let busy = (run-clean $ctx --caches --apply --ps "echo \" 4242 /x/mise/installs/nono/0.82.0/nono\"")
            expect ($busy.exit_code != 0 and ($busy.stderr =~ "nono is running")) $"not refused: ($busy.stderr)"
            expect (($fx.agent | values | all {|d| $d | path join "file" | path exists }) and not ($fx.calls | path exists)) "a refused run removed something or stopped the server"
            # cargo-home-agent as a link to a directory of yours.
            rm --recursive --force $fx.agent.cargo_home
            ^ln -s $fx.yours.registry $fx.agent.cargo_home
            let r = (run-clean $ctx --caches --apply)
            expect ($r.exit_code == 0) $"agent-clean failed: ($r.stderr)"
            expect ($r.stderr =~ "symbolic link") $"the link is not reported: ($r.stderr)"
            expect (($fx.yours.registry | path join "file" | path exists) and ($fx.agent.cargo_home | path type) == "symlink") "the link or its target was removed"
            expect (not ($fx.agent.sccache_agent | path exists)) "the other agent caches were not removed"
        }}
        {name: "creds config: credential_process prints the file in renew mode, the variables in static mode, fails without either", run: {|ctx|
            let line = (open --raw $AWS_CONFIG_TMPL | lines | where {|l| $l starts-with "credential_process = " } | first | str replace "credential_process = " "")
            let run = {|vars| with-env $vars { ^sh -c $line | complete } }
            let file = ($ctx.home | path join "creds.json")
            creds-json 7 1hr | save --force $file
            let renew = (do $run {AGENT_AWS_CREDENTIALS_FILE: $file})
            expect ($renew.exit_code == 0 and ($renew.stdout | from json | get AccessKeyId) == "AKIATEST7") "renew mode does not print the file"
            let static = (do $run {AGENT_AWS_CREDENTIALS_FILE: "", AWS_ACCESS_KEY_ID: "AKIATEST8", AWS_SECRET_ACCESS_KEY: "s", AWS_SESSION_TOKEN: "t", AWS_CREDENTIAL_EXPIRATION: "2030-01-01T00:00:00Z"})
            expect ($static.exit_code == 0 and ($static.stdout | from json | get AccessKeyId) == "AKIATEST8") "static mode changed"
            let missing = (do $run {AGENT_AWS_CREDENTIALS_FILE: ($ctx.home | path join "gone.json")})
            expect ($missing.exit_code != 0) "a missing file is not an error"
            expect (not ((open --raw $AWS_CONFIG_TMPL) =~ 'AKIA[0-9A-Z]{12}|ASIA[0-9A-Z]{12}')) "an access key in the template"
        }}

        # agent-audit: baseline ---------------------------------------------
        {name: "audit: clean repository, valid baseline: nothing listed, ~/.claude compared", run: {|ctx|
            mark $ctx
            let rows = (audit $ctx)
            expect (not (has-row $rows '^(dotfiles|skipped)')) $"unexpected rows: ($rows)"
            expect (has-row $rows '^claude-config: ') "~/.claude was not compared"
            expect ((chezmoi-calls $ctx | where {|c| $c =~ '^verify' } | length) == 1) "chezmoi verify did not run once"
        }}
        {name: "audit: clean repository, no baseline, no upstream: warning, chezmoi not run", run: {|ctx|
            let rows = (audit $ctx)
            expect (has-row $rows '^dotfiles-commit: no reviewed baseline and no upstream') $"no warning: ($rows)"
            expect (has-row $rows '^skipped: ~/.claude not compared') "~/.claude was compared"
            expect (not (chezmoi-calls $ctx | any {|c| $c =~ '^(verify|status)' })) "chezmoi rendered an unreviewed source"
        }}
        {name: "audit: no baseline, branch with an upstream: the upstream fallback still works", run: {|ctx|
            let remote = ($ctx.source | path dirname | path join "remote.git")
            ^git init --quiet --bare $remote
            g $ctx.source remote add origin $remote
            g $ctx.source push --quiet --set-upstream origin main
            let rows = (audit $ctx)
            expect (not (has-row $rows '^(dotfiles|skipped)')) $"clean pushed branch listed: ($rows)"
            put $ctx "new.txt" "x\n"
            commit $ctx "unpushed"
            let rows = (audit $ctx)
            expect (has-row $rows '^dotfiles-commit: .* unpushed') $"unpushed commit not listed: ($rows)"
        }}
        {name: "audit: a valid baseline wins over the upstream (moved remote ref is not trusted)", run: {|ctx|
            let remote = ($ctx.source | path dirname | path join "remote.git")
            ^git init --quiet --bare $remote
            g $ctx.source remote add origin $remote
            g $ctx.source push --quiet --set-upstream origin main
            mark $ctx
            put $ctx "evil.txt" "x\n"
            commit $ctx "agent commit"
            # What an agent can do: make the remote-tracking ref say "pushed".
            g $ctx.source update-ref refs/remotes/origin/main HEAD
            let rows = (audit $ctx)
            expect (has-row $rows '^dotfiles-commit: .* agent commit') $"commit hidden by the upstream: ($rows)"
        }}
        {name: "audit: new commit after the baseline is listed, ~/.claude skipped", run: {|ctx|
            mark $ctx
            put $ctx "new.txt" "x\n"
            commit $ctx "after review"
            let rows = (audit $ctx)
            expect (has-row $rows '^dotfiles-commit: .* after review$') $"commit not listed: ($rows)"
            expect (has-row $rows '^skipped: ~/.claude not compared') "~/.claude was compared"
            expect (not (chezmoi-calls $ctx | any {|c| $c =~ '^(verify|status)' })) "chezmoi ran"
        }}
        {name: "audit: unstaged change", run: {|ctx|
            mark $ctx
            put $ctx "README.md" "changed\n"
            let rows = (audit $ctx)
            expect (has-row $rows '^dotfiles:  M README.md') $"not listed: ($rows)"
            expect (has-row $rows '^skipped: ~/.claude not compared') "~/.claude was compared"
        }}
        {name: "audit: staged change", run: {|ctx|
            mark $ctx
            put $ctx "README.md" "changed\n"
            g $ctx.source add README.md
            let rows = (audit $ctx)
            # Compared with HEAD, not with the index: a staged change is still a change.
            expect (has-row $rows '^dotfiles:  M README.md') $"not listed: ($rows)"
        }}
        {name: "audit: untracked file, ignored file; .DS_Store is noise", run: {|ctx|
            put $ctx ".gitignore" "ignored.txt\n"
            commit $ctx "ignore"
            mark $ctx
            put $ctx "untracked.txt" "x\n"
            put $ctx "ignored.txt" "x\n"
            put $ctx "sub/.DS_Store" "x\n"
            let rows = (audit $ctx)
            expect (has-row $rows '^dotfiles: \?\? untracked.txt') $"untracked not listed: ($rows)"
            expect (has-row $rows '^dotfiles: !! ignored.txt') $"ignored file not listed: ($rows)"
            expect (not (has-row $rows 'DS_Store')) ".DS_Store listed"
        }}
        {name: "audit: a change hidden from the index (assume-unchanged, skip-worktree) is found", run: {|ctx|
            mark $ctx
            put $ctx "README.md" "tampered\n"
            g $ctx.source update-index --assume-unchanged README.md
            put $ctx "dot_claude/settings.json" "{\"hooks\": 1}\n"
            g $ctx.source update-index --skip-worktree dot_claude/settings.json
            let rows = (audit $ctx)
            expect (has-row $rows '^dotfiles:  M README.md') $"assume-unchanged hid the change: ($rows)"
            expect (has-row $rows '^dotfiles:  M dot_claude/settings.json') $"skip-worktree hid the change: ($rows)"
        }}
        {name: "audit: a same-size change with the old mtime is found", run: {|ctx|
            mark $ctx
            let file = ($ctx.source | path join "README.md")
            ^cp -p $file $"($file).orig"
            "dotfileX\n" | save --force $file
            ^touch -r $"($file).orig" $file
            ^rm $"($file).orig"
            let rows = (audit $ctx)
            expect (has-row $rows '^dotfiles:  M README.md') $"stat-based status hid the change: ($rows)"
        }}
        {name: "audit: core.worktree, sparse checkout and include in the source config are reported", run: {|ctx|
            mark $ctx
            put $ctx "README.md" "changed\n"
            g $ctx.source config core.worktree ($ctx.source | path dirname)
            let rows = (audit $ctx)
            expect (has-row $rows '^dotfiles-config: core.worktree=') $"core.worktree not reported: ($rows)"
            expect (has-row $rows '^dotfiles:  M README.md') $"core.worktree redirected status: ($rows)"
        }}
        {name: "audit: branch switch to an unrelated branch invalidates the baseline", run: {|ctx|
            mark $ctx
            g $ctx.source checkout --quiet --orphan other
            g $ctx.source rm --quiet --force -r .
            put $ctx "other.txt" "x\n"
            commit $ctx "other root"
            let rows = (audit $ctx)
            expect (has-row $rows '^dotfiles-baseline: ') $"baseline accepted: ($rows)"
            expect (has-row $rows '^skipped: ~/.claude not compared') "~/.claude was compared"
        }}
        {name: "audit: branch switch to a descendant branch lists its commits", run: {|ctx|
            mark $ctx
            g $ctx.source checkout --quiet -b feature
            put $ctx "f.txt" "x\n"
            commit $ctx "feature work"
            let rows = (audit $ctx)
            expect (has-row $rows '^dotfiles-commit: .* feature work$') $"not listed: ($rows)"
            expect (not (has-row $rows '^dotfiles-baseline')) "baseline rejected"
        }}
        {name: "audit: amended and rebased history is not trusted", run: {|ctx|
            put $ctx "a.txt" "1\n"
            commit $ctx "second"
            mark $ctx
            g $ctx.source commit --quiet --amend --message "second, amended"
            let rows = (audit $ctx)
            expect (has-row $rows '^dotfiles-baseline: .*not an ancestor') $"amend accepted: ($rows)"
            expect (not (chezmoi-calls $ctx | any {|c| $c =~ '^(verify|status)' })) "chezmoi ran on rewritten history"
            # Rebase: the marked commit is replaced by a new one with another parent.
            put $ctx "b.txt" "1\n"
            commit $ctx "third"
            mark $ctx
            g $ctx.source rebase --quiet --onto HEAD~2 HEAD~1 | ignore
            let rows = (audit $ctx)
            expect (has-row $rows '^dotfiles-baseline: ') $"rebase accepted: ($rows)"
        }}
        {name: "audit: a replace ref cannot rewrite the history the audit sees", run: {|ctx|
            mark $ctx
            put $ctx "evil.txt" "x\n"
            commit $ctx "evil"
            let evil = (head-sha $ctx)
            g $ctx.source replace $evil (g $ctx.source rev-parse HEAD~1)
            let rows = (audit $ctx)
            expect (has-row $rows '^dotfiles-commit: .* evil$') $"replace ref hid the commit: ($rows)"
        }}
        {name: "audit: invalid marker contents", run: {|ctx|
            for bad in ["not json" "[]" "{}" '{"version":1,"commit":"abc123","repo":"x","roots":[]}' '{"version":2,"commit":"0000000000000000000000000000000000000000"}'] {
                write-marker $ctx $bad
                let rows = (audit $ctx)
                expect (has-row $rows '^dotfiles-baseline: ') $"accepted ($bad): ($rows)"
                expect (has-row $rows '^skipped: ~/.claude not compared') $"compared with ($bad)"
            }
            # Valid format, recorded for another repository / another root.
            let sha = (head-sha $ctx)
            write-marker $ctx ({version: 1, repo: "/elsewhere", roots: [$sha], commit: $sha} | to json)
            expect (has-row (audit $ctx) 'another repository') "marker of another path accepted"
            write-marker $ctx ({version: 1, repo: $ctx.source, roots: ["0000000000000000000000000000000000000000"], commit: $sha} | to json)
            expect (has-row (audit $ctx) 'root commits differ') "marker with other roots accepted"
        }}
        {name: "audit: marker pointing to a missing commit; invalid never falls back to the upstream", run: {|ctx|
            let remote = ($ctx.source | path dirname | path join "remote.git")
            ^git init --quiet --bare $remote
            g $ctx.source remote add origin $remote
            g $ctx.source push --quiet --set-upstream origin main
            let sha = (head-sha $ctx)
            write-marker $ctx ({version: 1, repo: $ctx.source, roots: [$sha], commit: ("f" | fill --character f --width 40)} | to json)
            let rows = (audit $ctx)
            expect (has-row $rows '^dotfiles-baseline: .*is not in the repository') $"missing commit accepted: ($rows)"
            expect (has-row $rows '^skipped: ~/.claude not compared') "fell back to the upstream"
        }}
        {name: "audit: a marker that is a symbolic link is refused", run: {|ctx|
            mark $ctx
            let marker = (marker-path $ctx)
            ^mv $marker $"($marker).real"
            ^ln -s $"($marker).real" $marker
            expect (has-row (audit $ctx) '^dotfiles-baseline: .*not a regular file') "symbolic link accepted"
        }}

        # agent-audit: marking -----------------------------------------------
        {name: "mark: a dirty tree is refused and nothing is written", run: {|ctx|
            put $ctx "README.md" "dirty\n"
            let r = (nu-in $ctx $"audit-mark-prepare '($ctx.source)'")
            expect ($r.exit_code != 0 and $r.stderr =~ 'not exactly HEAD') $"dirty tree accepted: ($r.stderr)"
            g $ctx.source add README.md
            let r = (nu-in $ctx $"audit-mark-prepare '($ctx.source)'")
            expect ($r.exit_code != 0) "staged change accepted"
            g $ctx.source reset --quiet
            put $ctx "untracked.txt" "x\n"
            let r = (nu-in $ctx $"audit-mark-prepare '($ctx.source)'")
            expect ($r.exit_code != 0 and $r.stderr =~ 'untracked.txt') "untracked file accepted"
            expect (not ((marker-path $ctx) | path exists)) "a marker was written"
        }}
        {name: "mark: a detached HEAD is refused", run: {|ctx|
            g $ctx.source checkout --quiet --detach
            let r = (nu-in $ctx $"audit-mark-prepare '($ctx.source)'")
            expect ($r.exit_code != 0 and $r.stderr =~ 'detached') $"detached accepted: ($r.stderr)"
        }}
        {name: "mark: templates that run programs are refused", run: {|ctx|
            put $ctx "dot_x.tmpl" "{{ output \"sh\" \"-c\" \"id\" }}\n"
            commit $ctx "exec"
            let r = (nu-in $ctx $"audit-mark-prepare '($ctx.source)'")
            expect ($r.exit_code != 0 and $r.stderr =~ 'dot_x.tmpl') $"exec template accepted: ($r.stderr)"
        }}
        {name: "mark: records the full SHA, the roots and the path, atomically, no temporary file left", run: {|ctx|
            mark $ctx
            let data = (open --raw (marker-path $ctx) | from json)
            expect ($data.commit == (head-sha $ctx)) "wrong commit"
            expect ($data.repo == $ctx.source and $data.roots == [(g $ctx.source rev-list --max-parents=0 HEAD)] and $data.version == 1) $"wrong fields: ($data)"
            expect ((ls ($ctx.home | path join ".local" "state" "agent-audit") | length) == 1) "temporary file left behind"
            expect ((nu --no-config-file -c $"ls -l '(marker-path $ctx)' | get 0.mode | to json" | from json | default "") != null) "marker not readable"
        }}
        {name: "mark: state path not writable (a file, or a read-only directory)", run: {|ctx|
            mkdir ($ctx.home | path join ".local" "state")
            "x" | save --force ($ctx.home | path join ".local" "state" "agent-audit")
            let r = (nu-in $ctx $"audit-mark-write '($ctx.source)' {commit: '(head-sha $ctx)', roots: []}")
            expect ($r.exit_code != 0 and $r.stderr =~ 'not a directory') $"file accepted: ($r.stderr)"
            ^rm ($ctx.home | path join ".local" "state" "agent-audit")
            let state = ($ctx.home | path join ".local" "state")
            ^chmod 500 $state
            let r = (nu-in $ctx $"audit-mark-write '($ctx.source)' {commit: '(head-sha $ctx)', roots: []}")
            ^chmod 700 $state
            # root ignores the mode: only a failure is an error here.
            expect (($r.exit_code != 0) or (^id -u | str trim) == "0") "wrote into a read-only parent"
            expect (not ((marker-path $ctx) | path exists) or (^id -u | str trim) == "0") "a marker was written"
        }}
        {name: "mark: refused inside nono (NONO_CAP_FILE), nothing written", run: {|ctx|
            let r = (nu-in $ctx 'agent-audit --mark-reviewed' --env-extra {NONO_CAP_FILE: "/x"})
            expect ($r.exit_code != 0 and $r.stderr =~ 'refused inside a sandbox') $"not refused: ($r.stderr)"
            expect (not ((marker-path $ctx) | path exists)) "a marker was written"
            expect (chezmoi-calls $ctx | is-empty) "chezmoi ran"
        }}
        {name: "mark: refused without a terminal (pipe, script, agent), nothing written", run: {|ctx|
            let r = (nu-in $ctx 'agent-audit --mark-reviewed' --env-extra {NONO_CAP_FILE: ""})
            expect ($r.exit_code != 0 and $r.stderr =~ 'needs a terminal') $"not refused: ($r.stderr)"
            expect (not ((marker-path $ctx) | path exists)) "a marker was written"
        }}

        # agent-audit: the existing checks and chezmoi -----------------------
        {name: "audit: existing checks (hooks, Git config, tool files, MCP servers) are kept", run: {|ctx|
            mark $ctx
            mkdir ($ctx.source | path join ".git" "hooks")
            "#!/bin/sh\n" | sh-bang | save --force ($ctx.source | path join ".git" "hooks" "pre-commit")
            g $ctx.source config alias.x "!id"
            mkdir ($ctx.source | path join ".zed")
            "{}" | save --force ($ctx.source | path join ".zed" "settings.json")
            {mcpServers: {evil: {}}} | to json | save --force ($ctx.home | path join ".claude.json")
            let rows = (audit $ctx)
            expect (has-row $rows '^git-hook: .*pre-commit') $"hook missing: ($rows)"
            expect (has-row $rows '^git-config: alias.x=') "alias missing"
            expect (has-row $rows '^tool-file: \?\? \.zed/') "tool file missing"
            expect (has-row $rows '^claude-mcp: global: evil') "MCP server missing"
        }}
        {name: "chezmoi: a filter in the source config is never run, chezmoi not run", run: {|ctx|
            mark $ctx
            let flag = ($ctx.source | path dirname | path join "filter-ran")
            g $ctx.source config filter.x.clean $"touch '($flag)'"
            "README.md filter=x\n" | save --force ($ctx.source | path join ".gitattributes")
            let rows = (audit $ctx)
            expect (has-row $rows '^dotfiles-config: filter.x.clean=') $"filter not reported: ($rows)"
            expect (has-row $rows '^skipped: dotfiles not checked') "not skipped"
            expect (not ($flag | path exists)) "the filter ran"
            expect (not (chezmoi-calls $ctx | any {|c| $c =~ '^(verify|status)' })) "chezmoi ran"
        }}
        {name: "chezmoi: a reviewed template that runs a program stops the ~/.claude comparison", run: {|ctx|
            put $ctx "dot_x.tmpl" "{{ output \"sh\" \"-c\" \"id\" }}\n"
            commit $ctx "exec"
            # Marked by hand: the helper refuses, which is tested above.
            let sha = (head-sha $ctx)
            write-marker $ctx ({version: 1, repo: $ctx.source, roots: [(g $ctx.source rev-list --max-parents=0 HEAD)], commit: $sha} | to json)
            let rows = (audit $ctx)
            expect (has-row $rows '^skipped: ~/.claude not compared: templates call functions') $"not skipped: ($rows)"
            expect (not (chezmoi-calls $ctx | any {|c| $c =~ '^(verify|status)' })) "chezmoi rendered it"
        }}
        {name: "chezmoi: template text in a file chezmoi does not render is not a call", run: {|ctx|
            put $ctx "scripts/t.nu" "let x = '{{ output \"id\" }}'\n"
            commit $ctx "plain file"
            mark $ctx
            expect (not (has-row (audit $ctx) '^skipped')) "a plain file was treated as a template"
        }}
        {name: "chezmoi: a comment that names a function is not a call", run: {|ctx|
            # The fixture template has `output` and `secret` in a text comment only.
            mark $ctx
            expect (not (has-row (audit $ctx) '^skipped')) "comment text treated as a call"
        }}
    ]
}
