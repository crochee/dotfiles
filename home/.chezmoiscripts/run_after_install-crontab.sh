#!/usr/bin/env bash
# Install the chezmoi-managed user crontab and make sure a cron daemon is
# running.
#
# chezmoi has no crontab target type, so the entries are rendered into
# ~/.config/cron/crontab by home/dot_config/cron/crontab.tmpl and piped into
# `crontab -` here. The managed block is delimited by marker comments, so
# entries the user added by hand in their own crontab survive every apply.
#
# Daemon: cronie (systemd) on Linux, launchd on macOS. The daemon package is
# installed here rather than in install/install.sh because install.sh only
# touches the system package manager during the destructive bootstrap, while
# this script also runs on every `chezmoi apply`.
#
# Idempotent: re-running replaces the managed block in place and leaves the
# rest of the crontab alone. Never fails the apply — a missing daemon or a
# missing crontab binary degrades to a warning.
set -uo pipefail

log() { [ "$#" -gt 0 ] && printf '%s\n' "$@"; return 0; }
warn() { printf '%s\n' "$@" >&2; }

CRONTAB_SRC="${HOME}/.config/cron/crontab"
BEGIN_MARKER='# BEGIN chezmoi-managed'
END_MARKER='# END chezmoi-managed'

# ---- daemon -----------------------------------------------------------------
# Linux: cronie provides /usr/sbin/crond + crontab and a cronie.service unit.
# macOS: launchd owns the scheduler; the system cron is always present.
ensure_daemon() {
    case "$(uname -s)" in
        Darwin)
            log "cron: macOS launchd owns the scheduler; crontab entries installed as-is"
            return 0
            ;;
        Linux) ;;
        *) return 0 ;;
    esac

    if ! command -v crontab >/dev/null 2>&1; then
        # cronie (Debian/Ubuntu: cron) provides both crontab and the daemon.
        local pkg=""
        if command -v apt-get >/dev/null 2>&1; then
            pkg="cron"
        elif command -v dnf >/dev/null 2>&1; then
            pkg="cronie"
        elif command -v pacman >/dev/null 2>&1; then
            pkg="cronie"
        fi
        if [ -z "$pkg" ]; then
            warn "cron: 找不到 crontab, 也没有可识别的包管理器 — 跳过 daemon 安装"
            return 0
        fi
        # cronie provides crond + the crontab binary; Debian/Ubuntu split it
        # into `cron` (daemon) and `cron` (crontab). dnf/pacman use cronie.
        local runner=""
        [ "$(id -u)" = "0" ] || command -v sudo >/dev/null 2>&1 || {
            warn "cron: 需要 root 安装 ${pkg} 但没有 sudo — 跳过 daemon 安装"
            return 0
        }
        case "$pkg" in
            cron) runner="apt-get install -y cron" ;;
            cronie)
                if command -v dnf >/dev/null 2>&1; then
                    runner="dnf install -y cronie"
                else
                    runner="pacman -S --needed --noconfirm cronie"
                fi
                ;;
        esac
        if [ "$(id -u)" = "0" ]; then
            # shellcheck disable=SC2086
            $runner >/dev/null 2>&1
        else
            # shellcheck disable=SC2086
            sudo $runner >/dev/null 2>&1
        fi
    fi

    command -v crontab >/dev/null 2>&1 || {
        warn "cron: crontab 仍不可用 — 跳过 crontab 安装"
        return 0
    }

    # crond needs root; the unit name differs by distro (cronie vs crond).
    if command -v systemctl >/dev/null 2>&1; then
        local unit=""
        for _u in cronie.service crond.service cron.service; do
            if systemctl list-unit-files "$_u" >/dev/null 2>&1 &&
               systemctl cat "$_u" >/dev/null 2>&1; then
                unit="$_u"
                break
            fi
        done
        if [ -n "$unit" ]; then
            if [ "$(id -u)" = "0" ]; then
                systemctl enable --now "$unit" >/dev/null 2>&1
            elif command -v sudo >/dev/null 2>&1; then
                sudo systemctl enable --now "$unit" >/dev/null 2>&1
            fi
            if systemctl is-active --quiet "$unit"; then
                log "cron: ${unit} active"
            else
                warn "cron: ${unit} 未运行 — 定时任务不会触发"
            fi
        fi
    fi
}

