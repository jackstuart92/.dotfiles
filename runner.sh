#!/usr/bin/env bash
# Opt-in: set this Mac up as a self-hosted GitHub Actions runner.
# Not run by install.sh. Run it while logged in as a dedicated macOS user.
#
# PRIVATE REPOSITORIES ONLY: a pull request from a fork of a public repository
# can run code on a self-hosted runner.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
RUNNER_DIR="$HOME/actions-runner"

die() {
    echo "❌ $1" >&2
    exit 1
}

# An anonymous API request only succeeds for public repositories.
require_private_repo() {
    local repo="$1" status
    [[ "$repo" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]] || die "Expected OWNER/REPO, got '$repo'."
    status=$(curl -sS -o /dev/null -w '%{http_code}' "https://api.github.com/repos/$repo") \
        || die "Could not reach GitHub to check that $repo is private."
    case "$status" in
        404) ;;
        200) die "$repo is public. Self-hosted runners must only serve private repositories." ;;
        *) die "Could not confirm that $repo is private (HTTP $status). Try again later." ;;
    esac
}

# Append a line to ~/.zprofile once.
add_to_zprofile() {
    grep -qxF "$1" "$HOME/.zprofile" 2>/dev/null || echo "$1" >> "$HOME/.zprofile"
}

install_tools() {
    if ! xcode-select -p >/dev/null 2>&1; then
        xcode-select --install || true
        die "Finish the Command Line Tools dialog, then run this script again."
    fi

    if ! command -v brew >/dev/null 2>&1 && [ ! -x /opt/homebrew/bin/brew ] && [ ! -x /usr/local/bin/brew ]; then
        /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
    fi

    local brew_bin
    brew_bin=$(command -v brew || true)
    [ -n "$brew_bin" ] || brew_bin=/opt/homebrew/bin/brew
    [ -x "$brew_bin" ] || brew_bin=/usr/local/bin/brew
    eval "$("$brew_bin" shellenv)"
    add_to_zprofile "eval \"\$($brew_bin shellenv)\""

    brew bundle --file "$SCRIPT_DIR/runner/Brewfile"

    mise use -g node@lts java@21
    # shellcheck disable=SC2016  # expands when the profile runs, not now
    add_to_zprofile 'eval "$(mise activate zsh --shims)"'
    eval "$(mise activate bash --shims)"
}

download_runner() {
    [ -x "$RUNNER_DIR/config.sh" ] && return

    local arch release asset url digest tarball
    case "$(uname -m)" in
        arm64) arch=arm64 ;;
        *) arch=x64 ;;
    esac

    release=$(curl -fsSL https://api.github.com/repos/actions/runner/releases/latest)
    asset=$(echo "$release" | jq -c --arg prefix "actions-runner-osx-$arch-" \
        '.assets[] | select(.name | startswith($prefix) and endswith(".tar.gz"))')
    url=$(echo "$asset" | jq -r '.browser_download_url')
    digest=$(echo "$asset" | jq -r '.digest // empty')
    [ -n "$url" ] && [ -n "$digest" ] || die "Could not find a runner download with a checksum."

    mkdir -p "$RUNNER_DIR"
    tarball="$RUNNER_DIR/runner.tar.gz"
    curl -fL -o "$tarball" "$url"
    echo "${digest#sha256:}  $tarball" | shasum -a 256 -c - || die "Runner checksum mismatch."
    tar -xzf "$tarball" -C "$RUNNER_DIR"
    rm "$tarball"
}

register_runner() {
    local repo="$1" name token

    read -rp "Runner name [$(hostname -s)]: " name
    name=${name:-$(hostname -s)}

    echo "Get a token from https://github.com/$repo/settings/actions/runners/new"
    read -rsp "Registration token (expires after one hour): " token
    echo
    [ -n "$token" ] || die "No token entered."

    # The name and labels become the positional parameters for config.sh.
    set -- --name "$name"
    if [ -d /Applications/Xcode.app ]; then
        set -- "$@" --labels xcode
    fi

    cd "$RUNNER_DIR"
    # Passed through the environment so the token does not show up in `ps`.
    ACTIONS_RUNNER_INPUT_TOKEN="$token" ./config.sh \
        --url "https://github.com/$repo" --unattended "$@"
    ./svc.sh install
    ./svc.sh start
    ./svc.sh status
}

main() {
    [ "$(uname -s)" = "Darwin" ] || die "This script only runs on macOS."
    [ "$(id -u)" -ne 0 ] || die "Do not run this with sudo."
    [ ! -f "$RUNNER_DIR/.runner" ] || die "A runner is already configured in $RUNNER_DIR."

    echo "Workflow jobs run as '$(id -un)' and can read everything this user can."
    echo "Use a separate macOS user that holds none of your files or logins."
    read -rp "Continue as '$(id -un)'? (y/n): " choice
    [[ "$choice" =~ ^[Yy]$ ]] || exit 0

    local repo
    read -rp "Private repository to serve (OWNER/REPO): " repo
    require_private_repo "$repo"

    install_tools
    download_runner
    register_runner "$repo"

    read -rp "Stop this Mac sleeping? Needs sudo. (y/n): " choice
    if [[ "$choice" =~ ^[Yy]$ ]]; then
        sudo pmset -a sleep 0 disksleep 0
    fi

    echo "✅ Runner registered. In workflows use: runs-on: [self-hosted, macOS]"
    echo "For it to come back after a restart, this user must be logged in (see README)."
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
