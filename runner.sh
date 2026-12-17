#!/usr/bin/env bash
# Opt-in: run a self-hosted GitHub Actions runner on this Mac as its own user.
# Run from your own Administrator account: ./runner.sh   (undo: ./runner.sh remove)
#
# It creates a Standard user, installs the tools with your Homebrew, registers
# the runner and starts it at boot. Nobody has to log in as that user.
#
# PRIVATE REPOSITORIES ONLY: a pull request from a fork of a public repository
# can run code on a self-hosted runner.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
RUNNER_USER=runner
RUNNER_HOME="/Users/$RUNNER_USER"
RUNNER_DIR="$RUNNER_HOME/actions-runner"
SERVICE=local.github-runner
PLIST="/Library/LaunchDaemons/$SERVICE.plist"

die() {
    echo "❌ $1" >&2
    exit 1
}

confirm() {
    local choice
    read -rp "$1 (y/n): " choice
    [[ "$choice" =~ ^[Yy]$ ]]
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

# Run a command as the runner user, with none of your environment.
as_runner() {
    (cd / && sudo -u "$RUNNER_USER" env -i \
        HOME="$RUNNER_HOME" USER="$RUNNER_USER" LOGNAME="$RUNNER_USER" LANG=en_US.UTF-8 \
        PATH="$RUNNER_PATH" "$@")
}

# Run the runner's config.sh. The token goes over stdin to keep it out of `ps`.
runner_config() {
    local token
    read -rsp "Paste the token: " token
    echo
    [ -n "$token" ] || die "No token entered."
    # shellcheck disable=SC2016  # expands in the runner user's shell
    printf '%s\n' "$token" | as_runner bash -c '
        read -r ACTIONS_RUNNER_INPUT_TOKEN
        export ACTIONS_RUNNER_INPUT_TOKEN
        cd "$1" && shift && ./config.sh "$@"' _ "$RUNNER_DIR" "$@"
}

create_user() {
    if id "$RUNNER_USER" >/dev/null 2>&1; then
        [[ " $(id -Gn "$RUNNER_USER") " != *" admin "* ]] \
            || die "User '$RUNNER_USER' is an Administrator. It must be a Standard user."
        return
    fi
    # The password is random and thrown away: nobody logs in as this user.
    sudo sysadminctl -addUser "$RUNNER_USER" -fullName "GitHub Runner" \
        -home "$RUNNER_HOME" -password "$(openssl rand -base64 24)"
    sudo createhomedir -c -u "$RUNNER_USER" >/dev/null
    sudo dscl . create "/Users/$RUNNER_USER" IsHidden 1
    sudo chmod 700 "$RUNNER_HOME"
}

download_runner() {
    as_runner test -x "$RUNNER_DIR/config.sh" && return

    local arch release asset url digest tmp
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

    tmp=$(mktemp -d)
    curl -fL -o "$tmp/runner.tar.gz" "$url"
    echo "${digest#sha256:}  $tmp/runner.tar.gz" | shasum -a 256 -c - || die "Runner checksum mismatch."
    as_runner mkdir -p "$RUNNER_DIR"
    # Your shell opens the archive: the runner user can't read your temp folder.
    as_runner tar -xzf - -C "$RUNNER_DIR" < "$tmp/runner.tar.gz"
    rm -rf "$tmp"
}

# A LaunchDaemon starts at boot and runs as the runner user without a login.
service_plist() {
    cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$SERVICE</string>
    <key>UserName</key><string>$RUNNER_USER</string>
    <key>WorkingDirectory</key><string>$RUNNER_DIR</string>
    <key>ProgramArguments</key><array><string>$RUNNER_DIR/runsvc.sh</string></array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>HOME</key><string>$RUNNER_HOME</string>
        <key>LANG</key><string>en_US.UTF-8</string>
    </dict>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>StandardOutPath</key><string>$RUNNER_HOME/runner.log</string>
    <key>StandardErrorPath</key><string>$RUNNER_HOME/runner.log</string>
</dict>
</plist>
PLIST
}

setup() {
    local repo name brew_prefix

    command -v brew >/dev/null 2>&1 || die "Install Homebrew first (./install.sh)."
    brew_prefix=$(brew --prefix)
    [ -O "$brew_prefix/Cellar" ] || die "Run this from the account that owns Homebrew."
    RUNNER_PATH="$RUNNER_HOME/.local/share/mise/shims:$brew_prefix/bin:$brew_prefix/sbin:/usr/bin:/bin:/usr/sbin:/sbin"

    read -rp "Private repository to serve (OWNER/REPO): " repo
    require_private_repo "$repo"

    echo "This creates the '$RUNNER_USER' user if needed, installs runner/Brewfile,"
    echo "and makes $HOME readable only by you (chmod 700)."
    confirm "Continue?" || exit 0
    sudo -v

    brew bundle --no-upgrade --file "$SCRIPT_DIR/runner/Brewfile"
    chmod 700 "$HOME"
    create_user
    ! as_runner test -f "$RUNNER_DIR/.runner" || die "A runner is already configured. Run: ./runner.sh remove"
    as_runner mise use -g node@lts java@21
    download_runner

    read -rp "Runner name [$(hostname -s)]: " name
    set -- --name "${name:-$(hostname -s)}"
    if [ -d /Applications/Xcode.app ]; then
        set -- "$@" --labels xcode
    fi
    echo "Open https://github.com/$repo/settings/actions/runners/new"
    echo "Don't run the commands there. Under 'Configure', copy only the value after --token."
    runner_config --url "https://github.com/$repo" --unattended "$@"

    as_runner cp "$RUNNER_DIR/bin/runsvc.sh" "$RUNNER_DIR/runsvc.sh"
    service_plist | sudo tee "$PLIST" >/dev/null
    sudo chown root:wheel "$PLIST"
    sudo chmod 644 "$PLIST"
    sudo launchctl bootstrap system "$PLIST"

    if confirm "Stop this Mac sleeping? Jobs can't run while it sleeps."; then
        sudo pmset -a sleep 0 disksleep 0
    fi

    echo "✅ Runner started. In workflows use: runs-on: [self-hosted, macOS]"
}

remove() {
    RUNNER_PATH=/usr/bin:/bin:/usr/sbin:/sbin
    id "$RUNNER_USER" >/dev/null 2>&1 || die "There is no '$RUNNER_USER' user."
    sudo -v

    sudo launchctl bootout "system/$SERVICE" 2>/dev/null || true
    sudo rm -f "$PLIST"

    if as_runner test -f "$RUNNER_DIR/.runner"; then
        echo "Get a removal token: repository → Settings → Actions → Runners → your runner → Remove"
        runner_config remove
    fi

    if confirm "Delete the '$RUNNER_USER' user and everything in $RUNNER_HOME?"; then
        sudo sysadminctl -deleteUser "$RUNNER_USER"
    fi
    echo "✅ Runner removed. Tools, sleep settings and folder permissions are unchanged."
}

main() {
    [ "$(uname -s)" = "Darwin" ] || die "This script only runs on macOS."
    [ "$(id -u)" -ne 0 ] || die "Do not run this with sudo. It asks when it needs to."
    [[ " $(id -Gn) " == *" admin "* ]] || die "Run this from an Administrator account."

    # Other users can't see your folders, so don't leave them in one.
    cd /

    case "${1:-}" in
        "") setup ;;
        remove) remove ;;
        *) die "Usage: ./runner.sh [remove]" ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
