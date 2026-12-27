#!/usr/bin/env bash
# crapper, dryer and mutator, the quality gates the ub-mode skill relies on.
# uv and not mise: they are published only as git repos, and the PyPI projects
# named `dryer` and `mutator` are unrelated packages. Never fails the apply: a
# missing uv (mise installs it) or a network error degrades to a warning.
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
    for c in "${MISE_DATA_DIR:-$HOME/.local/share/mise}/shims/uv" "$HOME/.local/bin/uv" /usr/local/bin/uv /usr/bin/uv; do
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

# has_rev <tool> <rev>... — true when every rev appears in the tool's receipt,
# which records the git rev it was built from: a pinned tool costs no network.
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
