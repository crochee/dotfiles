#!/usr/bin/env bash
# Install the three quality gates the ub-mode skill relies on: crapper, dryer,
# mutator. They are plain commands on PATH, so the skill body can name them
# without any path.
#
# Why uv and not mise: the three tools are published only as git repos
# (unclebob/crapper, unclebob/dryer, unclebob/mutator). PyPI has no `crapper`
# (404) and the PyPI projects named `dryer` and `mutator` are unrelated
# packages, so a pypi-backed install would pull the wrong code. uv installs a
# git-pinned requirement directly, which keeps the version pinned.
#
# Pins (upstream commit, 2026-11-30):
#   crapper fdd0c01387e4211c74b23c2cdd11c06d90883838
#   dryer   ad371d460854b937039410d2c3889a4da94a753a
#   mutator 264dc965fa79b60942018143e7e323b517635a69
# mutator imports crapper for function names, so crapper is installed into
# mutator's environment as well.
#
# Idempotent and cheap: the uv receipt of each tool records the git rev it was
# built from, so a tool already at the pinned rev is skipped without touching
# the network. A tool at another rev, or a missing one, is reinstalled.
#
# Never fails the apply: a missing uv or a network error degrades to a warning.
# uv itself comes from mise (home/dot_config/mise/config.toml.tmpl).
set -uo pipefail

CRAPPER_REV="fdd0c01387e4211c74b23c2cdd11c06d90883838"
DRYER_REV="ad371d460854b937039410d2c3889a4da94a753a"
MUTATOR_REV="264dc965fa79b60942018143e7e323b517635a69"

CRAPPER_SPEC="crapper @ git+https://github.com/unclebob/crapper.git@${CRAPPER_REV}"
DRYER_SPEC="dryer @ git+https://github.com/unclebob/dryer.git@${DRYER_REV}"
MUTATOR_SPEC="mutator @ git+https://github.com/unclebob/mutator.git@${MUTATOR_REV}"

log() { printf '\n==> %s\n' "$*"; }
warn() { printf 'ub-mode tools: %s\n' "$*" >&2; }

find_uv() {
    local c
    for c in "$HOME/.local/share/mise/shims/uv" /usr/local/bin/uv /usr/bin/uv; do
        [ -x "$c" ] && { printf '%s' "$c"; return 0; }
    done
    command -v uv 2>/dev/null || true
}

UV_BIN="$(find_uv)"
if [ -z "$UV_BIN" ]; then
    warn "uv not found (mise installs it) — skipping quality gates"
    exit 0
fi

TOOLS_DIR="$("$UV_BIN" tool dir 2>/dev/null || true)"
if [ -z "$TOOLS_DIR" ]; then
    warn "'uv tool dir' failed — skipping quality gates"
    exit 0
fi

# has_rev <tool> <rev>... — true when every rev appears in the tool's receipt.
has_rev() {
    local tool="$1" rev
    shift
    local receipt="$TOOLS_DIR/$tool/uv-receipt.toml"
    [ -f "$receipt" ] || return 1
    for rev in "$@"; do
        grep -qF "rev=$rev" "$receipt" || return 1
    done
    return 0
}

install_tool() {
    local tool="$1" spec="$2"
    shift 2
    if ! "$UV_BIN" tool install -q "$spec" "$@" >/dev/null 2>&1; then
        warn "install of $tool failed (network?) — skipping"
        return 1
    fi
    printf 'installed %s\n' "$tool"
    return 0
}

log "ub-mode quality gates (crapper, dryer, mutator)"

if has_rev crapper "$CRAPPER_REV"; then
    printf 'crapper already at pinned rev\n'
else
    install_tool crapper "$CRAPPER_SPEC"
fi

if has_rev dryer "$DRYER_REV"; then
    printf 'dryer already at pinned rev\n'
else
    install_tool dryer "$DRYER_SPEC"
fi

# mutator needs crapper importable: install it into mutator's own environment.
if has_rev mutator "$MUTATOR_REV" "$CRAPPER_REV"; then
    printf 'mutator already at pinned rev\n'
else
    install_tool mutator "$MUTATOR_SPEC" --with "$CRAPPER_SPEC"
fi

exit 0
