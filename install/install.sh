#!/bin/sh
# chezmoi bootstrap. Usage: bash ~/.dotfiles/install/install.sh (no args).
# Refuses any arg: this script unconditionally wipes managed rc + shell init.
# PM-first: detects pacman / apt / brew and installs the bootstrap-pre set
# (git, curl, chezmoi, mise) + shell completion through it. Everything else is
# mise-managed (home/dot_config/mise/config.toml). A PM failure is fatal — the
# equivalent manual command is printed; nothing is curl-installed behind your
# back.
# chezmoi resolution (after the PM step): $CHEZMOI → PATH → ~/.local/bin →
# curl install to ~/.local/bin. That last path is the only curl fallback: it
# fires when no chezmoi exists at all, or when the PM copy is older than
# .chezmoiversion — the newer copy then deliberately shadows the PM one.
set -e

if [ "$#" -ne 0 ]; then
    echo "usage: bash $0  (no arguments; this is the destructive bootstrap)" >&2
    exit 2
fi

say() { printf '\n==> %s\n' "$*"; }

die() {
    printf '%s\n' "$*" >&2
    exit 1
}

# Run a command as root: root → as-is, otherwise sudo (which must exist).
# Propagates the command's exit status.
as_root() {
    if [ "$(id -u)" = "0" ]; then
        "$@" || return $?
    else
        command -v sudo >/dev/null 2>&1 ||
            die "需要 root 权限但环境里没有 sudo — 请以 root 运行本脚本, 或先装 sudo."
        sudo "$@" || return $?
    fi
}

install_chezmoi_user() {
    bin_dir="${HOME}/.local/bin"
    mkdir -p "${bin_dir}"
    command -v curl >/dev/null 2>&1 ||
        die "curl 不在 PATH, 装不了 chezmoi."
    curl -fsLS https://get.chezmoi.io | sh -s -- -b "${bin_dir}"
    printf '%s' "${bin_dir}/chezmoi"
}

repo="$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)"

# Shell dialect: .chezmoidata/local.yaml overrides defaults.yaml; empty = OS
# default (linux→bash, darwin→zsh). A commented-out line never matches.
_shell_value() {
    [ -f "$1" ] || return 0
    sed -n 's/^chezmoi_shell:[[:space:]]*//p' "$1" 2>/dev/null | head -1 |
        sed -e 's/[[:space:]]*#.*$//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
            -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/"
}

dotfiles_shell() {
    _ds="$(_shell_value "${repo}/home/.chezmoidata/local.yaml")"
    [ -n "$_ds" ] || _ds="$(_shell_value "${repo}/home/.chezmoidata/defaults.yaml")"
    if [ -n "$_ds" ]; then
        printf '%s' "$_ds"
    elif [ "$(uname -s)" = "Darwin" ]; then
        printf '%s' "zsh"
    else
        printf '%s' "bash"
    fi
}

# ---- package manager ------------------------------------------------------
pm=""
pm_bindir=""
case "$(uname -s)" in
    Darwin)
        for _b in /opt/homebrew/bin/brew /usr/local/bin/brew; do
            if [ -x "$_b" ]; then
                # shellcheck disable=SC1090
                eval "$("$_b" shellenv 2>/dev/null)"
                pm="brew"
                pm_bindir="${_b%/brew}"
                break
            fi
        done
        [ -n "$pm" ] || {
            # shellcheck disable=SC2016  # literal command text for the user to copy.
            printf '\n未检测到 Homebrew. 先装 brew, 再重跑本脚本:\n  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"\n' >&2
            exit 1
        }
        ;;
    *)
        if command -v pacman >/dev/null 2>&1; then
            pm="pacman"
            pm_bindir="/usr/bin"
        elif command -v apt-get >/dev/null 2>&1; then
            pm="apt"
            pm_bindir="/usr/bin"
        elif [ -x "/home/linuxbrew/.linuxbrew/bin/brew" ]; then
            # shellcheck disable=SC1090
            eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv 2>/dev/null)"
            pm="brew"
            pm_bindir="/home/linuxbrew/.linuxbrew/bin"
        else
            printf '\n未检测到受支持的包管理器 (pacman / apt-get / brew). 手动装好下面这组, 再重跑本脚本:\n\n  Arch:          sudo pacman -S --needed git curl chezmoi mise bash-completion\n  Debian/Ubuntu: sudo apt install git curl chezmoi\n                 # mise 不在默认源: sudo apt install extrepo && sudo extrepo enable mise && sudo apt update && sudo apt install mise\n  Fedora/RHEL:   sudo dnf install git curl chezmoi\n  macOS:         brew install git chezmoi mise\n\n' >&2
            exit 1
        fi
        ;;
esac

