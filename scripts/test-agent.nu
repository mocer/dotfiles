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
const FUNCTIONS = ($ROOT | path join ".chezmoitemplates" "nushell" "autoload" "functions.nu")

def main [
    --only: string = ""  # run only the cases whose name matches this regular expression
]: nothing -> nothing {
    if $nu.os-info.name == "windows" {
        print -e "test-agent: skipped on Windows (POSIX shell stub, no sandbox)"
        return
    }
    let work = (mktemp --directory | path expand)
    let results = (try { run-all $work $only } catch {|e| rm --recursive --force $work; error make {msg: $e.msg} })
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

def run-all [work: string, only: string]: nothing -> table {
    let bin = ($work | path join "bin")
    mkdir $bin
    write-stub $bin

    mut results = []
    for case in (cases | where {|c| $c.name =~ $only }) {
        let ctx = (fixture $work $bin $case.name)
        let outcome = (try { do $case.run $ctx; null } catch {|e| $e.msg })
        $results = ($results | append {name: $case.name, ok: ($outcome == null), detail: ($outcome | default "")})
    }
    $results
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
def fixture [work: string, bin: string, name: string]: nothing -> record {
    let dir = ($work | path join ($name | str replace --all --regex '[^a-zA-Z0-9]+' '-'))
    let source = ($dir | path join "source")
    let home = ($dir | path join "home")
    mkdir $source ($home | path join ".claude")
    let ctx = {source: ($source | path expand), home: ($home | path expand), bin: $bin, log: ($dir | path join "chezmoi.log")}
    "" | save --force $ctx.log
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
            expect ($text =~ '(?s)load-env \$env_vars.*exec nono run') "the environment is not set before nono starts"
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
            expect ($text =~ '(?s)stop-foreign-sccache \$cwd.*exec nono run') "not called before nono starts"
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
            "#!/bin/sh\n" | save --force ($ctx.source | path join ".git" "hooks" "pre-commit")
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
