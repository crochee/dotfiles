local wezterm = require("wezterm")

local ARROW = utf8.char(0xe0b2)
local TEXT = "#181926"
local COLORS = {
	blue = "#8aadf4",
	pink = "#f5bde6",
	yellow = "#eed49f",
	green = "#a6da95",
	red = "#ed8796",
}
local BOLD = { Attribute = { Intensity = "Bold" } }

local function short_host(name)
	if not name or name == "" then return "" end
	return name:match("^[^.]+") or name
end

local function cwd_and_host(pane)
	local ok, cwd_uri = pcall(function() return pane:get_current_working_dir() end)
	if not ok or not cwd_uri then return "", short_host(wezterm.hostname()) end
	local cwd, hostname = "", ""
	if type(cwd_uri) == "userdata" then
		cwd = cwd_uri.file_path or ""
		hostname = short_host(cwd_uri.host or wezterm.hostname())
	else
		local s = cwd_uri:sub(8)
		local slash = s:find("/", 1, true)
		if slash then
			hostname = short_host(s:sub(1, slash - 1))
			cwd = s:sub(slash):gsub("%%(%x%x)", function(hex)
				return string.char(tonumber(hex, 16))
			end)
		end
	end
	if hostname == "" then hostname = short_host(wezterm.hostname()) end
	local home = wezterm.home_dir
	if cwd == home then
		cwd = "~"
	elseif cwd:sub(1, #home + 1) == home .. "/" then
		cwd = "~" .. cwd:sub(#home + 1)
	end
	return cwd, hostname
end

local function render(items)
	local out = {}
	for i, item in ipairs(items) do
		out[#out + 1] = { Foreground = { Color = TEXT } }
		out[#out + 1] = { Background = { Color = item.color } }
		out[#out + 1] = BOLD
		out[#out + 1] = { Text = " " .. item.text .. " " }
		if i < #items then
			out[#out + 1] = { Foreground = { Color = items[i + 1].color } }
			out[#out + 1] = { Text = ARROW }
		end
	end
	out[#out + 1] = "ResetAttributes"
	return wezterm.format(out)
end

local M = {}

M.setup = function()
	if M._registered then return end
	M._registered = true

	wezterm.on("update-right-status", function(window, pane)
		local items = {}
		local cwd, host = cwd_and_host(pane)
		if cwd ~= "" then items[#items + 1] = { text = cwd, color = COLORS.blue } end
		if host ~= "" then items[#items + 1] = { text = host, color = COLORS.pink } end
		items[#items + 1] = { text = wezterm.strftime("%a %b %-d %H:%M"), color = COLORS.yellow }
		for _, b in ipairs(wezterm.battery_info()) do
			local pct = b.state_of_charge * 100
			local color = pct >= 50 and COLORS.green or pct >= 20 and COLORS.yellow or COLORS.red
			items[#items + 1] = { text = string.format("%.0f%%", pct), color = color }
		end
		window:set_right_status(render(items))
	end)
end

return M
