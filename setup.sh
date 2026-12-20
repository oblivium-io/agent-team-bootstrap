#!/usr/bin/env bash
# setup.sh: a fresh machine to a project's agents running as their own OS user.
# Generic: nothing in it names a project. The project's own steps live in its repo's
# team.toml, section [bootstrap] (read from GitHub, no clone needed):
#   owner  = ["<command>", ...]   run as the owner in ~/Dev/<project>-owner (the owner's checkout)
#   agents = ["<command>", ...]   run as <project>-agents in its home
#   tools = ["<command>", ...]    must exist on every OS (reported, not installed)
#   tools_darwin / tools_linux    the same, on that OS only
#   next = "<text>"               printed at the end of each run (the manual steps that follow)
# In commands, {project} is the project and {args} the extra arguments given to setup.sh.
# The owner's commands get the machine's 1Password service-account token on stdin (empty
# when none was pasted: keep the current one).
#
#   curl -fsSL <this file's raw URL> | bash -s <project> [--repo <org/name>] [args...]
#
# Run it twice: first as the owner (an admin: installs Homebrew if missing and git, gh,
# mise and op, signs gh in, clones or updates the owner's checkout, runs owner), then as
# <project>-agents in its own session (checks the tools, runs agents). The repo defaults
# to oblivium-io/<project>. Run again any time: every step leaves what exists alone.
# The one secret pasted is the machine's 1Password service-account token (the owner's run
# asks, hidden; the project's owner commands store it for the agents, at
# ~/.config/<project>-agents/op-token). With it the agents' run takes their GitHub identity
# from the vault <project>-agents: item "github" (field credential: the token gh signs in
# with, kept at ~/.config/<project>-agents/gh-token) and item "ssh-key" (an SSH Key item:
# ~/.ssh/<project>-agents and .pub), refreshed on every run (a rotation is one rerun).
# Overrides (tests): SETUP_BREW_URL, SETUP_BREW_DIRS, SETUP_TTY (where the token is read).
set -euo pipefail

say() { echo "setup: $*"; }
die() {
  echo "setup: $*" >&2
  exit 1
}

# the [bootstrap] section of a team.toml on stdin -> "key<TAB>value" lines, one per array
# element (arrays may span lines); only plain "..." strings, which is all it holds
bootstrap_keys() {
  awk '
    /^[[:space:]]*\[/ { sec = $0; gsub(/[[:space:]]|\[|\]/, "", sec); next }
    sec != "bootstrap" { next }
    /^[[:space:]]*(#|$)/ { next }
    {
      line = $0
      if (!inarr) {
        if (!match(line, /^[[:space:]]*[A-Za-z_]+[[:space:]]*=/)) next
        key = substr(line, RSTART, RLENGTH); gsub(/[[:space:]=]/, "", key)
        line = substr(line, RSTART + RLENGTH)
        if (line ~ /^[[:space:]]*\[/) inarr = 1
      }
      while (match(line, /"([^"\\]|\\.)*"/)) {
        v = substr(line, RSTART + 1, RLENGTH - 2); gsub(/\\"/, "\"", v)
        print key "\t" v
        line = substr(line, RSTART + RLENGTH)
      }
      if (inarr && line ~ /\]/) inarr = 0
    }'
}

values() { awk -F'\t' -v k="$1" '$1 == k { print substr($0, length(k) + 2) }' <<<"$conf"; }

# the commands' input is the terminal (curl | bash: stdin is this script)
on_tty() { if { : </dev/tty; } 2>/dev/null; then "$@" </dev/tty; else "$@" </dev/null; fi; }

brew_path() {
  local b
  for b in ${SETUP_BREW_DIRS:-/opt/homebrew/bin /usr/local/bin /home/linuxbrew/.linuxbrew/bin}; do
    if [ -x "$b/brew" ]; then case ":$PATH:" in *":$b:"*) ;; *) PATH=$b:$PATH ;; esac; fi
  done
}

