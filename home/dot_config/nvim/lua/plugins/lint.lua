return {
	"mfussenegger/nvim-lint",
	event = { "BufReadPost", "BufNewFile" },
	config = function()
		local lint = require("lint")
		lint.linters_by_ft = {
			sh = { "shellcheck" },
			bash = { "shellcheck" },
			zsh = { "shellcheck" },
			yaml = { "yamllint" },
			markdown = { "codespell" },
			css = { "stylelint" },
			scss = { "stylelint" },
			less = { "stylelint" },
			sql = { "sqlfluff" },
			python = { "ruff" },
		}

		-- sqlfluff refuses to run without a dialect; a project .sqlfluff still overrides it.
		lint.linters.sqlfluff.args = { "lint", "--dialect=postgres", "--format=json", "-" }

		local function run(buf)
			local cwd = vim.fs.root(buf, require("configs.root_markers")) or vim.fn.getcwd()
			lint.try_lint(nil, { cwd = cwd })
		end

		vim.api.nvim_create_autocmd({ "BufReadPost", "BufNewFile", "BufWritePost" }, {
			group = vim.api.nvim_create_augroup("user_lint", { clear = true }),
			callback = function(ev)
				run(ev.buf)
			end,
		})

		run(vim.api.nvim_get_current_buf())

		vim.api.nvim_create_user_command("Lint", function()
			run(0)
		end, { desc = "Trigger nvim-lint on current buffer" })
	end,
}
