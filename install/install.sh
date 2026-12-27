#!/bin/sh
# chezmoi bootstrap. Usage: bash ~/.dotfiles/install/install.sh (no args: it
# wipes the managed rc and shell init). Package-manager first, in two steps: the
# bootstrap set (git curl chezmoi mise + node's libatomic runtime), then the packages of the shell the
# `host` partial reports. No other script installs a tool through the package
# manager: cron's daemon aside, every tool is mise's or uv's.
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
    curl -fsLS https://get.chezmoi.io | sh -s -- -b "${bin_dir}" || return $?
    [ -x "${bin_dir}/chezmoi" ] || die "chezmoi 安装脚本未产出 ${bin_dir}/chezmoi"
    printf '%s' "${bin_dir}/chezmoi"
}

install_mise_user() {
    bin_dir="${HOME}/.local/bin"
    mkdir -p "${bin_dir}"
    command -v curl >/dev/null 2>&1 ||
        die "curl 不在 PATH, 装不了 mise."
    curl -fsSL https://mise.run | MISE_INSTALL_PATH="${bin_dir}/mise" sh || return $?
    [ -x "${bin_dir}/mise" ] || die "mise 安装脚本未产出 ${bin_dir}/mise"
    printf '%s' "${bin_dir}/mise"
}