# ---- crontab ----------------------------------------------------------------
# Replace the managed block, keep everything else the user added.
install_crontab() {
    [ -f "$CRONTAB_SRC" ] || {
        log "cron: ${CRONTAB_SRC} 不存在 — 无 crontab 条目可装"
        return 0
    }
    command -v crontab >/dev/null 2>&1 || {
        warn "cron: crontab 命令不可用 — 跳过"
        return 0
    }

    local current="" tmp
    current="$(crontab -l 2>/dev/null || true)"
    tmp="$(mktemp)"

    if printf '%s\n' "$current" | grep -qF "$BEGIN_MARKER"; then
        # Drop the old managed block, then append the new one. The markers carry
        # a trailing description ("# BEGIN chezmoi-managed — managed by ..."),
        # so match by prefix, not equality — the same way the grep above does.
        printf '%s\n' "$current" | awk -v b="$BEGIN_MARKER" -v e="$END_MARKER" '
            index($0, b) == 1 { skip = 1; next }
            index($0, e) == 1 { skip = 0; next }
            !skip { print }
        ' > "$tmp"
    else
        printf '%s\n' "$current" > "$tmp"
    fi

    # Squeeze the blank lines the managed block leaves behind, otherwise every
    # apply would add another one and the crontab would grow without bound.
    # Runs before the block is appended, so only the user's own section is
    # touched.
    awk 'NF { blank = 0; print; next } !blank { print; blank = 1 }' "$tmp" > "$tmp.squeezed"
    mv "$tmp.squeezed" "$tmp"

    # Keep one blank line between the user's entries and the managed block.
    if [ -s "$tmp" ] && [ -n "$(tail -c 1 "$tmp")" ]; then
        printf '\n' >> "$tmp"
    fi
    cat "$CRONTAB_SRC" >> "$tmp"

    # `crontab -` replaces the whole crontab, so it must be valid. crontab
    # rejects a file it cannot parse and leaves the old one in place.
    local cron_err="" installed_via=""
    if ! cron_err="$(crontab "$tmp" 2>&1)"; then
        # A sandboxed shell (NoNewPrivs=1) suppresses crontab's setuid root, so
        # pam_unix cannot read /etc/shadow and PAM denies the call with
        # "setuid failed: Operation not permitted". The systemd user manager
        # forks its services outside that sandbox, and the temp file is readable
        # by the same user, so a transient unit can install it if one exists.
        local nnp=""
        nnp="$(awk '/^NoNewPrivs:/ {print $2}' /proc/self/status 2>/dev/null || true)"
        if [ "$nnp" = "1" ] && command -v systemd-run >/dev/null 2>&1 &&
           systemd-run --user --wait --pipe --quiet crontab "$tmp" >/dev/null 2>&1; then
            installed_via=" (经 systemd-run，沙箱 NoNewPrivs)"
        else
            warn "cron: crontab 拒绝该内容（${cron_err:-无详情}）— 保留原 crontab"
            cp "$tmp" "${XDG_CACHE_HOME:-$HOME/.cache}/cron-rejected.$(date +%s)" 2>/dev/null || true
            rm -f "$tmp"
            return 0
        fi
    fi
    rm -f "$tmp"

    # cron does not create parent directories for a redirect target, so a
    # missing log dir would silently drop the job's output.
    local log_dir
    log_dir="$(dirname "$(grep -oE '>>[[:space:]]*[^[:space:]]+' "$CRONTAB_SRC" 2>/dev/null | head -1 | sed 's/^>>[[:space:]]*//')")"
    if [ -n "$log_dir" ] && [ "$log_dir" != "." ] && [ "$log_dir" != "/" ]; then
        mkdir -p "$log_dir" 2>/dev/null || warn "cron: 无法创建日志目录 ${log_dir}"
    fi

    log "cron: crontab 已安装 (${CRONTAB_SRC})${installed_via}"
}

ensure_daemon
install_crontab
exit 0
