# Init order: mise activate → starship → zoxide → bash-completion → mcfly.
# `mise activate --shims`, not the full activate: ~10ms per shell start against ~400ms; shims apply no [env].
# shellcheck shell=bash disable=SC2148

stty -ixon 2>/dev/null || true

if command -v mise >/dev/null 2>&1; then
    eval "$(mise activate --shims bash)"
fi
if command -v starship >/dev/null 2>&1; then
    eval "$(starship init bash)"
fi
if command -v zoxide >/dev/null 2>&1; then
    eval "$(zoxide init --cmd cd bash)"
fi

for _bc in \
    /usr/share/bash-completion/bash_completion \
    /opt/homebrew/share/bash-completion/bash_completion \
    /usr/local/share/bash-completion/bash_completion; do
    # shellcheck disable=SC1090  # platform-dependent source path.
    [ -r "$_bc" ] && { . "$_bc"; break; }
done
unset _bc

export HISTFILE="${XDG_STATE_HOME:-$HOME/.local/state}/bash/history"
export HISTSIZE=10000 HISTCONTROL=ignoreboth
mkdir -p "${HISTFILE%/*}"
[ -e "$HISTFILE" ] || : >> "$HISTFILE"
shopt -s histappend
# cmdhist OFF: bracketed paste collapses to one multi-line entry, then Up floods readline with ^J.
shopt -u cmdhist

if command -v mcfly >/dev/null 2>&1; then
    eval "$(mcfly init bash)"
fi