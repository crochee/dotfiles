local M = {}

local function root_or_cwd()
	return vim.fs.root(0, require("configs.root_markers")) or vim.fn.getcwd()
end

local function vim_pattern(s)
	return s:sub(1, 2) == "\\v" and s or "\\v" .. s
end

local function escape_replacement(s)
	return (s:gsub("\\", "\\\\"):gsub("&", "\\&"):gsub("~", "\\~"))
end

local function collect(pattern, root)
	local r = vim
		.system(
			{ "rg", "--vimgrep", "--no-heading", "--color=never", "--smart-case", "--", pattern },
			{ cwd = root, text = true }
		)
		:wait()
	if r.code == 1 then
		return {}, {}
	end
	if r.code ~= 0 then
		vim.notify("replace: " .. (r.stderr or "rg failed"), vim.log.levels.ERROR)
		return nil, nil
	end

	local items, files, seen = {}, {}, {}
	for line in (r.stdout or ""):gmatch("[^\r\n]+") do
		local file, lnum, col, text = line:match("^(.-):(%d+):(%d+):(.*)$")
		if file then
			if file:sub(1, 1) ~= "/" then
				file = vim.fs.joinpath(root, file)
			end
			items[#items + 1] = { filename = file, lnum = tonumber(lnum), col = tonumber(col), text = text }
			if not seen[file] then
				seen[file] = true
				files[#files + 1] = file
			end
		end
	end
	return items, files, seen
end

function M.replace(pattern, replacement, opts)
	opts = opts or {}
	if not pattern or pattern == "" then
		vim.notify("replace: empty pattern", vim.log.levels.WARN)
		return false
	end

	local root = opts.root or root_or_cwd()
	local items, files = collect(pattern, root)
	if not items then
		return false
	end
	if #items == 0 then
		vim.notify("replace: no matches for " .. pattern, vim.log.levels.INFO)
		return false
	end

	vim.fn.setqflist({}, "r", { title = "Replace: " .. pattern, items = items })
	vim.notify(string.format("replace: %d matches in %d files", #items, #files), vim.log.levels.INFO)
	if opts.confirm ~= false then
		local choice =
			vim.fn.confirm(string.format("Replace %d matches in %d files?", #items, #files), "&Yes\n&No", 2)
		if choice ~= 1 then
			return false
		end
	end

	local pat = vim_pattern(pattern)
	local repl = escape_replacement(replacement)
	local changed = 0
	for _, file in ipairs(files) do
		local buf = vim.fn.bufadd(file)
		vim.fn.bufload(buf)
		local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
		local out = {}
		local dirty = false
		for i, line in ipairs(lines) do
			local new = vim.fn.substitute(line, pat, repl, "g")
			if new ~= line then
				dirty = true
			end
			out[i] = new
		end
		if dirty then
			vim.api.nvim_buf_set_lines(buf, 0, -1, false, out)
			vim.api.nvim_buf_call(buf, function()
				vim.cmd("silent write")
			end)
			changed = changed + 1
		end
	end
	vim.notify(string.format("replace: updated %d file(s)", changed), vim.log.levels.INFO)
	return true
end

function M.prompt()
	local pattern = vim.fn.input("Find (regex): ", vim.fn.expand("<cword>"))
	if pattern == "" then
		return
	end
	M.replace(pattern, vim.fn.input("Replace with: "))
end

function M.setup()
	vim.keymap.set("n", "<leader>fr", M.prompt, { desc = "Replace in project", silent = true })
	vim.api.nvim_create_user_command("ProjectReplace", M.prompt, { desc = "Replace in project" })
end

return M
