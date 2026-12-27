#!/usr/bin/env bash
# Arch Linux 无头机一键装 Mihomo（Clash Meta）：TUN 透明代理 + 规则模式，
# 订阅地址在本地 Web 面板里粘贴（面板只监听 127.0.0.1，走 SSH 隧道访问）。
#
#   sudo ./mihomo-headless.sh install
#   sudo ./mihomo-headless.sh apply '<订阅链接>'   # 等价于在面板里粘贴
#   sudo ./mihomo-headless.sh panel                # 前台运行面板（调试）
#       ./mihomo-headless.sh status
set -euo pipefail

PANEL_BIN=/usr/local/bin/mihomo-panel
MIHOMO_DIR=/etc/mihomo
PANEL_UNIT=/etc/systemd/system/mihomo-panel.service
PANEL_PORT=8080

die() {
	printf '%s\n' "$*" >&2
	exit 1
}

require_root() {
	[[ ${EUID} -eq 0 ]] || die "需要 root：sudo $0 $1"
}

# 内嵌的 Python 核心（apply/init/serve/status）。测试里用 _emit-python 取出单独跑。
emit_python() {
	cat <<'PY'
#!/usr/bin/env python3
"""Mihomo 无头机配置应用器 + 本地 Web 面板。

apply：下载 Clash YAML 订阅 → 覆盖为规则模式 + TUN + fake-ip DNS → mihomo -t 校验
→ 原子替换 config.yaml → 重启服务；重启失败自动回滚上一份配置。

环境变量（默认值即安装后的真实路径，测试用覆盖）：
  MIHOMO_DIR           配置目录，默认 /etc/mihomo
  MIHOMO_BIN           mihomo 可执行文件，默认 mihomo（走 PATH）
  MIHOMO_SERVICE       systemd 单元名，默认 mihomo
  MIHOMO_PANEL_LISTEN  面板监听 host:port，默认 127.0.0.1:8080，端口 0 由内核分配
"""
import errno
import html
import json
import os
import re
import secrets
import subprocess
import sys
import time
import urllib.parse
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

MANAGED_MARKER = "# >>> mihomo-headless managed block >>>"
TOP_KEY = re.compile(r"^([A-Za-z0-9_.-]+):")
# 这些顶层键由本脚本接管；同时删掉旧端口键，避免与 mixed-port 抢端口。
OVERRIDDEN = {
    "mixed-port", "port", "socks-port", "redir-port", "tproxy-port",
    "mode", "log-level", "external-controller", "external-controller-tls",
    "external-ui", "external-ui-name", "external-ui-url", "secret", "tun", "dns",
}

DIR = Path(os.environ.get("MIHOMO_DIR", "/etc/mihomo"))
BIN = os.environ.get("MIHOMO_BIN", "mihomo")
SERVICE = os.environ.get("MIHOMO_SERVICE", "mihomo")
DEFAULT_LISTEN = os.environ.get("MIHOMO_PANEL_LISTEN", "127.0.0.1:8080")


class ApplyError(Exception):
    pass


def ensure_dir():
    DIR.mkdir(parents=True, exist_ok=True)
    try:
        os.chmod(DIR, 0o700)
    except OSError:
        pass


def run(cmd, timeout=90):
    try:
        return subprocess.run(
            cmd, capture_output=True, text=True, encoding="utf-8",
            errors="replace", timeout=timeout,
        )
    except FileNotFoundError:
        raise ApplyError(f"找不到命令：{cmd[0]}")
    except subprocess.TimeoutExpired:
        raise ApplyError(f"命令超时（{timeout}s）：{' '.join(cmd)}")


def write_private(path, content, mode=0o600):
    tmp = path.with_name(path.name + ".tmp")
    if isinstance(content, str):
        tmp.write_text(content, encoding="utf-8")
    else:
        tmp.write_bytes(content)
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def load_state():
    try:
        data = json.loads((DIR / "state.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def save_state(state):
    ensure_dir()
    write_private(DIR / "state.json", json.dumps(state, ensure_ascii=False, indent=2) + "\n")


def ensure_secret(state):
    if not isinstance(state.get("secret"), str) or not state["secret"]:
        state["secret"] = secrets.token_urlsafe(24)
    return state["secret"]


def split_blocks(text):
    """按顶格 key 切块；不需要完整 YAML 解析，合法性由 mihomo -t 兜底。"""
    text = text.lstrip("\ufeff").replace("\r\n", "\n").replace("\r", "\n")
    blocks = []
    key, body = None, []
    for line in text.split("\n"):
        match = TOP_KEY.match(line)
        if match:
            blocks.append((key, body))
            key, body = match.group(1), [line]
        else:
            body.append(line)
    blocks.append((key, body))
    return blocks


def managed_block(secret):
    return "\n".join([
        MANAGED_MARKER,
        "mixed-port: 7890",
        "mode: rule",
        "log-level: info",
        "external-controller: 127.0.0.1:9090",
        "secret: " + json.dumps(secret),
        "tun:",
        "  enable: true",
        "  stack: system",
        "  auto-route: true",
        "  auto-detect-interface: true",
        "  dns-hijack:",
        "    - any:53",
        "dns:",
        "  enable: true",
        "  listen: 127.0.0.1:53",
        "  enhanced-mode: fake-ip",
        "  fake-ip-range: 198.18.0.1/16",
        "  fake-ip-filter:",
        '    - "*.lan"',
        '    - "*.local"',
        '    - "+.msftconnecttest.com"',
        '    - "+.msftncsi.com"',
        "  default-nameserver:",
        "    - 223.5.5.5",
        "    - 119.29.29.29",
        "  nameserver:",
        "    - https://223.5.5.5/dns-query",
        "    - https://doh.pub/dns-query",
    ]) + "\n"


def merge_config(profile_text, secret):
    stripped = profile_text.lstrip("\ufeff \t\r\n")
    if stripped.startswith("{"):
        raise ApplyError("订阅是单行 flow 风格 YAML，无法安全合并；请换普通 Clash YAML 订阅链接")
    blocks = split_blocks(profile_text)
    keys = {key for key, _ in blocks if key}
    if not keys & {"proxies", "proxy-providers"}:
        raise ApplyError(
            "订阅里没有 proxies / proxy-providers，不是 Clash YAML 订阅"
            "（常见原因是机场按 UA 返回了 base64 通用订阅或网页错误页）。"
            "请在机场后台复制 Clash / Mihomo 订阅链接再试"
        )
    parts = []
    for key, body in blocks:
        if key in OVERRIDDEN:
            continue
        chunk = "\n".join(body).strip("\n")
        if chunk.strip():
            parts.append(chunk)
    parts.append(managed_block(secret).rstrip("\n"))
    return "\n\n".join(parts).rstrip("\n") + "\n"


def fetch_profile(url):
    url = (url or "").strip()
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme not in ("http", "https") or not parsed.netloc:
        raise ApplyError("订阅地址必须以 http:// 或 https:// 开头")
    res = run([
        "curl", "-fsSL", "--compressed", "--max-time", "60",
        "--max-filesize", str(8 * 1024 * 1024),
        "--proto", "=http,https", "-A", "clash.meta", url,
    ], timeout=75)
    if res.returncode != 0:
        raise ApplyError("下载订阅失败：" + (res.stderr.strip() or f"curl 退出码 {res.returncode}"))
    if not res.stdout.strip():
        raise ApplyError("订阅内容为空")
    return res.stdout


def validate(candidate_path):
    res = run([BIN, "-t", "-d", str(DIR), "-f", str(candidate_path)], timeout=120)
    if res.returncode == 0:
        return
    output = (res.stdout + "\n" + res.stderr).strip()
    hint = ""
    if re.search(r"geoip|geosite|\.dat|mmdb", output, re.I):
        hint = "\n提示：GeoIP/GeoSite 数据下载或缺失导致失败，可手动把 GeoIP.dat / GeoSite.dat 放到 /etc/mihomo/"
    raise ApplyError("mihomo -t 校验失败：\n" + output[-4000:] + hint)


def service_state():
    res = run(["systemctl", "is-active", SERVICE], timeout=15)
    return res.stdout.strip() or res.stderr.strip() or "unknown"


def restart_service():
    res = run(["systemctl", "restart", SERVICE], timeout=60)
    if res.returncode != 0:
        raise ApplyError("systemctl restart 失败：" + (res.stderr or res.stdout).strip())
    for _ in range(20):
        if run(["systemctl", "is-active", "--quiet", SERVICE], timeout=15).returncode == 0:
            return
        time.sleep(0.2)
    logs = run(["journalctl", "-u", SERVICE, "-n", "20", "--no-pager"], timeout=20)
    tail = (logs.stdout or logs.stderr or "").strip()
    raise ApplyError("mihomo 重启后未进入 active：\n" + (tail or "(无日志)"))


def init_config():
    ensure_dir()
    state = load_state()
    secret = ensure_secret(state)
    save_state(state)
    cfg = DIR / "config.yaml"
    existing = ""
    if cfg.exists():
        try:
            existing = cfg.read_text(encoding="utf-8", errors="replace")
        except OSError:
            pass
    if MANAGED_MARKER in existing:
        print(f"保留现有配置：{cfg}")
        return
    baseline = merge_config("proxies: []\nrules:\n  - MATCH,DIRECT\n", secret)
    write_private(cfg, baseline)
    print(f"已写入基础配置：{cfg}（规则模式 + TUN，默认 DIRECT 出口）")


def apply_url(url):
    ensure_dir()
    state = load_state()
    secret = ensure_secret(state)
    profile_text = fetch_profile(url)
    candidate = DIR / ".config.candidate.yaml"
    write_private(candidate, merge_config(profile_text, secret))
    try:
        validate(candidate)
        config_path = DIR / "config.yaml"
        profile_path = DIR / "profile.yaml"
        state_path_ = DIR / "state.json"
        prev = {
            "config": config_path.read_bytes() if config_path.exists() else None,
            "profile": profile_path.read_bytes() if profile_path.exists() else None,
            "state": state_path_.read_bytes() if state_path_.exists() else None,
        }
        os.replace(candidate, config_path)
        write_private(profile_path, profile_text)
        state["subscription_url"] = url.strip()
        state["updated_at"] = datetime.now(timezone.utc).isoformat(timespec="seconds")
        save_state(state)
        try:
            restart_service()
        except ApplyError as exc:
            if prev["config"] is None:
                raise
            write_private(config_path, prev["config"])
            if prev["profile"] is not None:
                write_private(profile_path, prev["profile"])
            else:
                profile_path.unlink(missing_ok=True)
            if prev["state"] is not None:
                write_private(state_path_, prev["state"])
            run(["systemctl", "restart", SERVICE], timeout=60)
            raise ApplyError(f"应用失败，已回滚到上一份配置：{exc}")
        return f"订阅已应用：规则模式 + TUN 生效，服务状态 {service_state()}"
    finally:
        candidate.unlink(missing_ok=True)


def mask_url(url):
    try:
        parsed = urllib.parse.urlparse(url)
        if parsed.scheme and parsed.netloc:
            return f"{parsed.scheme}://{parsed.netloc}/…"
    except ValueError:
        pass
    return "(已保存)"


STYLE = """
:root{color-scheme:light dark}
body{font:15px/1.6 system-ui,-apple-system,"Segoe UI",sans-serif;max-width:760px;margin:2rem auto;padding:0 1rem}
h1{font-size:1.35rem;margin:0 0 1rem}
form{margin:1rem 0}
label{display:block;margin-bottom:.35rem;font-weight:600}
input[type=url]{width:100%;padding:.55rem;font:inherit;border:1px solid #8888;border-radius:6px;background:transparent;color:inherit}
button{padding:.5rem 1rem;font:inherit;border:1px solid #8888;border-radius:6px;cursor:pointer;background:transparent;color:inherit}
.msg{padding:.7rem 1rem;border:1px solid #8888;border-radius:6px;margin:1rem 0}
.msg.err{border-color:#c33}
pre{white-space:pre-wrap;word-break:break-word;margin:.5rem 0 0}
dl{display:grid;grid-template-columns:max-content 1fr;gap:.25rem .75rem;margin:1rem 0}
dt{font-weight:600}
dd{margin:0;word-break:break-all}
code{font-family:ui-monospace,SFMono-Regular,monospace;font-size:.9em}
"""


def render_page(message="", is_error=False):
    state = load_state()
    active = service_state()
    saved_url = state.get("subscription_url") or ""
    secret = state.get("secret") or ""
    updated = state.get("updated_at") or "从未"
    parts = [
        "<!doctype html>",
        '<html lang="zh-CN"><head><meta charset="utf-8">',
        '<meta name="viewport" content="width=device-width,initial-scale=1">',
        "<title>Mihomo 控制面板</title>",
        f"<style>{STYLE}</style></head><body>",
        "<h1>Mihomo 无头面板（规则模式 + TUN）</h1>",
    ]
    if message:
        cls = "msg err" if is_error else "msg"
        parts.append(f'<div class="{cls}"><pre>{html.escape(message)}</pre></div>')
    parts += [
        '<form method="post" action="/apply">',
        '<label for="url">Clash / Mihomo 订阅地址（粘贴完整 URL）</label>',
        '<input id="url" name="url" type="url" required placeholder="https://example.com/subscribe?token=...">',
        '<p><button type="submit">应用订阅（强制规则模式 + TUN + fake-ip DNS）</button></p>',
        "</form>",
    ]
    if saved_url:
        parts += [
            '<form method="post" action="/refresh">',
            f'<p>当前订阅：<code>{html.escape(mask_url(saved_url))}</code>，'
            f'上次应用：<code>{html.escape(updated)}</code></p>',
            '<p><button type="submit">用已保存地址重新拉取</button></p>',
            "</form>",
        ]
    parts += [
        "<dl>",
        f"<dt>mihomo 服务</dt><dd><code>{html.escape(active)}</code></dd>",
        "<dt>控制 API</dt><dd><code>http://127.0.0.1:9090</code></dd>",
        f"<dt>API secret</dt><dd><code>{html.escape(secret)}</code></dd>",
        f"<dt>面板监听</dt><dd><code>{html.escape(DEFAULT_LISTEN)}</code></dd>",
        "</dl>",
        "<p>应用订阅保留订阅里的 proxies / proxy-groups / rules，并强制写入 "
        "<code>mixed-port: 7890</code>、<code>mode: rule</code>、TUN（auto-route、dns-hijack）"
        "和监听 <code>127.0.0.1:53</code> 的 fake-ip DNS。</p>",
        "</body></html>",
    ]
    return "\n".join(parts)


class Handler(BaseHTTPRequestHandler):
    server_version = "mihomo-headless"

    def log_message(self, fmt, *args):
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))

    def _send(self, status, body, ctype="text/html; charset=utf-8"):
        data = body.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        path = urllib.parse.urlparse(self.path).path
        if path == "/healthz":
            return self._send(200, "ok\n", "text/plain; charset=utf-8")
        if path in ("/", "/index.html"):
            return self._send(200, render_page())
        return self._send(404, "not found\n", "text/plain; charset=utf-8")

    def do_POST(self):
        path = urllib.parse.urlparse(self.path).path
        if path not in ("/apply", "/refresh"):
            return self._send(404, "not found\n", "text/plain; charset=utf-8")
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = 0
        if length > 65536:
            return self._send(413, render_page("请求过大", True))
        body = self.rfile.read(length).decode("utf-8", "replace")
        ctype = (self.headers.get("Content-Type") or "").split(";")[0].strip().lower()
        if ctype == "application/json":
            try:
                data = json.loads(body or "{}")
            except ValueError:
                data = {}
            if not isinstance(data, dict):
                data = {}
        else:
            data = {k: v[0] for k, v in urllib.parse.parse_qs(body).items()}
        if path == "/refresh":
            url = (load_state().get("subscription_url") or "").strip()
            if not url:
                return self._send(400, render_page("还没保存过订阅地址，请先贴地址应用一次", True))
        else:
            url = str(data.get("url") or "").strip()
        try:
            message = apply_url(url)
        except ApplyError as exc:
            return self._send(400, render_page(str(exc), True))
        return self._send(200, render_page(message))


def serve():
    host, sep, port_text = DEFAULT_LISTEN.rpartition(":")
    if not sep:
        raise SystemExit(f"MIHOMO_PANEL_LISTEN 需要 host:port，收到 {DEFAULT_LISTEN!r}")
    host = host.strip("[]") or "127.0.0.1"
    try:
        port = int(port_text)
    except ValueError:
        raise SystemExit(f"MIHOMO_PANEL_LISTEN 端口不是数字：{DEFAULT_LISTEN!r}")
    ensure_dir()
    try:
        httpd = ThreadingHTTPServer((host, port), Handler)
    except OSError as exc:
        if exc.errno == errno.EADDRINUSE:
            raise SystemExit(
                f"无法监听 {host}:{port}：端口已被占用（mihomo-panel 服务可能已在运行，"
                "用 systemctl status mihomo-panel 查看；"
                "调试时可用 MIHOMO_PANEL_LISTEN=127.0.0.1:8081 mihomo-panel serve 换端口）"
            )
        raise SystemExit(f"无法监听 {host}:{port}：{exc}")
    httpd.daemon_threads = True
    actual_host, actual_port = httpd.server_address[:2]
    print(f"mihomo panel listening on http://{actual_host}:{actual_port}", flush=True)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        httpd.server_close()


def main(argv):
    cmd = argv[1] if len(argv) > 1 else ""
    if cmd == "init":
        init_config()
        return 0
    if cmd == "apply":
        if len(argv) < 3 or not argv[2].strip():
            print("用法: mihomo-panel apply <订阅地址>", file=sys.stderr)
            return 2
        try:
            print(apply_url(argv[2]))
        except ApplyError as exc:
            print(str(exc), file=sys.stderr)
            return 1
        return 0
    if cmd == "serve":
        serve()
        return 0
    if cmd == "status":
        state = load_state()
        print(json.dumps({
            "service": service_state(),
            "subscription": mask_url(state.get("subscription_url", "")),
            "updated_at": state.get("updated_at"),
            "secret": state.get("secret"),
        }, ensure_ascii=False, indent=2))
        return 0
    print("用法: mihomo-panel {init|apply <url>|serve|status}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
PY
}

install_tun() {
	modprobe tun 2>/dev/null || true
	printf 'tun\n' >/etc/modules-load.d/mihomo-tun.conf
	if [[ ! -e /dev/net/tun ]]; then
		mkdir -p /dev/net
		mknod /dev/net/tun c 10 200 2>/dev/null || true
		chmod 600 /dev/net/tun 2>/dev/null || true
	fi
	[[ -e /dev/net/tun ]] || die "/dev/net/tun 不可用：内核不支持 TUN，无法启用透明代理"
}

install_mihomo() {
	command -v mihomo >/dev/null && return 0
	local build_user="${SUDO_USER:-}"
	[[ -n "$build_user" && "$build_user" != root ]] ||
		die "makepkg 不能以 root 运行；请用普通用户执行 sudo $0 install"
	local tmp
	tmp=$(mktemp -d)
	chown "$build_user:" "$tmp"
	# shellcheck disable=SC2016  # $1 由子 shell 展开，不在这里
	if ! runuser -u "$build_user" -- bash -euc '
		cd "$1"
		git clone --depth 1 -q https://aur.archlinux.org/mihomo-bin.git
		cd mihomo-bin
		makepkg --noconfirm --nodeps --force
	' _ "$tmp"; then
		rm -rf "$tmp"
		die "构建 mihomo-bin 失败"
	fi
	pacman -U --needed --noconfirm "$tmp"/mihomo-bin/mihomo-bin-*.pkg.tar.*
	rm -rf "$tmp"
}

install_panel_bin() {
	local tmp
	tmp=$(mktemp)
	emit_python >"$tmp"
	install -Dm755 "$tmp" "$PANEL_BIN"
	rm -f "$tmp"
}

install_panel_unit() {
	cat >"$PANEL_UNIT" <<EOF
[Unit]
Description=Mihomo headless web panel
After=network.target

[Service]
Type=simple
EnvironmentFile=-/etc/default/mihomo-panel
ExecStart=$PANEL_BIN serve
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
}

# mihomo 已带 CAP_NET_BIND_SERVICE 并监听 127.0.0.1:53，这里把系统 DNS 指过去。
setup_dns() {
	if systemctl is-active --quiet systemd-resolved 2>/dev/null; then
		mkdir -p /etc/systemd/resolved.conf.d
		printf '[Resolve]\nDNS=127.0.0.1\n' >/etc/systemd/resolved.conf.d/50-mihomo.conf
		systemctl restart systemd-resolved
	elif systemctl is-active --quiet NetworkManager 2>/dev/null && command -v nmcli >/dev/null; then
		local name type
		while IFS=: read -r name type; do
			case "$type" in
			802-3-ethernet | 802-11-wireless)
				nmcli connection modify "$name" ipv4.dns 127.0.0.1 ipv4.ignore-auto-dns yes ipv6.ignore-auto-dns yes
				nmcli connection up "$name" >/dev/null
				;;
			esac
		done < <(nmcli -t -f NAME,TYPE connection show --active)
	else
		if [[ ! -e /etc/resolv.conf.mihomo-orig && (-e /etc/resolv.conf || -L /etc/resolv.conf) ]]; then
			cp -a /etc/resolv.conf /etc/resolv.conf.mihomo-orig
		fi
		rm -f /etc/resolv.conf
		printf '# managed by mihomo-headless\nnameserver 127.0.0.1\n' >/etc/resolv.conf
	fi
}

