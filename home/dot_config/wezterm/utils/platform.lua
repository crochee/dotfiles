local wezterm = require("wezterm")

local triple = wezterm.target_triple or ""
local is_win = triple:find("windows", 1, true) ~= nil
local is_linux = triple:find("linux", 1, true) ~= nil
local is_mac = triple:find("darwin", 1, true) ~= nil or triple:find("apple", 1, true) ~= nil
return {
	os = is_win and "windows" or is_linux and "linux" or is_mac and "mac" or "unknown",
	is_win = is_win,
	is_linux = is_linux,
	is_mac = is_mac,
}
