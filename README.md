# agent-team-bootstrap

`setup.sh` takes a fresh macOS or Linux machine to a project's coding agents running as
their own OS user, `<project>-agents`.

```sh
curl -fsSL https://raw.githubusercontent.com/oblivium-io/agent-team-bootstrap/main/setup.sh | bash -s <project> [--repo <org/name>] [args...]
```

Run it twice:

1. As the owner (an admin account). It installs Homebrew if it is missing, plus git, gh,
   mise and the 1Password CLI. Then it signs gh in, clones or updates the owner's checkout
   `~/Dev/<project>-owner`. Before anything of the project's runs, it lists the commits since
   your last run that changed those steps (on a first run, the steps themselves) and goes on
   only after a `yes`. Then it installs the project's Homebrew tools (macOS) and runs its owner
   steps. It asks once, hidden, for the machine's 1Password service-account token.
2. As `<project>-agents`, in its own session. It checks the tools, takes the agents' GitHub
   token and SSH key from the 1Password vault `<project>-agents` (items `github` and
   `ssh-key`) and runs the project's agents steps.

Run it again any time: each step leaves alone what already exists, and a rerun refreshes
the token and key from the vault.

The project's own steps live in its repo's `team.toml`, in the section `[bootstrap]`
(`owner`, `agents`, `tools`, `brew`, `next`). `setup.sh`'s header
describes them. The repo defaults to `oblivium-io/<project>`.

This repo holds a published copy: changes are made in the project and copied here.
