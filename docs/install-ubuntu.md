# Install on Ubuntu 26.10

Ubuntu 26.10, standard desktop install (GNOME). Other releases and other distributions are not covered. Everything below runs as your normal user in a terminal opened from the desktop session (not over SSH).

The steps are the same on every OS; only steps 1 to 4 differ. Replace `<owner>` with the GitHub account that owns the dotfiles repository.

| # | Step |
| - | ---- |
| 1 | Install the prerequisites |
| 2 | KeePassXC: open the database, enable SSH Agent integration, check `ssh-add -l` |
| 3 | Clone the repository over SSH into `~/Repos/github.com/<owner>/dotfiles` |
| 4 | Run the bootstrap script from the clone; it ends with `gh auth login` |
| 5 | Profile `poste` only: age key and company Claude Code package |
| 6 | `chezmoi init --source <clone>` |
| 7 | `chezmoi diff`, then `chezmoi apply` |

Private SSH keys live only in KeePassXC (SSH Agent). They are never on disk and never in the repository.

## 1. Prerequisites

```sh
sudo apt-get update
sudo apt-get install git build-essential curl bubblewrap keepassxc-full
```

- `build-essential` provides the C compiler (`cc`) that rustup and the `cargo:` tools need.
- `curl` is needed by the official mise and rustup scripts. The Ubuntu desktop seeds do not list it (it is in the server seed), so a standard desktop install does not ship it.
- `bubblewrap` provides `bwrap`, which Zed's own agent uses to sandbox its terminal and fetch tools. Without it those tools run unsandboxed and only Zed's confirmations guard them ([Zed, Sandboxing](https://zed.dev/docs/ai/sandboxing)).
- `keepassxc-full`, not `keepassxc-minimal`: the Debian packaging that Ubuntu inherits splits KeePassXC in two builds, and the minimal one is built without the SSH Agent. The `keepassxc` package is only a transitional package that depends on one of the two.

Open a new terminal.

## 2. KeePassXC and the SSH agent

The GNOME session already provides an SSH agent and exports `SSH_AUTH_SOCK`. On Ubuntu 26.10 it is `gcr-ssh-agent`, a socket-activated user service of the `gcr4` package, listening on `$XDG_RUNTIME_DIR/gcr/ssh`. KeePassXC loads your private keys into it ([user guide](https://keepassxc.org/docs/KeePassXC_UserGuide): on Linux `SSH_AUTH_SOCK` must be set). Nothing to install or start.

1. In a terminal opened from the desktop, check the agent: `echo "$SSH_AUTH_SOCK"` must print `/run/user/<uid>/gcr/ssh`. If it is empty or a different path, see the troubleshooting section.
2. Start KeePassXC from the Activities overview (or run `keepassxc`) and open your database.
3. Open the application settings (**Tools > Settings**), go to **SSH Agent** and tick **Enable SSH Agent integration**.
   Leave both override fields (the `ssh-agent` executable and the authentication socket path) empty. The Windows-only OpenSSH option does not exist on Linux.
4. For every key entry: attach the private key to the entry, then in the entry's **SSH Agent** tab tick **Add key to agent when database is opened/unlocked** and **Remove key from agent when database is closed/locked**. Save the database.

Check:

```sh
ssh-add -l
```

It must list one fingerprint per key. If it says "The agent has no identities", unlock the KeePassXC database.

## 3. Clone the repository

```sh
mkdir -p ~/Repos/github.com/<owner>
git clone git@github.com:<owner>/dotfiles.git ~/Repos/github.com/<owner>/dotfiles
```

The first time, ssh asks you to trust the `github.com` host key: compare it with [GitHub's published fingerprints](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints) before answering `yes`.

There is no `~/.ssh/config` yet, so ssh offers every key loaded in the agent; that is enough to clone.

## 4. Bootstrap

```sh
cd ~/Repos/github.com/<owner>/dotfiles
bash scripts/bootstrap-ubuntu.sh
```

The script refuses to run as root; it calls `sudo` itself for `apt-get`. It checks `git`, `cc`, `curl`, `bwrap` and `keepassxc-full` (and stops if one is missing), checks `SSH_AUTH_SOCK` and `ssh-add -l`, installs Alacritty with `apt-get` and Zed with its official script, installs chezmoi and mise into `~/.local/bin` and rustup (with `rust-analyzer`) with their official scripts, and puts `~/.local/bin` and `~/.cargo/bin` on the `PATH` of the script only: it edits no shell profile, chezmoi manages them. It never starts, installs or replaces an SSH agent. It ends with `gh auth login`: follow the browser flow (SSH protocol; the key upload is skipped, your keys are already on GitHub).

Every step checks first and skips what is already there, so you can run it again. Open a new terminal when it ends.

## 5. Profile `poste` only: age key and company Claude Code package

Skip this step for any other profile: without `poste` nothing in the repository is encrypted, so no key is needed.

1. In KeePassXC, open the entry that holds the age key and save its `key.txt` attachment to `~/.config/chezmoi/key.txt` (`~` is your home folder, `%USERPROFILE%` on Windows). Create the folder if it does not exist.
2. Download the company Claude Code package from the company Download Portal (`<Download Portal URL>`, written in the same KeePassXC entry notes) and run its installer as the package README says. It provides the credential helper `credential-process` in `~/claude-code-with-bedrock/`; chezmoi does not install or vendor it.
<!-- os-note -->
   **Ubuntu:** run `install.sh`. The helper must end up as `~/claude-code-with-bedrock/credential-process`: if the package leaves it as `credential-process*` with another suffix, rename it to exactly `credential-process`.
<!-- /os-note -->
3. Do not paste the key, the portal address or the ARNs anywhere in the repository.

## 6. Initialise chezmoi

Before this, clone your personal identity repository into `~/.config/chezmoi/identity` (`ssh -A` first, a one-time token as the fallback; see `identity.example/README.md` in the clone). `chezmoi init` stops with a message when `identity.toml` is missing or incomplete.

```sh
chezmoi init --source <clone>
```

`<clone>` is the clone from step 3. Always use `--source <clone>`; never `chezmoi init <url>`, which would create a second copy of the repository.

chezmoi renders `.chezmoi.toml.tmpl` into `~/.config/chezmoi/chezmoi.toml` and asks:

| Prompt | Answer |
| ------ | ------ |
| Role | `client`. (`node` is for a headless Debian machine and has no install guide yet.) There is no default: an empty or other answer stops `chezmoi init`. |
| Profiles | `poste`, `mobile`, both, or none. A machine with no profile gets the base configuration. |
| Opus inference profile ARN (empty to skip) | `poste` only. Paste it from the KeePassXC entry notes. |
| Sonnet inference profile ARN (empty to skip) | `poste` only. Same entry. |
| Haiku inference profile ARN (empty to skip) | `poste` only. Same entry. |

The answers are stored in `chezmoi.toml` and reused by every later `chezmoi init`. To be asked again, run `chezmoi init --source <clone> --prompt`. An empty ARN skips the Bedrock files (`~/.claude/settings.json` and the Bedrock blocks of the Zed settings).

The generated file looks like this (placeholders instead of real values):

```toml
sourceDir  = "<clone>"
encryption = "age"

[age]
useBuiltin = true
identity   = "<home>/.config/chezmoi/key.txt"
recipient  = "age1..."

[cd]
command = "nu"

[edit]
command = "hx"

# Windows only
[interpreters.nu]
command = "mise"
args    = ["exec", "aqua:nushell/nushell", "--", "nu"]

[data]
profiles = ["poste"]

[data.mpv]
hardware_decoding = "<d3d11va | videotoolbox | vaapi>"

# profile poste only
[data.bedrock]
opus_arn   = "<opus-inference-profile-arn>"
sonnet_arn = "<sonnet-inference-profile-arn>"
haiku_arn  = "<haiku-inference-profile-arn>"
```

`chezmoi.toml` is generated by `chezmoi init` and never copied between machines: it holds paths and answers that belong to one machine. To change an answer, rerun `chezmoi init --prompt`. To set a per-machine override (`locale`, `welcome_msg`, `ghr_root`, ...), use `chezmoi edit-config`: a later `chezmoi init` keeps it.

## 7. Review and apply

```sh
chezmoi diff
chezmoi apply
```

`chezmoi diff` shows what would change; read it before applying. `chezmoi apply` writes the configuration and then runs the install scripts: the two-pass `mise install`, the stable links in `~/.local/bin`, the Nushell integrations. The first apply can take a long time because some tools compile from source. If chezmoi asks about a file that changed since it last wrote it, answer the prompt; do not force the apply.

When it ends, open a new terminal, go to `<clone>` and run `just doctor`: every line should be `ok`.

**Profile `poste`: check Claude.** The dotfiles install no separate Claude Code command. On Ubuntu Zed runs Claude Code only as `Claude (nono)`, the adapter inside a nono sandbox (there is no `claude-acp` entry), and takes its Bedrock settings from `~/.claude/settings.json`, which chezmoi rendered from your ARNs.

1. In Zed, open the Agent Panel, start a new `Claude (nono)` thread and send a short message. An answer means the credential helper, Bedrock and the inference profile ARNs work together. The launcher renews the credentials in the background by default (`AGENT_RUN_CREDENTIALS=renew`, README "Credential renewal"); with `AGENT_RUN_CREDENTIALS=static` they last until they expire and you start a new thread.
2. Optional: pick a Bedrock model in the Agent Panel to test Zed's native Bedrock provider, which uses the same AWS profile.
3. If you also run Claude Code in a terminal, `/status` shows the resolved region.
4. In a new `Claude (nono)` thread ask which skills and instructions it sees. It must name `nushell` and `nushell-local`; if it does not, run `just doctor`.
5. Optional, renewal: keep one thread open across a credential expiry (the expiry is in Zed's agent log) and send a message after it. An answer means Claude reloaded the renewed credentials in the same session. `nu --no-config-file ~/.local/bin/agent-creds.nu status` shows the expiry and the supervisor log without secrets.

If the thread cannot authenticate, see the `poste` entries of the troubleshooting section.

**The Linux sandbox is not verified yet.** `Claude (nono)` uses nono's Landlock backend, but the sandbox tests (README, "Agent sandbox") have so far been run on macOS only: Landlock does not mediate pathname sockets, for example. The credential renewal, the per-launch nono directories (`~/.cache/nono-run`) and the agent's own Cargo home (`~/.cache/cargo-home-agent`) were measured on macOS only too. Until the Linux phase, `mcp__nushell__evaluate` still asks before each call here (it is allowed without a prompt on macOS only). `mcp.nu` still refuses to start outside a sandbox: if the Nushell MCP server fails to start in a thread, run it through the launcher in a terminal to see why: `nu --no-config-file ~/.local/bin/agent-run.nu dev-tools ~/.local/bin/nu --config ~/.config/nushell/mcp.nu --mcp`.

## After the apply

**FiraCode Nerd Font.** Alacritty and Zed use it ([Nerd Fonts: Linux](https://github.com/ryanoasis/nerd-fonts)):

```sh
mkdir -p ~/.local/share/fonts/FiraCode
curl -fsSL https://github.com/ryanoasis/nerd-fonts/releases/latest/download/FiraCode.tar.xz | tar -xJ -C ~/.local/share/fonts/FiraCode
fc-cache
```

Restart Alacritty and Zed.

**Login shell.** Leave it as it is: bash on Ubuntu. Nushell is never the login shell; Alacritty, Zed and Helix start it explicitly. chezmoi manages a short `~/.profile` that puts the mise shims, `~/.local/bin` and `~/.cargo/bin` on `PATH` for graphical applications; log out and back in once so the desktop session reads it.

**Updates later:** `sudo apt-get update && sudo apt-get upgrade`, `rustup update`, `mise self-update`, `chezmoi upgrade`; for the tools managed by the repository use `system_upgrade` in Nushell.

## Troubleshooting

**GitHub rate limit.** Anonymous GitHub API requests are limited to 60 per hour, and the first `mise install` can exceed that. Check `gh auth status`. If you are not logged in, run `mise x gh -- gh auth login --git-protocol ssh --skip-ssh-key`, then `chezmoi apply` again: the install script passes the token of `gh auth token` to `mise` for its own process only.

**`ssh-add -l` is empty or cannot connect.**
- The database is locked or closed: with the options of step 2 KeePassXC removes the keys from the agent on lock. Unlock it.
- **Enable SSH Agent integration** is not ticked in the KeePassXC settings, or the entry's **SSH Agent** tab has no attached key.
- `keepassxc-minimal` is installed instead of `keepassxc-full`: it has no SSH Agent (`dpkg -s keepassxc-full`; reinstall as in step 1).
- A failed Git or ssh command that prints `Load key "...pub": invalid format` followed by `Permission denied (publickey)` means ssh found no matching key in the agent. It is the same cause.

**`SSH_AUTH_SOCK` is empty or points to the wrong agent.** The session agent is the only one this setup supports.
- Which agent does the terminal use? `echo "$SSH_AUTH_SOCK"`. Expected: `/run/user/<uid>/gcr/ssh`. Any other path means another agent is in use, for example one started by a shell profile or by a different keyring component; KeePassXC loads the keys into whatever `SSH_AUTH_SOCK` names, so remove the extra agent from your profile.
- Which agent does the session export? `systemctl --user show-environment | grep '^SSH_AUTH_SOCK'`.
- Is the session agent up? `systemctl --user status gcr-ssh-agent.socket`. If it is inactive, `systemctl --user start gcr-ssh-agent.socket`, then open a new terminal.
- An empty variable usually means the terminal does not belong to the desktop session (a plain SSH login, a `su` shell). Open a terminal from the desktop, or log out and back in.

**`poste`: Claude Agent in Zed (or Claude Code) fails to authenticate.**
- The company session expired. Run the helper once, the same command `awsAuthRefresh` runs, without printing its output: `~/claude-code-with-bedrock/credential-process --profile claude-code > /dev/null`. Complete the sign-in it asks for, then start a new thread. In the default `renew` mode a failed renewal ends in `supervisor.log` (`agent-creds.nu status`): the session of a thread whose renewal gave up cannot recover, sign in again and start a new thread. Read `supervisor.log` with `nu --no-config-file ~/.local/bin/agent-creds.nu status`, which shows its last lines during the session; `last-failure.log` exists only when a supervisor gave up. "expired ... (machine asleep?), renewing now" means the machine really slept (it renews by itself at the wake, nothing to do); "expired ... ago, renewing now" without the question means a slow helper call, not a sleep. "renewal failed" lines mean the helper failed, and only then sign in again. "renewed ... the helper took 16min" or "did not answer within 30min" means the helper waited for a sign-in: complete it when the browser asks. The helper is stopped when the agent ends or after 30 minutes; "agent-guard missing" means `~/.local/bin/agent-guard` is not built (the launcher then starts the supervisor through `sh`, the only shell left in production, and the helper runs without a limit): `chezmoi apply` (needs `cargo`) or `just agent-guard`. `just doctor` also says "agent-guard is older than tools/agent-guard" when a build failed after a change of the sources (chezmoi does not retry on its own): run `just agent-guard`, it prints the compiler error. If Zed ends an agent while its helper waits for a sign-in, the guard stops the helper; only a SIGKILL sent to the guard itself would leave it running. To go back to the previous behaviour set `AGENT_RUN_CREDENTIALS=static`.
- The helper is missing or misnamed. The templates call exactly `~/claude-code-with-bedrock/credential-process`; rename the file from the package if needed (step 5).
- Wrong region: `AWS_REGION` in `~/.claude/settings.json` comes from `.chezmoidata/bedrock.toml` and must be the region of your inference profile ARNs. Claude Code uses `AWS_REGION` first ([Claude Code on Amazon Bedrock](https://code.claude.com/docs/en/amazon-bedrock)).
- The model resolves to a built-in or global profile instead of your ARN. This happens when an ARN is empty: the Bedrock files are not rendered, and Claude Code falls back to its default model IDs. Run `chezmoi init --source <clone> --prompt`, enter the three ARNs, then `chezmoi apply`.
