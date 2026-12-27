local wezterm = require("wezterm")
local nf = wezterm.nerdfonts

local COLORS = {
	active = { bg = "#f5a97f", fg = "#181926" },
	hover = { bg = "#f5bde6", fg = "#181926" },
	default = { bg = "#363a4f", fg = "#cad3f5" },
}
local ARC_BG = "#181926"
local BOLD = { Attribute = { Intensity = "Bold" } }

local function plain_title(pane)
	local name = (pane.foreground_process_name or ""):gsub("(.*[/\\])(.*)", "%2"):gsub("%.exe$", "")
	local base = pane.title or ""
	local domain = pane.domain_name or ""
	local is_ssh = domain:match("^SSH:") ~= nil
	local is_wsl = name:match("^wsl") ~= nil
	local is_admin = base:match("^Administrator: ") ~= nil or base:match("%(Admin%)") ~= nil
	if is_ssh then name = domain:gsub("^SSH:(.*)", "%1") end

	local title = base
	if name ~= "" then
		if base ~= "" and base ~= "wezterm" then
			title = name .. " " .. base
		else
			title = name
		end
	end
	if base == "Debug" then title = nf.fa_bug .. " DEBUG" end
	if base:match("^InputSelector:") then title = base:gsub("^InputSelector:", nf.fa_search) end

	local icon = ""
	if is_ssh then
		icon = nf.md_ssh .. " "
	elseif is_wsl then
		icon = nf.cod_terminal_linux .. " "
	elseif is_admin then
		icon = nf.md_shield_half_full .. " "
	end
	if pane.has_unseen_output then icon = icon .. nf.fa_circle .. " " end
	return icon .. title
end

local function render(state, tab, max_width)
	local c = COLORS[state]
	local limit = math.max(1, (max_width or 25) - 2)
	local text = wezterm.truncate_right(" " .. plain_title(tab.active_pane), limit)
	local width = wezterm.column_width(text)
	if width < limit then
		text = text .. string.rep(" ", limit - width)
	end
	return wezterm.format({
		{ Foreground = { Color = c.bg } },
		{ Background = { Color = ARC_BG } },
		{ Text = nf.ple_left_half_circle_thick },
		{ Foreground = { Color = c.fg } },
		{ Background = { Color = c.bg } },
		BOLD,
		{ Text = text },
		{ Foreground = { Color = c.bg } },
		{ Background = { Color = ARC_BG } },
		{ Text = nf.ple_right_half_circle_thick },
		"ResetAttributes",
	})
end

local M = {}

M.setup = function()
	if M._registered then return end
	M._registered = true
	wezterm.on("format-tab-title", function(tab, _tabs, _panes, _config, hover, max_width)
		local state = tab.is_active and "active" or hover and "hover" or "default"
		return render(state, tab, max_width)
	end)
end

return M
