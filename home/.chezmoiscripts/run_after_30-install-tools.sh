#!/bin/sh
# Tools from ~/.config/mise/config.toml (the single source). No `set -e`: a tool
# install failure must not abort `chezmoi init --apply`. Docker daemon is owned
# by bin/docker-daemon (mise unit path + generated systemd unit).
# mise itself is NOT installed here: install/install.sh installs it (plus
# git/curl/chezmoi) through the system package manager. This script only runs
# `mise install`, which is the single source for every other tool.
# Runs after EVERY apply: the `install --dry-run-code` probe costs ~130ms and
# exits non-zero only when something is actually missing, so a tool added to the
# config gets installed on the next `da` instead of waiting for a manual
# `mise install`. (A `run_once` + template-hash variant did the same thing with
# a .tmpl; the probe is plain shell and reacts to the real config state.)
# Note: this script runs *before* the login shell sources ~/.system/env.sh and
# ~/.system/shell.{zsh,bash}.sh, which is where `mise activate --shims` is
# evaluated for interactive shells. Here we only need `mise` itself on PATH so
# we can run `mise install`. Once mise install completes, the shim dir at
# ~/.local/share/mise/shims is created and picked up by the interactive shell.
set -u

say() { printf '\n==> %s\n' "$*"; }

if [ "$(uname -s)" = "Darwin" ]; then
    for _b in /opt/homebrew/bin/brew /usr/local/bin/brew; do
        if [ -x "$_b" ]; then
            # shellcheck disable=SC1090
            eval "$("$_b" shellenv 2>/dev/null)"
            break
        fi
    done
fi

# mise comes from the system package manager (install/install.sh). ~/.local/bin
# sits first on PATH (home/private_dot_system/env.sh.tmpl) and may still hold a
# stale curl-installed copy: installing tools through that copy would point the
# shims back at it, so refuse it instead of using it.
# We do NOT prepend `~/.local/share/mise/shims` here: `mise activate --shims`
# in shell init owns shim ordering. A stale/partial shim dir from a previous
# apply can poison non-interactive `npm`/`node` invocations made before the
# shell ever sources env.sh.
_mise=""
for _m in /usr/bin/mise /usr/local/bin/mise /opt/homebrew/bin/mise \
    /home/linuxbrew/.linuxbrew/bin/mise; do
    if [ -x "$_m" ]; then
        _mise="$_m"
        break
    fi
done
[ -n "$_mise" ] || _mise="$(command -v mise 2>/dev/null || true)"
unset _m
case "$_mise" in
    "" | "${HOME}/.local/bin/mise")
        say "mise 未安装 (或只剩 ~/.local/bin 的旧副本) — 先跑 bash ~/.dotfiles/install/install.sh (会用系统 PM 自动装); 跳过 mise install"
        exit 0
        ;;
esac
say "mise: ${_mise}"

# `mise install` rebuilds shims for the tools it installs. A separate
# `mise reshim` is redundant in the steady state (no npm -g, no extra backends
# between install and shell activation). If a tool's bin dir is missing on first
# interactive login, `mise activate --shims` reshim on the next tool invocation.
if "${_mise}" install --dry-run-code >/dev/null 2>&1; then
    say "mise: all tools installed"
else
    say "mise install (tools from ~/.config/mise/config.toml)"
    "${_mise}" install || say "mise install failed; check ~/.config/mise/config.toml"
fi

exit 0