cmd_install() {
	require_root install
	[[ -f /etc/arch-release ]] || die "只支持 Arch Linux"
	pacman -S --needed --noconfirm base-devel git curl python iproute2
	install_tun
	install_mihomo
	install_panel_bin

	mkdir -p "$MIHOMO_DIR"
	chmod 700 "$MIHOMO_DIR"
	"$PANEL_BIN" init

	install_panel_unit
	systemctl daemon-reload
	systemctl enable --now mihomo
	sleep 1
	if ! systemctl is-active --quiet mihomo; then
		journalctl -u mihomo -n 30 --no-pager || true
		die "mihomo 启动失败，先看上面的日志（DNS 尚未改动）"
	fi
	setup_dns
	systemctl enable --now mihomo-panel

	local host user
	host=$(uname -n)
	user="${SUDO_USER:-root}"
	cat <<EOF
安装完成。

1) 在你自己的电脑上建 SSH 隧道（面板只监听 127.0.0.1）：
   ssh -N -L ${PANEL_PORT}:127.0.0.1:${PANEL_PORT} ${user}@${host}
2) 浏览器打开 http://127.0.0.1:${PANEL_PORT}，粘贴 Clash/Mihomo 订阅地址，点 应用订阅 按钮。
   命令行等价：sudo $PANEL_BIN apply '<订阅地址>'
