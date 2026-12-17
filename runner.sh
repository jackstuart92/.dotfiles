#!/usr/bin/env bash
# Opt-in: run a self-hosted GitHub Actions runner on this Mac as its own user.
# Run from your own Administrator account: ./runner.sh   (undo: ./runner.sh remove)
#
# It creates a Standard user, installs the tools with your Homebrew, registers
# the runner and starts it as that user. Nobody has to log in as that user.
#
# The runner is a LaunchAgent in a Background session, not a LaunchDaemon.
# A daemon has no user session, and there code signing fails: `security` sees
# only the System keychain and `codesign` stops with errSecInternalComponent
# (found setting up iOS builds). A Background-session agent runs as the user
# without a login and can use that user's keychain.
#
#   ./runner.sh            set up
#   ./runner.sh service    rewrite and restart the service only (moves a runner
#                          set up as a daemon to the agent, without re-registering)
#   ./runner.sh remove     undo
#
# PRIVATE REPOSITORIES ONLY: a pull request from a fork of a public repository
# can run code on a self-hosted runner.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
RUNNER_USER=runner
RUNNER_HOME="/Users/$RUNNER_USER"
RUNNER_DIR="$RUNNER_HOME/actions-runner"
SERVICE=local.github-runner.agent
PLIST="/Library/LaunchAgents/$SERVICE.plist"
# What earlier versions of this script installed.
LEGACY_SERVICE=local.github-runner
LEGACY_PLIST="/Library/LaunchDaemons/$LEGACY_SERVICE.plist"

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

# A LaunchAgent limited to the Background session type, so it runs as the
# runner user with no login and no desktop. There is no UserName: an agent
# runs as the user whose domain it is bootstrapped into.
#
# launchd loads a plist in /Library/LaunchAgents into every user's Background
# session, root's included, so the command exits unless it is the runner user.
# KeepAlive only restarts after a failure, so that clean exit stays stopped.
service_plist() {
    cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$SERVICE</string>
    <key>LimitLoadToSessionType</key><string>Background</string>
    <key>WorkingDirectory</key><string>$RUNNER_DIR</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>-c</string>
        <string>[ "\$(id -un)" = "$RUNNER_USER" ] || exit 0; exec "\$0"</string>
        <string>$RUNNER_DIR/runsvc.sh</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>HOME</key><string>$RUNNER_HOME</string>
        <key>LANG</key><string>en_US.UTF-8</string>
    </dict>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
    <key>StandardOutPath</key><string>$RUNNER_HOME/runner.log</string>
    <key>StandardErrorPath</key><string>$RUNNER_HOME/runner.log</string>
</dict>
</plist>
PLIST
}

# The launchd domain of the runner user's Background session.
runner_domain() {
    echo "user/$(id -u "$RUNNER_USER")"
}

# Stops the daemon that earlier versions installed, if it is there.
retire_legacy_daemon() {
    if [ -f "$LEGACY_PLIST" ]; then
        sudo launchctl bootout "system/$LEGACY_SERVICE" 2>/dev/null || true
        sudo rm -f "$LEGACY_PLIST"
        echo "Removed the old LaunchDaemon ($LEGACY_SERVICE)."
    fi
}

# Writes the agent's plist and starts it, replacing one that is running.
install_service() {
    retire_legacy_daemon
    sudo launchctl bootout "$(runner_domain)/$SERVICE" 2>/dev/null || true
    sudo launchctl bootout "user/0/$SERVICE" 2>/dev/null || true
    service_plist | sudo tee "$PLIST" >/dev/null
    sudo chown root:wheel "$PLIST"
    sudo chmod 644 "$PLIST"

    # bootout returns before the old instance has gone, and bootstrap fails
    # with "Input/output error" until it has. Retry for a few seconds.
    local attempts=10
    while [ "$attempts" -gt 0 ]; do
        attempts=$((attempts - 1))
        if sudo launchctl bootstrap "$(runner_domain)" "$PLIST" 2>/dev/null; then
            return 0
        fi
        sleep 1
    done
    # Still failing: run it once more so the real error is shown.
    sudo launchctl bootstrap "$(runner_domain)" "$PLIST"
}

# Re-installs the service for a runner that is already registered.
service() {
    RUNNER_PATH=/usr/bin:/bin:/usr/sbin:/sbin
    id "$RUNNER_USER" >/dev/null 2>&1 || die "There is no '$RUNNER_USER' user. Run ./runner.sh first."
    sudo -v
    as_runner test -f "$RUNNER_DIR/runsvc.sh" \
        || die "No runner is installed in $RUNNER_DIR. Run ./runner.sh first."
    install_service
    echo "✅ Service restarted as a LaunchAgent. Check the runner is online under the repository's Settings → Actions → Runners."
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
    install_service

    if confirm "Stop this Mac sleeping? Jobs can't run while it sleeps."; then
        sudo pmset -a sleep 0 disksleep 0
    fi

    echo "✅ Runner started. In workflows use: runs-on: [self-hosted, macOS]"
}

remove() {
    RUNNER_PATH=/usr/bin:/bin:/usr/sbin:/sbin
    id "$RUNNER_USER" >/dev/null 2>&1 || die "There is no '$RUNNER_USER' user."
    sudo -v

    sudo launchctl bootout "$(runner_domain)/$SERVICE" 2>/dev/null || true
    sudo launchctl bootout "user/0/$SERVICE" 2>/dev/null || true
    sudo rm -f "$PLIST"
    retire_legacy_daemon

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
        service) service ;;
        remove) remove ;;
        *) die "Usage: ./runner.sh [service|remove]" ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
