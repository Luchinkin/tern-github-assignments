--!strict
local watches = require("./watches")
local ui = tern.ui

type State = {
	raw: string, list: watches.List, names: {string}, problem: string?,
	confirm: string?, draft: string, cursor: number, notice: string?, health: any,
}

local function refresh(s: State): boolean
	local ok, raw = pcall(watches.read)
	local health = tern.kv.get("health") or {}
	local changed = false
	for _, name in s.names do
		if s.health[name] ~= health[name] then changed = true; break end
	end
	s.health = health
	if ok and s.raw == raw and not s.problem then return changed end
	local parsed, result = false, nil :: any
	if ok then parsed, result = pcall(watches.decode, raw) end
	local problem = if not ok then tostring(raw) elseif not parsed then tostring(result) else nil
	if problem and s.problem == problem then return changed end
	s.problem, s.confirm = problem, nil
	if not problem then
		s.raw, s.list, s.names = raw, result, {}
		for name in s.list do table.insert(s.names, name) end
		table.sort(s.names, function(a, b) return a:lower() < b:lower() end)
	end
	return true
end

local function apply(s: State, action: string, name: string)
	if s.problem then return end
	local ok, err = pcall(watches.change, s.raw, action, name)
	s.notice, s.confirm = if ok then nil else tostring(err), nil
	if ok and action == "add" then s.draft, s.cursor = "", 0 end
	refresh(s)
end

-- GitHub repository slugs and github.com links are ASCII; byte offsets are
-- therefore the same as the UTF-16 offsets in Tern's native edit events.
local function edit(s: State, from: number, to: number, text: string, cursor: number)
	if text:find("[^ -~]") then s.notice = "Enter a single GitHub repository name or URL."; return end
	s.draft = s.draft:sub(1, from) .. text .. s.draft:sub(to + 1)
	s.cursor, s.confirm, s.notice = cursor, nil, nil
end

local function repositoryRow(s: State, name: string): Node
	local active = s.list[name]
	local state = if not active then "Disabled" else s.health[name] or "Checking…"
	local tone = if not active then "muted" elseif state == "Watching" then "success" elseif state == "Checking…" then "accent" else "warning"
	local actions: {Node}
	if s.confirm == name then
		actions = {
			ui.button("Cancel", {key = "cancel", actions = {click = "cancel"}}),
			ui.button("Delete watch", {key = "confirm", variant = "danger", actions = {click = "delete=" .. name}}),
		}
	else
		actions = {
			ui.button(if active then "Disable" else "Enable", {key = "switch", actions = {click = (if active then "disable=" else "enable=") .. name}}),
			ui.button("Delete", {key = "remove", variant = "quiet", actions = {click = "remove=" .. name}}),
		}
	end
	return ui.node("row", {key = "r" .. tern.sha256(name):sub(1, 16), role = "watch.row", gap = "sm"}, {
		ui.node("col", {grow = 1, gap = "xs", role = "watch.name"}, {
			ui.text({ui.span(name, if active then "strong" else "muted")}),
			if s.confirm == name then ui.text({ui.span("Remove from this list only? The GitHub repository is not affected.", "warning")}) else ui.badge(state, tone),
		}),
		ui.row(actions),
	})
end

local def: BlockDef<State> = {
	font = "sans", features = {"edit"} :: {"edit" | "undo" | "send"},
	init = function(cx)
		local s: State = {raw = "", list = {}, names = {}, draft = "", cursor = 0, health = {}}
		refresh(s)
		local function sync()
			for _, p in tern.pane.list() do
				if p.pane == cx.pane then
					if refresh(s) then cx:render() end
					tern.timer(2000, sync)
					return
				end
			end
		end
		tern.timer(2000, sync)
		return s
	end,
	title = function() return "GitHub Repositories" end,
	event = function(s, ev, cx)
		if ev.ev == "focus" then cx:frame({{"focus", "main.add.repo"}}); return end
		if ev.ev == "edit" and ev.len == #s.draft then edit(s, ev.from, ev.to, ev.text, ev.cursor); return end
		local act = ev.act
		if act == "add" then apply(s, act, s.draft)
		elseif act == "remove" then s.confirm, s.notice = ev.value, nil
		elseif act == "cancel" then s.confirm = nil
		elseif act == "delete" and s.confirm == ev.value then apply(s, act, ev.value)
		elseif act == "enable" or act == "disable" then apply(s, act, ev.value)
		elseif act == "config" then cx:open(watches.path)
		end
	end,
	key = function(s, k, cx)
		if k.ctrl or k.meta or k.alt then return false end
		local i = s.cursor
		if k.name == "escape" then
			if s.confirm then s.confirm = nil else s.draft, s.cursor, s.notice = "", 0, nil end
		elseif k.name == "enter" and not s.confirm then apply(s, "add", s.draft)
		elseif k.name == "left" then s.cursor = math.max(0, i - 1)
		elseif k.name == "right" then s.cursor = math.min(#s.draft, i + 1)
		elseif k.name == "home" then s.cursor = 0
		elseif k.name == "end" then s.cursor = #s.draft
		elseif k.name == "backspace" and i > 0 then edit(s, i - 1, i, "", i - 1)
		elseif k.name == "delete" and i < #s.draft then edit(s, i, i + 1, "", i)
		elseif k.text then edit(s, i, i, k.text, i + #k.text)
		else return false end
		cx:frame({{"focus", "main.add.repo"}})
		return true
	end,
	view = function(s)
		local rows: {Node} = {}
		local enabled = 0
		for _, name in s.names do
			if s.list[name] then enabled += 1 end
			table.insert(rows, repositoryRow(s, name))
		end
		if #rows == 0 then table.insert(rows, ui.text({ui.span("No repositories yet. Add one above to start watching.", "muted")})) end
		local body: {Node} = {
			ui.text({ui.span("GitHub repositories", "title"), ui.span("    " .. enabled .. " enabled · " .. (#s.names - enabled) .. " disabled", "muted")}),
			ui.text({ui.span("Notify me when a new issue is assigned to me at creation.", "muted")}),
			ui.node("row", {key = "add", gap = "sm"}, {
				ui.node("input", {key = "repo", role = "watch.input", text = s.draft, cursor = s.cursor, grow = 1, placeholder = "owner/repository or GitHub URL", aria = "GitHub repository"}),
				ui.button("Add repository", {key = "submit", variant = "primary", actions = {click = "add"}, disabled = s.problem ~= nil or s.draft == ""}),
			}),
		}
		if s.problem then
			table.insert(body, ui.text({ui.span("Cannot read repositories.json: " .. s.problem, "error")}))
		else
			if s.notice then table.insert(body, ui.text({ui.span(s.notice, "warning")})) end
			table.insert(body, ui.node("scroll", {key = "list", grow = 1, basis = 0, min = {h = 0}}, rows))
		end
		table.insert(body, ui.row({ui.button("Open repositories.json", {key = "file", variant = "quiet", title = watches.path, actions = {click = "config"}})}))
		return {main = ui.node("col", {role = "watch.root", gap = "md"}, body)}
	end,
}
return def
