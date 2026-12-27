local wezterm = require("wezterm")
local platform = require("utils.platform")

return {
	apply_to_config = function(config)
		config.default_cwd = wezterm.home_dir
		if platform.is_win then
			config.default_prog = { "wsl", "--cd", "~" }
			config.launch_menu = {
				{ label = "WSL (default)", args = { "wsl", "--cd", "~" } },
				{ label = "WSL bash", args = { "wsl", "--cd", "~", "bash", "-l" } },
				{ label = "WSL zsh", args = { "wsl", "--cd", "~", "zsh", "-l" } },
				{ label = "PowerShell 7", args = { "pwsh" } },
				{ label = "PowerShell 5", args = { "powershell" } },
				{ label = "Command Prompt", args = { "cmd.exe" } },
				{ label = "Zsh (native)", args = { "zsh", "-l" } },
				{ label = "Bash (native)", args = { "bash", "-l" } },
				{ label = "PowerShell (admin)", args = { "powershell", "-Command", "Start-Process powershell -Verb RunAs" } },
			}
		elseif platform.is_mac then
			config.default_prog = { "zsh", "-l" }
			config.launch_menu = {
				{ label = "Zsh (default)", args = { "zsh", "-l" } },
				{ label = "Bash", args = { "bash", "-l" } },
			}
		elseif platform.is_linux then
			config.default_prog = { "bash", "-l" }
			config.launch_menu = {
				{ label = "Bash (default)", args = { "bash", "-l" } },
				{ label = "Zsh", args = { "zsh", "-l" } },
			}
		end
	end,
}
