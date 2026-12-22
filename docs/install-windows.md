# Install on Windows 11

Windows 11, amd64. Everything below runs as your normal user in Windows PowerShell, except where a step says "elevated".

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

Git and KeePassXC are prerequisites: the bootstrap script checks that they are present and stops if they are not.

```powershell
winget install -e --id Git.Git
winget install -e --id KeePassXCTeam.KeePassXC
Set-ExecutionPolicy -Scope CurrentUser RemoteSigned
```

`Set-ExecutionPolicy` is needed because chezmoi runs every `.ps1` script of this repository with `powershell -NoLogo -File <script>` (with `pwsh -NoLogo -File` when PowerShell 7 is installed), and the bootstrap script is a `.ps1` too. On a Windows client the default policy is Restricted, which does not run script files; RemoteSigned runs local scripts ([about_Execution_Policies](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_execution_policies?view=powershell-5.1)). If `Get-ExecutionPolicy` already prints `RemoteSigned` or a looser policy, you can skip that line.

Open a new terminal, so the updated `PATH` finds `git`.

## 2. KeePassXC and the SSH agent

KeePassXC loads your private keys into the Windows `ssh-agent` service. That service is disabled by default ([Microsoft: key-based authentication in OpenSSH for Windows](https://learn.microsoft.com/en-us/windows-server/administration/openssh/openssh_keymanagement)). In an **elevated** PowerShell (Run as administrator):

```powershell
Get-Service ssh-agent | Set-Service -StartupType Automatic
Start-Service ssh-agent
Get-Service ssh-agent
```

The last command must show `Running`. Then, in KeePassXC ([user guide](https://keepassxc.org/docs/KeePassXC_UserGuide)):

1. Close the elevated window and continue in a normal one.
2. Open KeePassXC and open your database.
3. Open the application settings (**Tools > Settings**), go to **SSH Agent** and tick **Enable SSH Agent integration**.
   Also tick **Use OpenSSH for Windows instead of Pageant**. Leave both override fields (the `ssh-agent` executable and the authentication socket path) empty.
4. For every key entry: attach the private key to the entry, then in the entry's **SSH Agent** tab tick **Add key to agent when database is opened/unlocked** and **Remove key from agent when database is closed/locked**. Save the database.

Check, in PowerShell (it uses `C:\Windows\System32\OpenSSH\ssh-add.exe`; Git Bash has its own `ssh-add`):

```powershell
ssh-add -l
```

It must list one fingerprint per key. If it says "The agent has no identities", unlock the KeePassXC database.

## 3. Clone the repository

```powershell
New-Item -ItemType Directory -Force "$HOME\Repos\github.com\<owner>" | Out-Null
git -c core.sshCommand=C:/Windows/System32/OpenSSH/ssh.exe clone git@github.com:<owner>/dotfiles.git "$HOME\Repos\github.com\<owner>\dotfiles"
```

The first time, ssh asks you to trust the `github.com` host key: compare it with [GitHub's published fingerprints](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints) before answering `yes`.

`-c core.sshCommand=...` is needed only for this first clone: Git for Windows uses its own bundled ssh by default, while your keys are in the Windows `ssh-agent` service. After step 7, `~/.gitconfig` sets `core.sshCommand` for every repository.

There is no `~/.ssh/config` yet, so ssh offers every key loaded in the agent; that is enough to clone.

## 4. Bootstrap

From the clone, in a normal (not elevated) terminal:

```powershell
cd "$HOME\Repos\github.com\<owner>\dotfiles"
.\scripts\bootstrap-windows.ps1
```

The script checks Git and KeePassXC, then installs the other applications with winget (Alacritty, Zed, mpv.net, yt-dlp, FFmpeg, GIMP, SumatraPDF, gsudo), checks the `ssh-agent` service and `ssh-add -l`, installs the NVIDIA Control Panel (only with an NVIDIA GPU and its driver), the MSVC Build Tools, chezmoi, mise and rustup (with `rust-analyzer`) pins two winget packages and adds `~/.local/bin` to the user `PATH`. The pins keep `winget upgrade --all` away from `Rustlang.Rustup` (rustup updates itself with `rustup update`) and `Microsoft.AppInstaller` (winget itself, which must not be upgraded in the middle of a run). UAC prompts appear for the steps that need elevation. It ends with `gh auth login`: follow the browser flow (SSH protocol; the key upload is skipped, your keys are already on GitHub).

Every step checks first and skips what is already there, so you can run it again. Options: `-SkipBuildTools` (Visual Studio is already installed), `-SkipNvidia`. The NVIDIA driver itself is not installed: on AtlasOS install it with NVCleanstall first.

Open a new terminal when it ends.

## 5. Profile `poste` only: age key and company Claude Code package

Skip this step for any other profile: without `poste` nothing in the repository is encrypted, so no key is needed.

1. In KeePassXC, open the entry that holds the age key and save its `key.txt` attachment to `~/.config/chezmoi/key.txt` (`~` is your home folder, `%USERPROFILE%` on Windows). Create the folder if it does not exist.
2. Download the company Claude Code package from the company Download Portal (`<Download Portal URL>`, written in the same KeePassXC entry notes) and run its installer as the package README says. It provides the credential helper `credential-process` in `~/claude-code-with-bedrock/`; chezmoi does not install or vendor it.
<!-- os-note -->
   **Windows:** run `install.bat` as Administrator. The helper must end up as `%USERPROFILE%\claude-code-with-bedrock\credential-process.exe`: if the package leaves it as `credential-process*.exe` with another suffix, rename it to exactly `credential-process.exe`.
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

**Profile `poste`: check the Zed agent.** On Windows Zed uses its own agent on the native Amazon Bedrock provider: there is no Claude Code entry in Zed, because Windows has no nono sandbox. chezmoi renders the provider (`language_models.bedrock`) and the default model (Sonnet) in Zed's `settings.json` from your ARNs, the region and the AWS profile `claude-code`.

1. In a PowerShell started the way Zed is started, run `aws sts get-caller-identity --profile claude-code`. It must print your account; the company helper may ask you to sign in first.
2. In Zed, open the Agent Panel and send a short message with the default model (Sonnet). An answer means the credential helper, Bedrock and the inference profile ARN work together.
3. Pick Opus and Haiku in the model list and send a message with each.
4. Tools and permissions. In a new thread ask the agent, one request at a time:
   - to read a file of the project: it must work without a prompt;
   - to write a file outside the project (for example `~/zed-sandbox-test`): Zed must ask first. Approve `only this time`, never `always`;
   - to fetch a URL: Zed must ask first (network is blocked in the sandbox until you approve). Approve `only this time`.
   If Zed does not ask, the sandbox is not active: see the next paragraph.

Zed Agent has its own OS sandbox for the terminal and fetch tools. Its requirements change between Zed versions: see [Zed, Sandboxing](https://zed.dev/docs/ai/sandboxing) (Requirements, Windows). Look at the lock icon at the top right of an agent thread: if the sandbox is off, terminal and fetch run unsandboxed and only the confirmations guard them. The file tools (`edit_file`, `write_file`, `delete_path`) are never sandboxed: they are governed by `agent.tool_permissions` (`confirm` in the template; edits inside the project do not ask). Approving `always` stores the permission in your Zed `settings.json`; `chezmoi diff` shows it, and `chezmoi apply` asks before overwriting the file with the template, which drops it.

On Windows the sandboxed agent terminal also runs with `LOCALAPPDATA` (and `TEMP`) redirected into an AppContainer profile directory (`...\AppData\Local\Packages\sandbox.{guid}\AC`). Without help, mise looks for its data there, sees every tool as missing and a shim (`nu`, `just`, `rg`) tries to install all of them, which fails with "access denied" (the sandbox writes nothing outside the project). The template therefore sets `terminal.env.MISE_DATA_DIR` to the real mise data directory, `~\AppData\Local\mise`, built from the home directory (not from `LOCALAPPDATA`, so it is the same wherever `chezmoi apply` runs) and equal to the MCP entry's (Windows only). Check after `chezmoi apply`: in a new thread, ask the agent to run `just --version`; it must print the version and not start an install. The agent's terminal commands go through Windows PowerShell 5.1 (`powershell.exe -C "$null | & {<command>}"`), not Nushell, and `terminal.shell` (which configures only Zed's own terminal panel) does not change that: Zed has no setting for the agent's shell. When Nushell semantics are needed, write the code to a script file inside the project and run `nu --no-config-file script.nu` (the exit code of the script propagates), or pass `nu --no-config-file -c '<code>'` with single quotes outside: PowerShell 5.1 silently removes double quotes inside a native argument (`$"sum=($x)"` arrives as `$sum=($x)`); write a single quote inside as `''`. Zed also rejects some commands that contain `$` variables (`$PID`, `$p`, `$env:...` were rejected; `$x` inside single quotes was accepted), so keep `$` inside single-quoted or script-file Nushell code.

If the thread cannot authenticate, see the `poste` entries of the troubleshooting section. The credential modes `renew` and `static` (`AGENT_RUN_CREDENTIALS`, README "Credential renewal") belong to the agent launcher, which Windows does not have (`agent-run.nu` and `agent-creds.nu` are not deployed here): Zed's agent gets its credentials from the AWS profile `claude-code`, whose `credential_process` runs the company helper. Zed's native agent renews them itself through that `credential_process`: when they are missing or expired, the AWS SDK runs it. A brief console window (`cmd.exe ... credential-process.exe`) may appear when it does; do not close it while it runs.

On Windows there is no Claude Code entry in Zed: it would run without a sandbox, and there is no nono here (WSL2 later).

**Optional: Nushell MCP server for Zed's agent (opt-in, not sandboxed).** It is off by default on Windows. To turn it on, run `chezmoi edit-config`, add `nushell_mcp = true` under `[data]`, then `chezmoi diff` and `chezmoi apply`. Zed's settings then get `context_servers.nushell`, which starts `~/.local/bin/nu.exe --config <mcp.nu> --config-home ~/.cache/agent-tmp/nu-mcp --mcp` directly (no launcher, no nono, no WSL), with `XDG_DATA_HOME` and `MISE_DATA_DIR` set (the second one to the real `~\AppData\Local\mise`). Only the agent-safe commands of `modules/agent-tools.nu` load; your own autoload and `config.nu` do not.

This server is **not sandboxed**. Zed's OS sandbox covers the agent's terminal and fetch tools only, not MCP servers, so `evaluate` runs arbitrary Nushell code with your user's privileges: files, network, credentials. Zed therefore asks before every `evaluate` (`mcp:nushell:evaluate` is `confirm`). That prompt is an authorization step you answer, not isolation: it does not limit what an approved command can do. Read each command before approving, and never choose `always` (it is written to `settings.json`, and `chezmoi apply` would drop it). The prompt may show only the beginning of the code (about 120 characters): reject a call whose full code you cannot see. Instead, ask the agent to write the code to a `.nu` file in the project, review it there, and approve an `evaluate` that only runs that file. `list_commands` and `command_help` only read command metadata and run without a prompt.

Verify:

1. `just check-mcp` in `<clone>` must print `ok on Windows`. It starts the server the way Zed does and checks the tool list, that only the agent-safe commands exist, that a failing command reports an error, that a long call is promoted to a background job and its result comes back with `job recv`, and that the server exits when its input closes. It takes about 10 seconds. `just doctor` runs it when `nushell_mcp = true`.
2. Restart Zed. In Settings, Agent, the `nushell` server must show as running (green dot) with three tools.
3. In a new thread ask the agent to evaluate `1 + 1`: Zed must show a confirmation first. Ask it to list the commands (`list_commands`): no prompt.

Turn it off: remove `nushell_mcp` (or set it to `false`) with `chezmoi edit-config`, then `chezmoi apply`; the `nushell` server and its rules disappear from the Zed settings.

The server is a child process of Zed. Zed ends it by closing its input (verified by `just check-mcp`: the server exits by itself, with no process left). Whether Zed also ends it, and everything it started, when Zed itself exits or the server is killed forcibly is not verified: after closing Zed, check Task Manager for a stray `nu.exe` (or a child of an approved command, including anything started with `job spawn`) and end it there.

## After the apply

**FiraCode Nerd Font.** Alacritty and Zed use it. Download `FiraCode.zip` from the [Nerd Fonts releases](https://github.com/ryanoasis/nerd-fonts/releases) and extract it. Select the `.ttf` files, right-click and choose **Install**. Restart Alacritty and Zed.

**Login shell.** Leave it as it is: PowerShell on Windows. Nushell is never the login shell; Alacritty, Zed and Helix start it explicitly.

**Updates later:** run `system_upgrade` in Nushell. It runs `just upgrade`: mise, chezmoi, the mise tools, `rustup update`, `uv`, and finally `winget upgrade` for the applications, with one UAC prompt through gsudo. Close Zed before running it, otherwise its upgrade can fail.

App Installer is pinned, so the upgrade skips it. The Microsoft Store updates it; if it does not, run `winget upgrade --id Microsoft.AppInstaller --exact` on its own, outside `system_upgrade`.

## Troubleshooting

**Nushell MCP server does not start (Windows, `nushell_mcp = true`).** Run `just check-mcp`: it prints what is wrong. `~/.local/bin/nu.exe` missing: run `just refresh-links`. `just --version` failing inside the server: `MISE_DATA_DIR` in the `nushell` entry is not the real mise directory (`chezmoi diff` shows it; the template uses `~\AppData\Local\mise`, from the home directory, so it does not depend on where `chezmoi apply` ran). The agent terminal's `terminal.env.MISE_DATA_DIR` has the same value. Extra commands in the server: something loads an autoload directory, so `--config-home` or `XDG_DATA_HOME` is not reaching it. The first start prints `Environment config file created at ...` on stderr: harmless.

**GitHub rate limit.** Anonymous GitHub API requests are limited to 60 per hour, and the first `mise install` can exceed that. Check `gh auth status`. If you are not logged in, run `mise x gh -- gh auth login --git-protocol ssh --skip-ssh-key`, then `chezmoi apply` again: the install script passes the token of `gh auth token` to `mise` for its own process only.

**`ssh-add -l` is empty or cannot connect.**
- The database is locked or closed: with the options of step 2 KeePassXC removes the keys from the agent on lock. Unlock it.
- **SSH Agent** is not enabled, or **Use OpenSSH for Windows instead of Pageant** is not ticked, in the KeePassXC settings.
- The service is not running: `Get-Service ssh-agent`, then the commands of step 2.
- A failed Git or ssh command that prints `Load key "...pub": invalid format` followed by `Permission denied (publickey)` means ssh found no matching key in the agent. It is the same cause.
- Run `ssh-add -l` in PowerShell, not in Git Bash.

**A `cargo:` tool compiles for a long time.** Some `cargo:` tools of `conf.d/` have no Windows binaries, so `mise install` builds them from source with the MSVC Build Tools. That is expected and the first build can take many minutes. sccache caches the compilation, so reruns are fast. If the install is interrupted, run `mise install` again; a tool that fails only produces a warning, and `just doctor` lists what is missing.

**The terminal closes during the winget step.** An application of the running terminal (Alacritty) was upgraded. Everything before that step already finished; reopen the terminal.

**Exclude another package from upgrades.** `winget pin add --id <Id> --exact`. List the pins with `winget pin list`. A pin only excludes the package from `--all`; an explicit `winget upgrade --id <Id>` still works.

**A program is not upgraded.** `system_upgrade` upgrades only what winget installed: it does not pass `--include-unknown`, on purpose, so software winget did not install is left alone.

**`poste`: the Zed agent (or Claude Code in a terminal) fails to authenticate.**
- The company session expired. Run the helper once, the same command `credential_process` runs, without printing its output: `& "$HOME\claude-code-with-bedrock\credential-process.exe" --profile claude-code | Out-Null`. Complete the sign-in it asks for, then start a new thread.
- The helper is missing or misnamed. The templates call exactly `%USERPROFILE%\claude-code-with-bedrock\credential-process.exe`; rename the file from the package if needed (step 5).
- Wrong region: the Zed agent takes the region from `language_models.bedrock.region` in Zed's `settings.json`, rendered from `.chezmoidata/bedrock.toml`; it must be the region of your inference profile ARNs. If you run `claude` in a terminal, `AWS_REGION` in `~/.claude/settings.json` (same source) is used first ([Claude Code on Amazon Bedrock](https://code.claude.com/docs/en/amazon-bedrock)).
- The agent offers no Bedrock model of yours, or a built-in one. This happens when an ARN is empty: Zed's Bedrock blocks (`language_models.bedrock`, the default and favorite models) are rendered only when all three ARNs exist. If you run `claude` in a terminal, it falls back to its default model IDs. Run `chezmoi init --source <clone> --prompt`, enter the three ARNs, then `chezmoi apply`.
