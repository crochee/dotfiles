local wezterm = require("wezterm")
local platform = require("utils.platform")
local session_type = os.getenv("XDG_SESSION_TYPE") or ""

return {
	apply_to_config = function(config)
		config.use_ime = true
		if platform.is_linux and session_type ~= "wayland" then
			config.xim_im_name = "fcitx"
		end
		config.animation_fps = 60
		config.max_fps = 60
		config.front_end = "WebGpu"
		config.webgpu_power_preference = "HighPerformance"
		config.enable_wayland = session_type == "wayland"

		config.color_scheme = "Catppuccin Macchiato (Gogh)"
		config.colors = {
			cursor_bg = "#f5bde6",
			cursor_border = "#f5bde6",
			cursor_fg = "#181926",
			selection_bg = "#7dc4e4",
			selection_fg = "#181926",
			split = "#f5a97f",
			scrollbar_thumb = "#5b6078",
			tab_bar = {
				background = "#181926",
				active_tab = { bg_color = "#f5a97f", fg_color = "#181926" },
				inactive_tab = { bg_color = "#363a4f", fg_color = "#cad3f5" },
				inactive_tab_hover = { bg_color = "#f5bde6", fg_color = "#181926" },
				new_tab = { bg_color = "#181926", fg_color = "#cad3f5" },
				new_tab_hover = { bg_color = "#363a4f", fg_color = "#cad3f5" },
			},
		}
		config.font = wezterm.font("JetBrainsMono Nerd Font")
		config.font_size = platform.is_mac and 24 or 22
		config.line_height = 1.2
		-- Also thickens the split-pane divider (WezTerm has no active-pane border).
		config.underline_thickness = 2.0

		config.window_background_opacity = 1.0
		config.text_background_opacity = 1.0
		config.enable_scroll_bar = true
		config.scrollback_lines = 5000
		config.default_cursor_style = "BlinkingBar"
		config.window_padding = { left = 5, right = 10, top = 12, bottom = 7 }
		config.inactive_pane_hsb = { saturation = 0.75, brightness = 0.5 }
		config.pane_focus_follows_mouse = true

		config.enable_tab_bar = true
		-- Keep the tab bar (right status and window drag area) visible with one tab.
		config.hide_tab_bar_if_only_one_tab = false
		config.use_fancy_tab_bar = false
		config.tab_max_width = 25
		config.show_tab_index_in_tab_bar = false
		config.switch_to_last_active_tab_when_closing_tab = true

		config.window_decorations = "INTEGRATED_BUTTONS|RESIZE"
		config.window_close_confirmation = "AlwaysPrompt"
		config.window_frame = {
			active_titlebar_bg = "#24273a",
			inactive_titlebar_bg = "#181926",
			active_titlebar_fg = "#cad3f5",
			inactive_titlebar_fg = "#8087a2",
			active_titlebar_border_bottom = "#f5a97f",
			inactive_titlebar_border_bottom = "#363a4f",
			button_bg = "#363a4f",
			button_fg = "#cad3f5",
			button_hover_bg = "#f5a97f",
			button_hover_fg = "#181926",
		}
		config.skip_close_confirmation_for_processes_named = {
			"bash", "sh", "zsh", "tmux",
			"cmd.exe", "pwsh.exe", "powershell.exe",
		}
	end,
}
