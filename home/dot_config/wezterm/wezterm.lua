local wezterm = require("wezterm")

require("events.tab-title").setup()
require("events.status").setup()

local config = wezterm.config_builder()
require("config.appearance").apply_to_config(config)
require("config.bindings").apply_to_config(config)
require("config.general").apply_to_config(config)
require("config.launch").apply_to_config(config)
return config