3) 改面板监听地址/端口：在 /etc/default/mihomo-panel 写 MIHOMO_PANEL_LISTEN=host:port，
   然后 systemctl restart mihomo-panel。
EOF
}

cmd_apply() {
	require_root apply
	[[ -x "$PANEL_BIN" ]] || die "还没安装：先运行 sudo $0 install"
	[[ $# -ge 1 && -n "$1" ]] || die "用法: sudo $0 apply '<订阅链接>'"
	exec "$PANEL_BIN" apply "$1"
}

cmd_panel() {
	require_root panel
	[[ -x "$PANEL_BIN" ]] || die "还没安装：先运行 sudo $0 install"
	exec "$PANEL_BIN" serve
}

cmd_status() {
	printf 'mihomo: %s\n' "$(systemctl is-active mihomo 2>/dev/null || true)"
	printf 'mihomo-panel: %s\n' "$(systemctl is-active mihomo-panel 2>/dev/null || true)"
	command -v mihomo >/dev/null && mihomo -v
	printf 'DNS: '
	grep -v '^#' /etc/resolv.conf 2>/dev/null | tr '\n' ' ' || true
	printf '\n'
}

main() {
	local cmd="${1:-}"
	case "$cmd" in
	install) cmd_install ;;
	apply) shift; cmd_apply "$@" ;;
	panel) cmd_panel ;;
	status) cmd_status ;;
	_emit-python) emit_python ;;
	*)
		cat >&2 <<EOF
用法: sudo $0 <命令>
  install              安装 mihomo-bin、写入基础配置和面板服务、把 DNS 指向 mihomo
  apply '<订阅链接>'   命令行应用订阅（规则模式 + TUN）
  panel                前台运行 Web 面板（调试）
  status               查看服务与 DNS 状态
EOF
		exit 2
		;;
	esac
}

main "$@"