version_lt() {
    _v1=$1
    _v2=$2
    _v1_maj=${_v1%%.*}
    _v1_rest=${_v1#*.}
    _v1_min=${_v1_rest%%.*}
    _v1_pat=${_v1_rest#*.}
    _v2_maj=${_v2%%.*}
    _v2_rest=${_v2#*.}
    _v2_min=${_v2_rest%%.*}
    _v2_pat=${_v2_rest#*.}
    if [ "${_v1_maj:-0}" -lt "${_v2_maj:-0}" ]; then return 0; fi
    if [ "${_v1_maj:-0}" -gt "${_v2_maj:-0}" ]; then return 1; fi
    if [ "${_v1_min:-0}" -lt "${_v2_min:-0}" ]; then return 0; fi
    if [ "${_v1_min:-0}" -gt "${_v2_min:-0}" ]; then return 1; fi
    if [ "${_v1_pat:-0}" -lt "${_v2_pat:-0}" ]; then return 0; fi
    return 1
}

repo="$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)"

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
        elif command -v dnf >/dev/null 2>&1; then
            pm="dnf"
            pm_bindir="/usr/bin"
        elif [ -x "/home/linuxbrew/.linuxbrew/bin/brew" ]; then
            # shellcheck disable=SC1090
            eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv 2>/dev/null)"
            pm="brew"
            pm_bindir="/home/linuxbrew/.linuxbrew/bin"
        else
            printf '\n未检测到受支持的包管理器 (pacman / apt-get / dnf / brew). 手动装好下面两组, 再重跑本脚本:\n\n  第一组 — bootstrap:\n    Arch:          sudo pacman -S --needed git curl chezmoi mise gcc-libs\n    Debian/Ubuntu: sudo apt install git curl chezmoi mise libatomic1\n    Fedora/RHEL:   sudo dnf install git curl chezmoi mise libatomic\n    macOS:         brew install git chezmoi mise\n\n  第二组 — shell 方言包, 哪一组看 host profile 报的 shell (装完第一组后问它):\n    chezmoi execute-template --source ~/.dotfiles %s\n    bash → bash-completion\n    zsh  → zsh-autosuggestions zsh-syntax-highlighting zsh-history-substring-search, 外加 zsh 本身 (macOS 自带, 不装)\n\n' "'{{ template \"host\" . }}{{ .host.shell }}'" >&2
            exit 1
        fi
        ;;
esac

say "package manager: ${pm} (bindir ${pm_bindir})"

# ---- PM step 1: the bootstrap set -----------------------------------------
say "1/2 ${pm}: bootstrap set — git curl chezmoi mise"
case "$pm" in
    pacman)
        as_root pacman -S --needed --noconfirm git curl chezmoi mise gcc-libs \
            || die "pacman 安装失败. 手动执行:
  sudo pacman -S --needed --noconfirm git curl chezmoi mise gcc-libs
  (若报依赖冲突 — 例如 curl 要 openssl 4: Arch 不允许部分升级, 先 sudo pacman -Syu 再重跑本脚本)"
        ;;
    apt)
        as_root apt-get update \
            || die "apt-get update 失败. 手动执行:
  sudo apt-get update"
        as_root apt-get install -y git curl libatomic1 \
            || die "apt-get install 失败. 手动执行:
  sudo apt-get install -y git curl libatomic1"
        if ! as_root apt-get install -y chezmoi; then
            say "apt 没有 chezmoi; 安装用户版到 ~/.local/bin"
            install_chezmoi_user >/dev/null || die "chezmoi 安装失败. 手动执行:
  curl -fsLS https://get.chezmoi.io | sh -s -- -b \"\$HOME/.local/bin\""
        fi
        if [ -x "${pm_bindir}/mise" ] || [ -x "${HOME}/.local/bin/mise" ]; then
            say "mise already installed"
        else
            if as_root apt-get install -y extrepo &&
               as_root extrepo enable mise &&
               as_root apt-get update &&
               as_root apt-get install -y mise; then
                :
            else
                say "apt/extrepo 没有 mise; 安装用户版到 ~/.local/bin"
                install_mise_user >/dev/null || die "mise 安装失败. 手动执行:
  curl -fsSL https://mise.run | sh"
            fi
        fi
        ;;
    dnf)
        as_root dnf install -y git curl libatomic \
            || die "dnf install 失败. 手动执行:
  sudo dnf install -y git curl libatomic"
        if ! as_root dnf install -y chezmoi; then
            say "dnf 没有 chezmoi; 安装用户版到 ~/.local/bin"
            install_chezmoi_user >/dev/null || die "chezmoi 安装失败. 手动执行:
  curl -fsLS https://get.chezmoi.io | sh -s -- -b \"\$HOME/.local/bin\""
        fi
        if [ -x "${pm_bindir}/mise" ] || [ -x "${HOME}/.local/bin/mise" ]; then
            say "mise already installed"
        elif as_root dnf install -y mise; then
            :
        else
            say "dnf 没有 mise; 安装用户版到 ~/.local/bin"
            install_mise_user >/dev/null || die "mise 安装失败. 手动执行:
  curl -fsSL https://mise.run | sh"
        fi
        ;;
    brew)
        if [ "$(uname -s)" = "Darwin" ]; then
            # macOS ships curl; brew curl would drag openssl & friends in.
            brew install git chezmoi mise \
                || die "brew install 失败. 手动执行:
  brew install git chezmoi mise"
        else
            brew install git curl chezmoi mise \
                || die "brew install 失败. 手动执行:
  brew install git curl chezmoi mise"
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
# The curl copy in ~/.local/bin is the only curl install: it appears when no
# chezmoi exists, or when the one found is older than .chezmoiversion, and it
# then shadows the PM copy on purpose.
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
_cv="$("${chezmoi}" --version 2>/dev/null | sed -n 's/.*version v\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' | head -1)"
_nv="$(sed -n 's/^\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' "${repo}/${_srcroot:-.}/.chezmoiversion" 2>/dev/null | head -1)"
if [ -n "${_cv}" ] && [ -n "${_nv}" ] && version_lt "${_cv}" "${_nv}"; then
    echo "chezmoi ${_cv} older than required ${_nv}; installing current into ~/.local/bin" >&2
    chezmoi="$(install_chezmoi_user)"
fi

# ---- PM step 2: the dialect packages, for the profile's shell -------------
# The `host` partial (home/.chezmoitemplates/host) owns the dialect rule, so the
# script asks chezmoi for it instead of reading the YAML itself.
dialect="$("${chezmoi}" execute-template --source "${repo}" '{{ template "host" . }}{{ .host.shell }}')" ||
    die "chezmoi 报不出 host profile 的 shell — 见上面它的报错; 多半是 .chezmoidata/local.yaml 里 chezmoi_host / chezmoi_shell 的值写错了, 改正后重跑本脚本."

case "${dialect}" in
    bash)
        set -- bash-completion
        ;;
    zsh)
        set -- zsh-autosuggestions zsh-syntax-highlighting zsh-history-substring-search
        # zsh itself follows the OS, not the profile: macOS ships it.
        [ "$(uname -s)" = "Darwin" ] || set -- "$@" zsh
        ;;
esac