# Shell-completion / plugin packages, by dialect + OS.
base_pkgs=""
case "$(dotfiles_shell)" in
    bash)
        base_pkgs="bash-completion"
        ;;
    zsh)
        base_pkgs="zsh-autosuggestions zsh-syntax-highlighting zsh-history-substring-search"
        [ "$(uname -s)" = "Darwin" ] || base_pkgs="${base_pkgs} zsh"
        ;;
esac

say "package manager: ${pm} (bindir ${pm_bindir})"

case "$pm" in
    pacman)
        # shellcheck disable=SC2086  # intentional word-split: ${base_pkgs} is a package list.
        as_root pacman -S --needed --noconfirm git curl chezmoi mise ${base_pkgs} \
            || die "pacman 安装失败. 手动执行:
  sudo pacman -S --needed --noconfirm git curl chezmoi mise ${base_pkgs}
  (若报依赖冲突 — 例如 curl 要 openssl 4: Arch 不允许部分升级, 先 sudo pacman -Syu 再重跑本脚本)"
        ;;
    apt)
        # shellcheck disable=SC2086  # intentional word-split: ${base_pkgs} is a package list.
        as_root apt-get install -y git curl ${base_pkgs} \
            || die "apt-get install 失败. 手动执行:
  sudo apt-get install -y git curl ${base_pkgs}"
        as_root apt-get install -y chezmoi \
            || die "chezmoi 装不上 — Ubuntu 默认源没有 chezmoi. 二选一 (装完重跑本脚本):
  1) 官方 release .deb: https://github.com/twpayne/chezmoi/releases/latest
  2) curl 安装脚本 (装到 ~/.local/bin):
     curl -fsLS https://get.chezmoi.io | sh -s -- -b \"\$HOME/.local/bin\""
        if [ -x "${pm_bindir}/mise" ]; then
            say "mise already installed: ${pm_bindir}/mise"
        else
            as_root apt-get install -y extrepo \
                || die "extrepo 装不上 (Debian < 11 / Ubuntu < 22.04 没有). 手动装 mise:
  curl -fsSL https://mise.run | sh"
            as_root extrepo enable mise \
                || die "extrepo enable mise 失败. 手动装 mise:
  curl -fsSL https://mise.run | sh"
            as_root apt-get update \
                || die "apt-get update 失败. 手动装 mise:
  curl -fsSL https://mise.run | sh"
            as_root apt-get install -y mise \
                || die "mise 装不上. 手动装 mise:
  curl -fsSL https://mise.run | sh"
        fi
        ;;
    brew)
        if [ "$(uname -s)" = "Darwin" ]; then
            # macOS ships curl; brew curl would drag openssl & friends in.
            # shellcheck disable=SC2086  # intentional word-split: ${base_pkgs} is a package list.
            brew install git chezmoi mise ${base_pkgs} \
                || die "brew install 失败. 手动执行:
  brew install git chezmoi mise ${base_pkgs}"
        else
            # shellcheck disable=SC2086  # intentional word-split: ${base_pkgs} is a package list.
            brew install git curl chezmoi mise ${base_pkgs} \
                || die "brew install 失败. 手动执行:
  brew install git curl chezmoi mise ${base_pkgs}"
        fi
        ;;
esac

# ---- drop the shadowing ~/.local/bin copies; relink the mise shims -------
# ~/.local/bin sits first on PATH (home/private_dot_system/env.sh.tmpl), so a
# stale curl-installed binary there hides the PM-managed one forever.
if [ -x "${pm_bindir}/mise" ] &&
   { [ -e "${HOME}/.local/bin/mise" ] || [ -L "${HOME}/.local/bin/mise" ]; }; then
    rm -f "${HOME}/.local/bin/mise"
    say "removed ~/.local/bin/mise (superseded by ${pm_bindir}/mise)"
    # Every shim in ~/.local/share/mise/shims points at the mise binary; relink
    # them before the old one disappears for good.
    "${pm_bindir}/mise" reshim \
        || die "mise reshim 失败 — shims 仍指向已删除的 ~/.local/bin/mise. 手动执行:
  ${pm_bindir}/mise reshim"
    say "mise shims relinked to ${pm_bindir}/mise"
fi

if [ -x "${pm_bindir}/chezmoi" ] &&
   { [ -e "${HOME}/.local/bin/chezmoi" ] || [ -L "${HOME}/.local/bin/chezmoi" ]; }; then
    rm -f "${HOME}/.local/bin/chezmoi"
    say "removed ~/.local/bin/chezmoi (superseded by ${pm_bindir}/chezmoi)"
fi

hash -r 2>/dev/null || true

# ---- chezmoi resolution (PM step already put one on PATH) ----------------
if [ -n "${CHEZMOI:-}" ] && [ -x "${CHEZMOI}" ]; then
    chezmoi="${CHEZMOI}"
elif command -v chezmoi >/dev/null 2>&1; then
    chezmoi="$(command -v chezmoi)"
elif [ -x "${HOME}/.local/bin/chezmoi" ]; then
    chezmoi="${HOME}/.local/bin/chezmoi"
