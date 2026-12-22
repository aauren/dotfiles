-- opencode runs in a snacks terminal split, opencode.nvim sends file and line mentions to its prompt
local OPENCODE_CMD = "opencode"
local TERM_OPTS = {
	-- Pinned so that a count in front of a mapping doesn't spin up a second terminal
	count = 1,
	-- nvim's :terminal does 24-bit color but doesn't advertise it, so opencode would otherwise fall back to 256 colors
	env = { COLORTERM = "truecolor" },
	win = {
		position = "right",
		width = 0.5,
		-- We focus it explicitly, so that a failed mention can start it in the background
		enter = false,
		-- snacks maps Normal to NormalFloat, which gives opencode a lighter background than the rest of nvim
		wo = { winhighlight = "" },
	},
}

-- Inside a review tab (see config/user/review.lua) we want its own opencode instead of the regular one
local function terminal()
	local review = require("config.user.review").opencode_terminal()
	if review then
		return review.cmd, review.opts
	end
	return OPENCODE_CMD, TERM_OPTS
end

local function focus(term)
	if not term:on_current_tab() then
		-- Still open in another tab, so we pull it over to this one
		if term:win_valid() then
			term:hide()
		end
		term:show()
	end
	term:focus()
end

local function open()
	local term = Snacks.terminal.get(terminal())
	focus(term)
end

local function toggle()
	local term, created = Snacks.terminal.get(terminal())
	if not created and term:on_current_tab() then
		return term:hide()
	end
	focus(term)
end

-- Without a range this mentions the whole file
local function mention(from, to)
	local sent = require("opencode").mention(vim.api.nvim_buf_get_name(0), from, to)
	-- opencode.nvim doesn't start opencode itself, so if it wasn't running this gets it ready for another try
	local term = Snacks.terminal.get(terminal())
	if sent then
		focus(term)
	end
end

-- The visual selection if there is one, otherwise the cursor line
local function mention_this()
	mention(vim.fn.line("v"), vim.fn.line("."))
end

