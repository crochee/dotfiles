-- project.nvim (DrKJeff16 actively maintained fork for Neovim 0.11–0.13 native LSP)
-- + telescope 扩展：
--   <leader>fp  在项目根下 find_files
--   <leader>fP  切换最近项目（telescope projects 扩展，带预览）
return {
	"DrKJeff16/project.nvim",
	event = "VeryLazy",
	cmd = "Project",
	keys = {
		{
			"<leader>fp",
			function()
				local ok, project = pcall(require, "project")
				local root = ok and project.get_project_root() or nil
				require("telescope.builtin").find_files({
					prompt_title = "Project files",
					cwd = root or vim.fn.getcwd(),
				})
			end,
			desc = "Project files (cwd = project root)",
		},
		{
			"<leader>fP",
			function()
				local telescope = require("telescope")
				telescope.load_extension("projects")
				telescope.extensions.projects.projects({})
			end,
			desc = "Switch project (telescope projects)",
		},
	},
	config = function()
		require("project").setup({
			patterns = require("configs.root_markers"),
			manual_mode = false,
			scope_chdir = "tab",
			silent_chdir = true,
		})
		pcall(function()
			require("project.core").on_buf_enter()
		end)
	end,
}