else
    chezmoi="$(install_chezmoi_user)"
fi

_srcroot="$(sed -n '1p' "${repo}/.chezmoiroot" 2>/dev/null)"
_cv="$("${chezmoi}" --version 2>/dev/null | sed -n 's/.*version v\([0-9]*\)\.\([0-9]*\)\..*/\1 \2/p' | head -1)"
_nv="$(sed -n 's/^\([0-9]*\)\.\([0-9]*\)\..*/\1 \2/p' "${repo}/${_srcroot:-.}/.chezmoiversion" 2>/dev/null | head -1)"
if [ -n "${_cv}" ] && [ -n "${_nv}" ]; then
    # shellcheck disable=SC2086
    set -- ${_cv}; _cmaj=$1; _cmin=$2
    # shellcheck disable=SC2086
    set -- ${_nv}; _nmaj=$1; _nmin=$2
    if [ "${_cmaj}" -lt "${_nmaj}" ] || { [ "${_cmaj}" -eq "${_nmaj}" ] && [ "${_cmin}" -lt "${_nmin}" ]; }; then
        echo "chezmoi ${_cmaj}.${_cmin} older than required ${_nmaj}.${_nmin}; installing current into ~/.local/bin" >&2
        chezmoi="$(install_chezmoi_user)"
    fi
fi

# .chezmoiignore un-manages off-dialect files but doesn't delete them; a dialect flip
# would leave stale rc + shell init. Clear; init --apply regenerates.
for _f in \
    "$HOME/.bashrc" "$HOME/.bash_profile" \
    "$HOME/.zshrc" "$HOME/.zprofile" \
    "$HOME/.system/shell.bash.sh" "$HOME/.system/shell.zsh.sh"; do
    if [ -e "$_f" ]; then
        rm -f "$_f" && echo "reset $_f (re-created by the configured dialect)"
    fi
    # Drop what chezmoi recorded for this path. A missing target that chezmoi
    # still has state for reads as "changed since I last wrote it" → it stops
    # for a conflict prompt per file (fatal without a TTY) instead of just
    # re-creating it.
    "${chezmoi}" state delete --bucket=entryState --key="$_f" >/dev/null 2>&1 || true
done
unset _f

# omp writes its config without honoring chezmoi edits; force overwrite on bootstrap.
export OMP_CONFIG_FORCE=1

# git identity lives in .chezmoidata/local.yaml (only chezmoi data source for templates;
# [data] in chezmoi.toml would override). New clones lack it (gitignored); create 0600,
# fill missing keys from git config → TTY → blank WARN.
_local_yaml="${repo}/home/.chezmoidata/local.yaml"
if [ ! -f "${_local_yaml}" ]; then
    ( umask 077 && printf '# .chezmoidata/local.yaml — 本机覆盖 + secrets (gitignored, 0600).\n' >"${_local_yaml}" )
fi
if [ -f "${_local_yaml}" ]; then
    _needs_write=0
    for _k in name email github_user; do
        if ! grep -qE "^${_k}:" "${_local_yaml}" 2>/dev/null; then
            _needs_write=$((_needs_write + 1))
        fi
    done
    if [ "${_needs_write}" -gt 0 ]; then
        _name="" _email="" _github=""
        if command -v git >/dev/null 2>&1; then
            _name=$(git config --global --get --default "" user.name)
            _email=$(git config --global --get --default "" user.email)
            _github=$(git config --global --get --default "" github.user)
        fi
        if [ -t 0 ]; then
            [ -z "${_name}" ]   && { printf 'git user.name: ' >&2;   IFS= read -r _name;   }
            [ -z "${_email}" ]  && { printf 'git user.email: ' >&2;  IFS= read -r _email;  }
            [ -z "${_github}" ] && { printf 'GitHub username (blank to omit): ' >&2; IFS= read -r _github; }
        fi
        _yq() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
        _filled=0
        [ -z "${_name}" ]   || { printf '\nname: "%s"\n'      "$(_yq "${_name}")"   >> "${_local_yaml}"; _filled=$((_filled + 1)); }
        [ -z "${_email}" ]  || { printf 'email: "%s"\n'       "$(_yq "${_email}")"  >> "${_local_yaml}"; _filled=$((_filled + 1)); }
        [ -z "${_github}" ] || { printf 'github_user: "%s"\n' "$(_yq "${_github}")" >> "${_local_yaml}"; _filled=$((_filled + 1)); }
        if [ "${_filled}" -lt "${_needs_write}" ]; then
            printf 'WARN: git identity 缺 %d 键 (name/email/github_user); Fix: 在 %s 显式补.\n' "$((_needs_write - _filled))" "${_local_yaml}" >&2
        fi
    fi
fi
unset _needs_write _name _email _github _local_yaml

exec "${chezmoi}" init --apply --source "${repo}"