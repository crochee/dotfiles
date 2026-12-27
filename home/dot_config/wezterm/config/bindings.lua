-- mod = SUPER on macOS, CTRL elsewhere; WezTerm's default keys stay enabled.
local wezterm = require("wezterm")
local platform = require("utils.platform")
local act = wezterm.action

local mod = platform.is_mac and "SUPER" or "CTRL"
local re_mod = "SHIFT|" .. mod
local copy_mod = platform.is_mac and "SUPER" or "CTRL|SHIFT"

local function smart_split(window, pane)
	local dim = pane:get_dimensions()
	if dim.pixel_height > dim.pixel_width then
		window:perform_action(act.SplitVertical({ domain = "CurrentPaneDomain" }), pane)
	else
		window:perform_action(act.SplitHorizontal({ domain = "CurrentPaneDomain" }), pane)
	end
end

local WSL_DISTRO_KEY = "wsl_distro"
local function wsl_distro()
	local cached = wezterm.GLOBAL[WSL_DISTRO_KEY]
	if type(cached) == "string" and cached ~= "" then return cached end
	local distro = os.getenv("WSL_DEFAULT_DISTRO") or ""
	if distro == "" then
		local ok, out = wezterm.run_child_process({ "wsl.exe", "-l", "--quiet" })
		if ok and out then
			for line in out:gsub("\0", ""):gmatch("[^\r\n]+") do
				line = line:match("^%s*(.-)%s*$") or ""
				if line ~= "" and not line:find("Windows", 1, true) then
					distro = (line:match("^([^(]+)") or line):gsub("%s+$", "")
					break
				end
			end
		end
	end
	if distro ~= "" then wezterm.GLOBAL[WSL_DISTRO_KEY] = distro end
	return distro
end

local function open_target(target)
	if target:sub(1, 1) == "~" then target = wezterm.home_dir .. target:sub(2) end
	local uri = target
	if platform.is_win and target:sub(1, 1) == "/" then
		local distro = wsl_distro()
		if distro ~= "" then uri = "file://wsl.localhost/" .. distro .. target end
	elseif target:match("^%a:[/\\]") then
		uri = "file:///" .. target:gsub("\\", "/")
	elseif target:sub(1, 1) == "/" then
		uri = "file://" .. target
	end
	wezterm.open_with(uri)
end

local function prompt(description, callback)
	return act.PromptInputLine({
		description = description,
		action = wezterm.action_callback(callback),
	})
end

local function quick_select_with_prefix(prefix)
	local escaped = prefix:gsub("[%.%^%$%*%+%?%(%)%[%]%{%}%|\\]", function(c)
		return "\\" .. c
	end)
	return act.QuickSelectArgs({ patterns = { escaped .. "\\S*" } })
end

local function open_selected_url(window, pane)
	local url = window:get_selection_text_for_pane(pane)
	if url ~= "" then wezterm.open_with(url) end
end

local URL_PATTERNS = {
	"\\((https?://\\S+)\\)",
	"\\[(https?://\\S+)\\]",
	"\\{(https?://\\S+)\\}",
	"<(https?://\\S+)>",
	"\\bhttps?://\\S+[)/a-zA-Z0-9-]+",
}

local DEFS = {
	{ key = "F3", mods = "NONE", action = act.ShowLauncher },
	{ key = "F4", mods = "NONE", action = act.ShowLauncherArgs({ flags = "FUZZY|TABS" }) },
	{ key = "F5", mods = "NONE", action = act.ShowLauncherArgs({ flags = "FUZZY|WORKSPACES" }) },
	{ key = " ", mods = mod, action = act.ShowLauncher },

	{ key = "c", mods = copy_mod, action = act.CopyTo("ClipboardAndPrimarySelection") },
	{ key = "v", mods = copy_mod, action = act.PasteFrom("Clipboard") },
	{ key = "f", mods = re_mod, action = act.Search("CurrentSelectionOrEmptyString") },
	{ key = " ", mods = re_mod, action = act.QuickSelect },
	{ key = "x", mods = re_mod, action = act.ActivateCopyMode },
	{ key = "e", mods = re_mod, action = act.PaneSelect },
	{ key = "k", mods = re_mod, action = act.ClearScrollback("ScrollbackAndViewport") },
	{ key = "k", mods = "ALT|SHIFT", action = act.ClearScrollback("ScrollbackOnly") },

	{
		key = ";", mods = mod,
		action = act.QuickSelectArgs({
			label = "open URL",
			patterns = URL_PATTERNS,
			action = wezterm.action_callback(open_selected_url),
		}),
	},
	{
		key = "/", mods = mod,
		action = prompt("quick select prefix:", function(win, pane, line)
			if line and line ~= "" then win:perform_action(quick_select_with_prefix(line), pane) end
		end),
	},
	{
		key = "'", mods = mod,
		action = prompt("open path or URL:", function(_win, _pane, line)
			if line and line ~= "" then open_target(line) end
		end),
	},

	{ key = "\r", mods = mod, action = wezterm.action_callback(smart_split) },
	{ key = "\r", mods = re_mod, action = act.CloseCurrentPane({ confirm = false }) },

	{ key = "LeftArrow", mods = mod, action = act.AdjustPaneSize({ "Left", 3 }) },
	{ key = "RightArrow", mods = mod, action = act.AdjustPaneSize({ "Right", 3 }) },
	{ key = "UpArrow", mods = mod, action = act.AdjustPaneSize({ "Up", 3 }) },
	{ key = "DownArrow", mods = mod, action = act.AdjustPaneSize({ "Down", 3 }) },
	{ key = "LeftArrow", mods = re_mod, action = act.ActivatePaneDirection("Left") },
	{ key = "RightArrow", mods = re_mod, action = act.ActivatePaneDirection("Right") },
	{ key = "UpArrow", mods = re_mod, action = act.ActivatePaneDirection("Up") },
	{ key = "DownArrow", mods = re_mod, action = act.ActivatePaneDirection("Down") },
}

return {
	apply_to_config = function(config)
		config.keys = DEFS
	end,
}
