# My Dotfiles

This repository contains my personal dotfiles for creating a consistent development environment across macOS and WSL (Ubuntu).

## 🪟 Windows Setup (Prerequisites)

If you are on a fresh Windows machine, you need to install WSL (Windows Subsystem for Linux) and some essential tools before proceeding with the main dotfiles setup.

1.  **Run the Windows installation script:**
    First, clone this repository to your machine. Open a PowerShell terminal and run:
    ```powershell
    git clone <your-repository-url> dotfiles
    cd dotfiles
    ```

    Then, run the `install.ps1` script. This script will install WSL, Ubuntu, and Visual Studio Code. It requires Administrator privileges and will attempt to elevate itself.
    
    From the PowerShell terminal:
    ```powershell
    .\install.ps1
    ```

    ⚠️ **A system reboot will likely be required after this step.** Follow any on-screen instructions.

2.  **Launch Ubuntu and start the main setup:**
    After rebooting, open "Ubuntu" from the Start Menu. This will complete the Ubuntu installation and drop you into a Linux terminal. From there, you can proceed with the Quick Start steps below.

## 🚀 Quick Start (macOS or WSL/Ubuntu)

These steps should be run from your terminal on macOS or inside your Ubuntu environment on WSL.

1.  **Clone the repository:**

    ```bash
    git clone <your-repository-url> ~/.dotfiles
    cd ~/.dotfiles
    ```

2.  **Run the installation script:**

    This will install all the necessary software and packages using Homebrew on macOS or `apt` on Ubuntu.

    ```bash
    ./install.sh
    ```

3.  **Set up your local configurations:**
    Run the interactive configuration script. This will guide you through setting up:
    *   Your Git username and email.
    *   An SSH key for either GitHub.com or a GitHub Enterprise server.
    *   Instructions for authorizing your SSH key with SSO-enabled organizations.
    *   Private registries for NPM, Pip, Docker, and Go.
    
    ```bash
    ./configure.sh
    ```

    Alternatively, you can manually copy the templates and edit them:
    *   **Git:**

        ```bash
        cp git/.gitconfig.template git/.gitconfig.local
        ```

        Then, edit `git/.gitconfig.local` with your name, email, and GitHub username.

    *   **Environment Variables:**

        ```bash
        cp shell/env.template ~/.env
        ```

        Edit `~/.env` to add your private registry tokens and any other environment variables you need.

4.  **Symlink the dotfiles:**

    This will create symlinks from the files in this repository to your home directory.

    ```bash
    ./stow.sh
    ```

5.  **(Optional, macOS only) Apply system tweaks:**

    Applies opinionated Finder, Dock, keyboard, and screenshot defaults. Safe to re-run.

    ```bash
    ./macos-defaults.sh
    ```

6.  **(Optional) Set up automatic syncing:**

    If you want to keep your dotfiles automatically updated, run the sync script. This will add a cron job to pull the latest changes from the repository every hour.

    ```bash
    ./sync.sh
    ```

## 🏃 GitHub Actions runner (optional, macOS only)

`runner.sh` sets a Mac up as a self-hosted GitHub Actions runner. It installs the tools in `runner/Brewfile`, downloads GitHub's runner, registers it and runs it as a service.

⚠️ **Private repositories only.** A pull request from a fork of a public repository can run code on a self-hosted runner. The script refuses public repositories, but it only checks at setup. Remove the runner before making a repository public. This dotfiles repo is public, so never register a runner to it.

**Before running it:**

1. Create a separate macOS Administrator user (e.g. `runner`) and log in as that user. Jobs can read anything this user can. Don't run `configure.sh` or `stow.sh` there.
2. For unattended restarts, turn on automatic login for that user (System Settings → Users & Groups). FileVault disables automatic login, so with it on, someone has to log in after each restart.
3. For iOS or macOS builds, install Xcode, then run `sudo xcodebuild -license accept` and `sudo xcode-select -s /Applications/Xcode.app`. If Xcode is present at setup, the runner also gets the `xcode` label.

**Run it** (have the token page open: repository → Settings → Actions → Runners → New self-hosted runner):

```bash
git clone <your-repository-url> ~/.dotfiles
~/.dotfiles/runner.sh
```

Then change `runs-on` in the workflow:

```yaml
runs-on: [self-hosted, macOS]
```

**Good to know:**

*   Nothing is cleaned between jobs. Files, caches and installed tools carry over.
*   `container:` and `services:` don't work on macOS runners.
*   One runner takes one job at a time.
*   The runner goes offline if the Mac sleeps or the user logs out.
*   The runner updates itself. Homebrew doesn't, so run `brew update && brew upgrade` between jobs now and then.
*   After adding a tool, refresh the runner's `PATH`: `cd ~/actions-runner && echo "$PATH" > .path && ./svc.sh stop && ./svc.sh start`
*   To remove it: `cd ~/actions-runner && ./svc.sh stop && ./svc.sh uninstall && ./config.sh remove` (asks for a removal token from the same settings page).

## 📂 Repository Structure

*   `install.ps1`: (Windows only) Installs WSL, Ubuntu, and VS Code.
*   `install.sh`: Installs software and dependencies for macOS and WSL/Ubuntu.
*   `configure.sh`: An interactive script to set up your local configurations.
*   `stow.sh`: Symlinks the dotfiles using `stow`.
*   `sync.sh`: Sets up a cron job to sync the repository.
*   `macos-defaults.sh`: (macOS only, opt-in) Applies Finder/Dock/keyboard tweaks.
*   `runner.sh`, `runner/`: (macOS only, opt-in) Self-hosted GitHub Actions runner.
*   `git/`: Contains `.gitconfig`, `.gitignore_global`, and templates.
*   `zsh/`: Contains `.zshrc`.
*   `shell/`: Contains `.bashrc`, `.bash_profile`, and `.env.template`.
*   `ghostty/`: Ghostty terminal configuration.
*   `npm/`, `pip/`, `docker/`: Configuration for private registries.
*   `copilot/`: Contains `.copilot-instructions`.

## 📱 iOS / Flutter notes (macOS)

The installer sets up everything needed for iOS Flutter development on macOS:

*   **Xcode Command Line Tools** are installed automatically (a GUI dialog appears on first run).
*   **Xcode (full IDE)** is prompted via `mas install 497799835` — it's a ~15GB download, so it's opt-in.
*   **CocoaPods**, **ios-deploy**, and **Flutter** are installed via Homebrew.
*   On Apple Silicon, **Rosetta 2** is installed (some CocoaPods gems still need it).
*   `flutter doctor` is run at the end so you can see any remaining manual steps (simulator, signing certificates).

After install, open Xcode once to accept its license and let it install additional components, then run `flutter doctor` again to verify.
