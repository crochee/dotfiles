return {
	"stevearc/conform.nvim",
	event = "BufWritePre",
	cmd = { "ConformInfo", "DiffFormat", "DiffFormatToggle" },
	keys = {
		{
			"<leader>fm",
			function()
				require("conform").format({ async = true, lsp_format = "fallback" }, function(err)
					if err then
						vim.notify("format error: " .. tostring(err), vim.log.levels.WARN)
					end
				end)
			end,
			mode = { "n", "v" },
			desc = "Format code",
		},
		{ "<leader>=", "<cmd>DiffFormat<cr>", desc = "Format changed lines" },
	},
	init = function()
		vim.o.formatexpr = "v:lua.require'conform'.formatexpr()"
	end,
	--- Configure Conform
	config = function()
		require("conform").setup({
			formatters_by_ft = {
				lua = { "stylua" },
				go = { "gofumpt", "goimports-reviser" },
				rust = { "rustfmt" },
				sql = { "sqlfmt" },
				python = { "ruff_format", "ruff_organize_imports" },
				javascript = { "biome" },
				typescript = { "biome" },
				javascriptreact = { "biome" },
				typescriptreact = { "biome" },
				css = { "biome" },
				html = { "biome" },
				json = { "biome" },
				jsonc = { "biome" },
				yaml = { "biome" },
				sh = { "shfmt" },
				markdown = { "prettier", "injected" },
				toml = { "taplo" },
				c = { "clang-format" },
				cpp = { "clang-format" },
				["_"] = { "trim_whitespace", "trim_newlines" },
			},
		formatters = {
			-- biome handles json/jsonc/yaml/js/ts/jsx/tsx/css/html via one binary.
			-- conform runs `biome format $FILENAME` and auto-cd's to dirname for biome.json.
			["biome"] = {
				args = { "format", "--write", "$FILENAME" },
				-- Force stdin=false: tbl_deep_extend inherits conform's builtin stdin=true,
				-- and `--write` writes in place — stdin mode would treat stdout (summary)
				-- as the formatted buffer (data loss).
				stdin = false,
			},
			-- injected: conform's built-in treesitter detection supersedes any hand-rolled
			-- condition we might write.
		},
	})

		vim.g.diff_format = true
		local diff_format = function()
			if
				not vim.g.diff_format
				or vim.fn.executable("git") == 0
				or vim.api.nvim_get_option_value("filetype", { buf = 0 }) == "lua"
			then
				return
			end

			local buffer_readable = vim.fn.filereadable(vim.fn.bufname("%")) > 0
			if not buffer_readable then
				return
			end

			local file = vim.api.nvim_buf_get_name(0)
			local dir = vim.fs.dirname(file)
			local diff_lines = vim.fn.systemlist({ "git", "-C", dir, "diff", "--unified=0", "--", file })
			if vim.v.shell_error ~= 0 then
				return
			end

			local ranges = {}
			for _, line in ipairs(diff_lines) do
				local start_s, count_s = line:match("^@@ %-%d+,?%d* %+(%d+),?(%d*) @@")
				if start_s then
					local first = tonumber(start_s)
					local count = count_s ~= "" and tonumber(count_s) or 1
					if count > 0 then
						local last = first + count - 1
						local end_line = vim.api.nvim_buf_get_lines(0, last - 1, last, true)[1] or ""
						table.insert(ranges, {
							start = { first, 0 },
							["end"] = { last, #end_line },
						})
					end
				end
			end

			-- Format bottom-up so earlier edits do not shift subsequent hunk line numbers.
			local format = require("conform").format
			for i = #ranges, 1, -1 do
				format({
					lsp_format = "fallback",
					timeout_ms = 500,
					range = ranges[i],
				})
			end
		end
		vim.api.nvim_create_autocmd("BufWritePre", {
			pattern = "*",
			callback = diff_format,
			group = vim.api.nvim_create_augroup("Conform", { clear = true }),
			desc = "Auto format changed lines on save",
		})
		vim.api.nvim_create_user_command("DiffFormat", diff_format, { desc = "Format changed lines" })
		vim.api.nvim_create_user_command("DiffFormatToggle", function()
			vim.g.diff_format = not vim.g.diff_format
			local format_string = vim.g.diff_format and "ON" or "OFF"
			vim.notify("DiffFormat status " .. format_string)
		end, { desc = "toggle DiffFormat" })
	end,
}