say "2/2 ${pm}: ${dialect} packages — $*"
case "$pm" in
    pacman)
        as_root pacman -S --needed --noconfirm "$@" \
            || die "pacman 安装 ${dialect} 包失败. 手动执行:
  sudo pacman -S --needed --noconfirm $*"
        ;;
    apt)
        as_root apt-get install -y "$@" \
            || die "apt-get 安装 ${dialect} 包失败. 手动执行:
  sudo apt-get install -y $*"
        ;;
    dnf)
        as_root dnf install -y "$@" \
            || die "dnf 安装 ${dialect} 包失败. 手动执行:
  sudo dnf install -y $*"
        ;;
    brew)
        brew install "$@" \
            || die "brew 安装 ${dialect} 包失败. 手动执行:
  brew install $*"
        ;;
esac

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
    chmod 600 "${_local_yaml}" 2>/dev/null || true
    _need_name=0 _need_email=0 _need_github=0
    grep -qE '^name:' "${_local_yaml}" 2>/dev/null || _need_name=1
    grep -qE '^email:' "${_local_yaml}" 2>/dev/null || _need_email=1
    grep -qE '^github_user:' "${_local_yaml}" 2>/dev/null || _need_github=1
    if [ "${_need_name}" = 1 ] || [ "${_need_email}" = 1 ] || [ "${_need_github}" = 1 ]; then
        _name="" _email="" _github=""
        if command -v git >/dev/null 2>&1; then
            if [ "${_need_name}" = 1 ]; then
                _name=$(git config --global --get --default "" user.name)
            fi
            if [ "${_need_email}" = 1 ]; then
                _email=$(git config --global --get --default "" user.email)
            fi
            if [ "${_need_github}" = 1 ]; then
                _github=$(git config --global --get --default "" github.user)
            fi
        fi
        if [ -t 0 ]; then
            if [ "${_need_name}" = 1 ] && [ -z "${_name}" ]; then
                printf 'git user.name: ' >&2; IFS= read -r _name
            fi
            if [ "${_need_email}" = 1 ] && [ -z "${_email}" ]; then
                printf 'git user.email: ' >&2; IFS= read -r _email
            fi
            if [ "${_need_github}" = 1 ] && [ -z "${_github}" ]; then
                printf 'GitHub username (blank to omit): ' >&2; IFS= read -r _github
            fi
        fi
        _yq() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
        _filled=0
        _needs=0
        if [ "${_need_name}" = 1 ]; then
            _needs=$((_needs + 1))
            if [ -n "${_name}" ]; then
                printf '\nname: "%s"\n' "$(_yq "${_name}")" >> "${_local_yaml}"
                _filled=$((_filled + 1))
            fi
        fi
        if [ "${_need_email}" = 1 ]; then
            _needs=$((_needs + 1))
            if [ -n "${_email}" ]; then
                printf 'email: "%s"\n' "$(_yq "${_email}")" >> "${_local_yaml}"
                _filled=$((_filled + 1))
            fi
        fi
        if [ "${_need_github}" = 1 ]; then
            _needs=$((_needs + 1))
            if [ -n "${_github}" ]; then
                printf 'github_user: "%s"\n' "$(_yq "${_github}")" >> "${_local_yaml}"
                _filled=$((_filled + 1))
            fi
        fi
        if [ "${_filled}" -lt "${_needs}" ]; then
            printf 'WARN: git identity 缺 %d 键 (name/email/github_user); Fix: 在 %s 显式补.\n' "$((_needs - _filled))" "${_local_yaml}" >&2
        fi
    fi
fi
unset _need_name _need_email _need_github _needs _filled _name _email _github _local_yaml

_ssh_key="${HOME}/.ssh/id_ed25519.pub"
if [ ! -f "${_ssh_key}" ]; then
    printf 'WARN: 缺 %s — git 签名和 nvim 的 SSH 插件克隆需要它。生成:\n  ssh-keygen -t ed25519 -C "%s"\n  ssh-add ~/.ssh/id_ed25519\n  并把 %s 加入 GitHub SSH keys.\n' \
        "${_ssh_key}" "${USER:-you}@$(hostname 2>/dev/null || printf localhost)" "${_ssh_key}" >&2
fi
unset _ssh_key

exec "${chezmoi}" init --apply --source "${repo}"