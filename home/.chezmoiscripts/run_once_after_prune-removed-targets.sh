#!/bin/sh
# chezmoi keeps a target whose source is gone; omp would still load the switch.
set -u

rm -f "$HOME/.omp/agent/extensions/minimax-5h-switch.ts"
rm -rf "$HOME/.omp/agent/extensions/omp-workbench/src/editor"
rm -f "$HOME/.config/nvim/lua/configs/wezterm-osc.lua"
rm -f "$HOME/.config/nvim/README.md"
rm -f "$HOME/.local/bin/sync-wox-shortcuts-db"
rm -rf "$HOME/.wox"
exit 0
