# Personal identity repository

The dotfiles are shared by the team; who *you* are is not. Your name, e-mail and public
SSH keys live in a small repository of your own, which chezmoi reads from
`~/.config/chezmoi/identity/` (a fixed path).

- The repository is **private**, on **your own personal git host**. Never on
  `posteitaliane.ghe.com`: personal data does not belong on the company server.
- It holds **public data only**: names, e-mails, public keys, `allowed_signers`. No
  private key, no token, no password. Nothing personal is ever encrypted with the team
  age key.
- `identity.example/` here is the template: copy `identity.toml` and `ssh/` to the root
  of your repository and fill them in (see the comments in `identity.toml`).

## What chezmoi does with it

chezmoi renders the public keys and `allowed_signers` from this repository into fixed
files in `~/.ssh` (source templates in `private_dot_ssh/`, no external download):

| In `identity.toml`        | Rendered to              | Only when                    |
|---------------------------|--------------------------|------------------------------|
| `git.allowed_signers`     | `~/.ssh/allowed_signers` | `git.signing_key` is set     |
| `git.signing_key`         | `~/.ssh/id_signing.pub`  | `git.signing_key` is set     |
| `github.key`              | `~/.ssh/id_github.pub`   | `github.key` is set          |
| `poste.key`               | `~/.ssh/id_poste.pub`    | the `poste` profile is on    |

- Without `github.key`, ssh offers `id_signing.pub` to github.com.
- The files in your repository keep their names: there is nothing to rename or migrate.
- A file named in `identity.toml` that does not exist makes chezmoi stop with an error.
- Public keys deployed earlier under their original names stay in `~/.ssh`, unmanaged.
  Once Git signing and ssh work with the new files, remove the obsolete ones by hand.
  chezmoi does not delete them.

## Clone it on a new machine

The identity must be there **before** `chezmoi init`, which checks it.

1. **First choice: `ssh -A`.** From a machine that already has your key, forward the
   agent and clone over SSH. The forwarding is used only for this bootstrap.
   The key must be loaded in the agent; with KeePassXC enable "confirm on use", so each
   use of the key asks you.

   ```sh
   ssh -A <new-machine>
   git clone git@<your-host>:<you>/identity.git ~/.config/chezmoi/identity
   ```

2. **Fallback: HTTPS with a one-time token.** Create a read-only token on your host, type
   it when asked (it is not stored), then delete the token:

   ```sh
   git -c credential.helper= clone https://<your-host>/<you>/identity.git ~/.config/chezmoi/identity
   ```

Then run `chezmoi init` and answer the prompts (role, profiles).

## When something is wrong

- Missing or incomplete `identity.toml`: `chezmoi init`, `apply`, `diff` and `managed`
  stop with a message that names the missing key (`git.name`, `git.email`,
  `git.allowed_signers`, `[poste]`). Fix the file in your identity repository.
- A wrong answer to a prompt (role, profiles, ARNs): run `chezmoi init --prompt`, or edit
  the stored answers with `chezmoi edit-config`.
- Locale and greeting are not identity: set `locale` and `welcome_msg` under `[data]` in
  `~/.config/chezmoi/chezmoi.toml` (`chezmoi edit-config`).
