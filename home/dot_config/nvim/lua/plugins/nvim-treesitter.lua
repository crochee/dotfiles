-- nvim-treesitter (main 分支): 高亮/fold 由 Neovim 内置 vim.treesitter 提供,
-- 插件只管 parser 的安装/更新. 这是 README "Supported features" 一节给出的官方接法.
local installed = {}
local available = {}

local function is_installed(lang)
	if installed[lang] == nil then
		installed[lang] = vim.list_contains(require("nvim-treesitter").get_installed(), lang)
	end
	return installed[lang]
end

local function is_available(lang)
	if available[lang] == nil then
		available[lang] = vim.list_contains(require("nvim-treesitter").get_available(), lang)
	end
	return available[lang]
end

local function start_treesitter(buf, lang)
	if not vim.api.nvim_buf_is_valid(buf) then
		return
	end
	if not vim.treesitter.language.add(lang) then
		vim.notify("Cannot load treesitter parser for language " .. lang, vim.log.levels.WARN)
		return
	end
	vim.treesitter.start(buf)
	if vim.treesitter.query.get(lang, "indents") then
		vim.bo[buf].indentexpr = require("nvim-treesitter").indentexpr
	end
	local win = vim.fn.bufwinid(buf)
	if win ~= -1 then
		vim.wo[win].foldmethod = "expr"
		vim.wo[win].foldexpr = vim.treesitter.foldexpr
		vim.wo[win].foldlevel = 99
	end
end

return {
	{
		"nvim-treesitter/nvim-treesitter",
		branch = "main",
		lazy = false,
		build = ":TSUpdate",
		config = function()
			vim.api.nvim_create_autocmd("FileType", {
				group = vim.api.nvim_create_augroup("user_treesitter", { clear = true }),
				callback = function(ev)
					local lang = vim.treesitter.language.get_lang(ev.match)
					if not lang then
						return
					end
					local ts = require("nvim-treesitter")
					if is_installed(lang) then
						start_treesitter(ev.buf, lang)
					elseif is_available(lang) then
						ts.install(lang):await(function()
							installed[lang] = true
							vim.schedule(function()
								start_treesitter(ev.buf, lang)
							end)
						end)
					end
				end,
			})
		end,
	},
	{
		"nvim-treesitter/nvim-treesitter-context",
		event = "VeryLazy",
		keys = {
			{ "<leader>lc", function() require("treesitter-context").go_to_context() end, desc = "Jump to context" },
		},
		opts = { mode = "cursor", max_lines = 3 },
	},
}