install_tools() {
  local need=() t
  for t in git gh mise op; do command -v "$t" >/dev/null || need+=("$t"); done
  if [ ${#need[@]} -eq 0 ]; then
    say "git, gh, mise and op are there"
    return
  fi
  say "installing ${need[*]}"
  if [ "$os" = Darwin ]; then
    if ! command -v brew >/dev/null; then
      on_tty /bin/bash -c "$(curl -fsSL "${SETUP_BREW_URL:-https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh}")"
      brew_path
    fi
    local pk=()
    for t in "${need[@]}"; do [ "$t" = op ] && pk+=(1password-cli) || pk+=("$t"); done
    # never upgrade what else is installed (an upgrade once broke ffmpeg)
    HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_UPGRADE=1 on_tty brew install "${pk[@]}"
  elif command -v pacman >/dev/null; then
    local pk=() aur=""
    for t in "${need[@]}"; do
      case $t in gh) pk+=(github-cli) ;; op) aur=1password-cli ;; *) pk+=("$t") ;; esac
    done
    [ ${#pk[@]} -eq 0 ] || on_tty sudo pacman -S --needed --noconfirm "${pk[@]}"
    if [ -n "$aur" ]; then
      if command -v yay >/dev/null; then on_tty yay -S --needed --noconfirm "$aur"; else say "install 1password-cli from the AUR yourself (no yay)"; fi
    fi
  else
    die "no Homebrew or pacman: install ${need[*]} yourself, then run this again"
  fi
}

check_tools() {
  local miss=() t
  for t in git gh mise op $(values tools) $(values "tools_$(tr '[:upper:]' '[:lower:]' <<<"$os")"); do
    command -v "$t" >/dev/null || miss+=("$t")
  done
  [ ${#miss[@]} -eq 0 ] || say "missing: ${miss[*]} (the owner's run installs git, gh, mise and op; the rest by hand)"
  [ ${#miss[@]} -eq 0 ]
}

# the machine's 1Password token, hidden, from the terminal; '' (keep the current one) when
# there is no terminal or Enter alone
ask_token() {
  local tty=${SETUP_TTY:-/dev/tty}
  token=""
  { : <"$tty"; } 2>/dev/null || return 0
  printf "setup: the machine's 1Password service-account token (ops_..., hidden; Enter keeps the agents' current one): " >&2
  IFS= read -rs token <"$tty" || true
  echo >&2
  case $token in '' | ops_*) ;; *) die "that is not a service-account token (ops_...): nothing done" ;; esac
}

# <file> <mode> <op reference>: the value from 1Password, replacing the file only when it changed
from_op() {
  local f=$1 tmp
  mkdir -p "$(dirname "$f")"
  chmod 700 "$(dirname "$f")"
  tmp=$(mktemp "$f.XXXXXX")
  if ! op read --no-newline "$3" >"$tmp" || [ ! -s "$tmp" ]; then
    rm -f "$tmp"
    die "can't read $3 (the vault and item: setup.sh's header)"
  fi
  # an SSH key ends in a newline, or ssh refuses it
  [ -z "$(tail -c1 "$tmp")" ] || echo >>"$tmp"
  chmod "$2" "$tmp"
  if cmp -s "$tmp" "$f"; then rm -f "$tmp"; else
    mv "$tmp" "$f" || die "can't write $f"
    say "$f from 1Password"
  fi
}

# the agents' GitHub identity from their vault, with the token the owner's run stored
agents_sign_in() {
  local conf_dir=$HOME/.config/$agents vault=$agents
  if [ -z "${OP_SERVICE_ACCOUNT_TOKEN:-}" ]; then
    [ -s "$conf_dir/op-token" ] || die "no 1Password token ($conf_dir/op-token): the owner's run asks for it"
    OP_SERVICE_ACCOUNT_TOKEN=$(cat "$conf_dir/op-token")
    export OP_SERVICE_ACCOUNT_TOKEN
  fi
  op whoami >/dev/null 2>&1 || die "1Password refuses the machine's token: the owner's run again, with a new one"
  from_op "$conf_dir/gh-token" 600 "op://$vault/github/credential"
  from_op "$HOME/.ssh/$agents" 600 "op://$vault/ssh-key/private key?ssh-format=openssh"
  from_op "$HOME/.ssh/$agents.pub" 644 "op://$vault/ssh-key/public key"
  if [ "$(gh auth token 2>/dev/null)" != "$(cat "$conf_dir/gh-token")" ]; then
    gh auth login --with-token <"$conf_dir/gh-token" || die "GitHub refuses the token in 1Password ($vault/github)"
    say "gh signed in"
  fi
}

run_list() {
  local key=$1 dir=$2 c n=0
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    c=${c//\{project\}/$project}
    c=${c//\{args\}/$args}
    say "$key: $c"
    if [ "$key" = owner ]; then
      (cd "$dir" && if [ -n "$token" ]; then printf '%s\n' "$token"; fi | bash -c "$c") || die "$key step failed: $c"
    else
      (cd "$dir" && on_tty bash -c "$c") || die "$key step failed: $c"
    fi
    n=$((n + 1))
  done <<<"$(values "$key")"
  [ "$n" -gt 0 ] || die "team.toml's [bootstrap] has no $key commands"
}

main() {
  project=${1:-}
  case $project in '' | -* | *[![:lower:][:digit:]-]*)
    echo "setup: usage: setup.sh <project> [--repo <org/name>] [args...]; project is a-z, 0-9, -" >&2
    exit 2
    ;;
  esac
  shift
  repo=oblivium-io/$project
  if [ "${1:-}" = --repo ]; then
    [ -n "${2:-}" ] || die "--repo needs <org/name>"
    repo=$2
    shift 2
  fi
  args=""
  [ $# -eq 0 ] || args=$(printf '%q ' "$@")
  args=${args% }
  os=$(uname)
  me=$(id -un)
  agents=$project-agents
  brew_path

  if [ "$me" = "$agents" ]; then
    for t in gh op; do command -v $t >/dev/null || die "no $t: run setup.sh as the owner first"; done
    agents_sign_in
  else
    install_tools
    gh auth status >/dev/null 2>&1 || on_tty gh auth login --git-protocol https --web
  fi

  conf=$(gh api -H "Accept: application/vnd.github.raw" "repos/$repo/contents/team.toml" | bootstrap_keys) ||
    die "can't read team.toml from $repo"
  [ -n "$conf" ] || die "$repo's team.toml has no [bootstrap] section"

  if [ "$me" = "$agents" ]; then
    check_tools || die "tools missing (above)"
    run_list agents "$HOME"
  else
    local dir=$HOME/Dev/$project-owner
    if [ -d "$dir/.git" ]; then
      git -C "$dir" pull -q --ff-only || die "can't update $dir (diverged or local changes?): fix it, then run again"
      say "updated $dir"
    else
      mkdir -p "$HOME/Dev"
      on_tty gh repo clone "$repo" "$dir" -- -q || die "can't clone $repo into $dir"
      say "cloned $dir"
    fi
    check_tools || say "carrying on: the agents' run needs those"
    ask_token
    run_list owner "$dir"
    token=""
  fi
  local next
  next=$(values next)
  [ -z "$next" ] || say "next: $next"
}

# the whole script is read before anything runs (curl | bash feeds it on stdin)
main "$@"
