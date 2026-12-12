-- Native LSP (Neovim 0.13+) backed by nvim-lspconfig's `lsp/*.lua` defaults.
-- Local per-server overrides live in `after/lsp/<name>.lua` (loaded after
-- nvim-lspconfig in runtimepath order so overrides win automatically).

local SERVERS = {
	"bashls",
	"clangd",
	"cssls",
	"eslint",
	"gopls",
	"html",
	"jdtls",
	"jsonls",
	"kotlin_language_server",
	"lua_ls",
	"pyright",
	"taplo",
	"ts_ls",
	"vimls",
	"yamlls",
}

return {
	"neovim/nvim-lspconfig",
	event = { "BufReadPre", "BufNewFile", "VeryLazy" },
	dependencies = { "saghen/blink.cmp" },
	config = function()
		-- Register blink.cmp capabilities before enabling servers so the first
		-- opened buffer negotiates completion capabilities even before InsertEnter.
		local ok_blink, blink = pcall(require, "blink.cmp")
		if ok_blink then
			local base = vim.lsp.config["*"] and vim.lsp.config["*"].capabilities
			vim.lsp.config("*", {
				capabilities = blink.get_lsp_capabilities(base),
			})
		end

		vim.diagnostic.config({
			severity_sort = true,
			float = { border = "rounded", source = "if_many" },
		})

		vim.lsp.enable(SERVERS)

		-- LspAttach: buffer-local keymaps. Built-in defaults (grn/grr/gri/gra/gO/K/Ctrl-S) stay active.
		vim.api.nvim_create_autocmd("LspAttach", {
			group = vim.api.nvim_create_augroup("user_lsp_attach", { clear = true }),
			callback = function(ev)
				local client = vim.lsp.get_client_by_id(ev.data.client_id)
				if not client then
					return
				end
				local buf = ev.buf

				local function map(mode, lhs, rhs, desc)
					vim.keymap.set(mode, lhs, rhs, { buf = buf, desc = "LSP: " .. desc, silent = true })
				end

				map("n", "<leader>rn", vim.lsp.buf.rename, "rename")
				map("n", "<leader>ca", vim.lsp.buf.code_action, "code action")
				map("n", "<leader>gd", vim.lsp.buf.definition, "goto definition")
				map("n", "<leader>gh", vim.lsp.buf.hover, "hover")
				map("n", "<leader>gD", vim.lsp.buf.declaration, "goto declaration")
				map("n", "<leader>gi", vim.lsp.buf.implementation, "goto implementation")
				map("n", "<leader>gr", vim.lsp.buf.references, "references")
				map("n", "<leader>gtd", vim.lsp.buf.type_definition, "goto type definition")
				map("n", "<leader>gs", vim.lsp.buf.signature_help, "signature help")
				map("n", "<leader>go", vim.diagnostic.open_float, "open diagnostic float")

				local function diagnostic_jump(count)
					return function()
						vim.diagnostic.jump({
							count = count,
							on_jump = function(_, bufnr)
								vim.diagnostic.open_float({ bufnr = bufnr, scope = "cursor", focus = false })
							end,
						})
					end
				end
				map("n", "<leader>gp", diagnostic_jump(-1), "prev diagnostic")
				map("n", "<leader>gn", diagnostic_jump(1), "next diagnostic")
				map("n", "<leader>gq", vim.diagnostic.setloclist, "diagnostics to loclist")
			end,
		})
	end,
}