-- {{{ Prompt / command picker
-- opencode.nvim 2.0 dropped its select(), so this fills in opencode's prompt by pasting into the terminal instead
local PROMPTS = {
	{ "explain", "Explain {this} and its context" },
	{ "diagnostics", "Explain {diagnostics}" },
	{ "document", "Add comments documenting {this}" },
	{ "fix", "Fix {diagnostics}" },
	{ "implement", "Implement {this}" },
	{ "optimize", "Optimize {this} for performance and readability" },
	{ "review", "Review {this} for correctness and readability" },
	{ "test", "Add tests for {this}" },
}

local function paste(text)
	local term = Snacks.terminal.get(terminal())
	focus(term)
	local deadline = vim.uv.now() + 10000
	local function try()
		if not term:buf_valid() then
			return
		end
		-- opencode drops anything that arrives before its first render
		if table.concat(vim.api.nvim_buf_get_lines(term.buf, 0, -1, false)):match("%S") then
			vim.api.nvim_chan_send(vim.bo[term.buf].channel, "\27[200~" .. text .. "\27[201~")
		elseif vim.uv.now() < deadline then
			vim.defer_fn(try, 50)
		else
			vim.notify("Timed out waiting for opencode to start", vim.log.levels.ERROR, { title = "opencode" })
		end
	end
	try()
end

-- Same format that opencode uses for its own mentions
local function location(path, from, to)
	return ("@%s#%d%s"):format(path, from, to > from and "-" .. to or "")
end

-- Values for the placeholders in PROMPTS, ones that don't apply to the current buffer are left out
local function prompt_context()
	local path = vim.fn.expand("%:p")
	if vim.fn.filereadable(path) == 0 then
		return {}
	end
	path = vim.fn.fnamemodify(path, ":.")
	local from, to = vim.fn.line("v"), vim.fn.line(".")
	if from > to then
		from, to = to, from
	end

	local visual = vim.fn.mode():match("[vV\22]")
	local diagnostics = {}
	for _, d in ipairs(vim.diagnostic.get(0)) do
		local first, last = d.lnum + 1, (d.end_lnum or d.lnum) + 1
		if not visual or (first <= to and last >= from) then
			local message = d.message:gsub("%s+", " ")
			table.insert(diagnostics, ("%s (%s): %s"):format(location(path, first, last), d.source or "unknown", message))
		end
	end
	return {
		this = location(path, from, to),
		diagnostics = #diagnostics > 0 and table.concat(diagnostics, "\n") or nil,
	}
end

local function commands()
	local _, opts = terminal()
	local directory = "location[directory]=" .. (opts.cwd or vim.fn.getcwd())
	local cmd = { OPENCODE_CMD, "api", "command.list", "--param", directory }
	-- The first request for a directory comes back empty while opencode is still loading it
	for _ = 1, 3 do
		local res = vim.system(cmd, { text = true, timeout = 2000 }):wait()
		local ok, body = pcall(vim.json.decode, res.stdout or "")
		if not ok or type(body) ~= "table" or not body.data then
			break
		end
		if #body.data > 0 then
			return body.data
		end
		vim.wait(50)
	end
	return {}
end

local function select_prompt()
	local context = prompt_context()
	local items = {}
	for _, prompt in ipairs(PROMPTS) do
		local name, template = unpack(prompt)
		if context[template:match("{(%w+)}")] then
			local text = template:gsub("{(%w+)}", context)
			table.insert(items, { name = name, desc = (text:gsub("\n", ", ")), text = text })
		end
	end
	for _, command in ipairs(commands()) do
		local name = "/" .. command.name
		table.insert(items, { name = name, desc = command.description or "", text = name })
	end

	local width = 0
	for _, item in ipairs(items) do
		width = math.max(width, #item.name)
	end
	vim.ui.select(items, {
		prompt = "opencode",
		format_item = function(item)
			return item.name .. (" "):rep(width - #item.name + 2) .. item.desc
		end,
	}, function(item)
		if item then
			paste(item.text .. " ")
		end
	end)
end
-- }}}

-- {{{ Terminal colors
-- opencode's "system" theme builds itself from the terminal's fg/bg (OSC 10/11) and palette (OSC 4), but nvim's
-- :terminal reports a fake black/white for 10/11 and ignores OSC 4. So we ask the real terminal once at startup and
-- answer opencode's queries with that, falling back to nvim's own Normal colors and terminal palette.
local host_colors = {}

local function to_osc_rgb(color)
	if type(color) == "string" then
		color = vim.api.nvim_get_color_by_name(color)
	end
	if not color or color < 0 then
		return nil
	end
	return ("rgb:%02x/%02x/%02x"):format(bit.rshift(color, 16), bit.band(bit.rshift(color, 8), 0xff), bit.band(color, 0xff))
end

-- `key` is the OSC query minus its "?", e.g. "11" or "4;3"
local function color_for(key)
	if host_colors[key] then
		return host_colors[key]
	end
	if key == "10" or key == "11" then
		local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
		return to_osc_rgb(key == "10" and normal.fg or normal.bg)
	end
	local n = key:match("^4;(%d+)$")
	return n and to_osc_rgb(vim.b["terminal_color_" .. n] or vim.g["terminal_color_" .. n])
end

local function is_opencode(buf)
	local info = vim.b[buf].snacks_terminal
	return info and info.cmd == OPENCODE_CMD
end

local function setup_colors()
	local group = vim.api.nvim_create_augroup("user_opencode_colors", { clear = true })

	vim.api.nvim_create_autocmd("TermResponse", {
		group = group,
		callback = function(ev)
			local key, color = ev.data.sequence:match("^\27%]([%d;]+);(rgb:[%x/]+)")
			if key then
				host_colors[key] = color
			end
		end,
	})
	local queries = { "\27]10;?\7", "\27]11;?\7" }
	for i = 0, 15 do
		queries[#queries + 1] = ("\27]4;%d;?\7"):format(i)
	end
	vim.api.nvim_ui_send(table.concat(queries))

	-- So that indexed colors also render like the real terminal's palette, nvim reads these during TermOpen
	vim.api.nvim_create_autocmd("TermOpen", {
		group = group,
		callback = function(ev)
			if not is_opencode(ev.buf) then
				return
			end
			for i = 0, 15 do
				local r, g, b = (host_colors["4;" .. i] or ""):match("^rgb:(%x%x)%x*/(%x%x)%x*/(%x%x)")
				if r then
					vim.b[ev.buf]["terminal_color_" .. i] = "#" .. r .. g .. b
				end
			end
		end,
	})

	-- nvim's builtin fg/bg responder would otherwise answer first, so we take it over and only defer to it for
	-- terminals that aren't opencode
	local builtin
	local ok, autocmds = pcall(vim.api.nvim_get_autocmds, { group = "nvim.terminal", event = "TermRequest" })
	for _, au in ipairs(ok and autocmds or {}) do
		if au.desc == "Handles OSC foreground/background color requests" and type(au.callback) == "function" then
			builtin = au.callback
			vim.api.nvim_del_autocmd(au.id)
		end
	end
	vim.api.nvim_create_autocmd("TermRequest", {
		group = group,
		desc = "Answer opencode's OSC color queries with the real terminal's colors",
		callback = function(ev)
			if is_opencode(ev.buf) then
				local key = ev.data.sequence:match("^\27%]([%d;]+);%?$")
				local color = key and color_for(key)
				if color then
					vim.api.nvim_chan_send(vim.bo[ev.buf].channel, ("\27]%s;%s%s"):format(key, color, ev.data.terminator))
					return
				end
			end
			if builtin then
				builtin(ev)
			end
		end,
	})
end
-- }}}

return {
	{
		"nickjvandyke/opencode.nvim",
		lazy = false,
		dependencies = { "folke/snacks.nvim" },
		init = function()
			setup_colors()
			-- Needed for opencode.nvim to reload edited buffers, only on by default in nvim 0.13+
			vim.o.autoread = true
		end,
		keys = {
			{ "<c-q>", toggle, desc = "opencode Toggle", mode = { "n", "t", "i", "x" } },
			{ "<leader>aa", toggle, desc = "opencode Toggle" },
			{ "<leader>as", open, mode = { "n", "x" }, desc = "opencode Open Prompt" },
			{
				"<leader>ad",
				function()
					local cmd, opts = terminal()
					local term = Snacks.terminal.get(cmd, vim.tbl_extend("force", opts, { create = false }))
					if term then
						term:close()
					end
				end,
				desc = "opencode Close Terminal",
			},
			{ "<leader>at", mention_this, mode = { "n", "x" }, desc = "opencode Mention This" },
			{
				"<leader>af",
				function()
					mention()
				end,
				desc = "opencode Mention File",
			},
			{ "<leader>av", mention_this, mode = { "x" }, desc = "opencode Mention Selection" },
			{ "<leader>ap", select_prompt, mode = { "n", "x" }, desc = "opencode Select Prompt / Command" },
		},
	},
}

-- vim: fdm=marker ts=2 sw=2 sts=2 noet
