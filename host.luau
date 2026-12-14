--!strict
local ui = tern.ui

type Issue = {repo: string, number: number, title: string}
type State = {issues: {Issue}, revision: string}

local function url(issue: Issue): string
	return "https://github.com/" .. issue.repo .. "/issues/" .. issue.number
end

-- A window toast is ephemeral. A background block's completion is also kept
-- in Tern's Notification Center, and selecting the entry reveals this list.
local function update(s: State, cx: BlockCx)
	local batch = tern.kv.get("inbox")
	if not batch or batch.revision == s.revision then return end
	s.revision = batch.revision
	s.issues = batch.issues
	local issue = s.issues[1]
	local msg = issue.repo .. "#" .. issue.number .. " · " .. issue.title
	if #msg > 2048 then msg = msg:sub(1, (utf8.offset(msg, 0, 2045) :: number) - 1) .. "…" end
	cx:status("done", {msg = msg})
end

local def: BlockDef<State> = {
	font = "sans",
	init = function(cx, _, saved)
		local state: State = {issues = {}, revision = ""}
		if saved then state = saved end
		update(state, cx)
		return state
	end,
	save = function(s) return s end,
	title = function() return "GitHub Assignments" end,
	event = function(s, ev, cx)
		if ev.act == "refresh" then update(s, cx); return end
		if ev.act == "issue" then
			local index = tonumber(ev.value)
			if index and s.issues[index] then cx:open(url(s.issues[index])) end
		end
	end,
	key = function(s, key, cx)
		if key.name == "enter" and s.issues[1] then cx:open(url(s.issues[1])); return true end
		return false
	end,
	view = function(s)
		local rows: {Node} = {ui.rule("Assigned to you on GitHub")}
		for i, issue in s.issues do
			table.insert(rows, ui.card(issue.repo .. "#" .. issue.number, {
				ui.text(issue.title),
				ui.button("Open on GitHub", {actions = {click = "issue=" .. i}, variant = if i == 1 then "primary" else "quiet"}),
			}))
		end
		return {main = ui.col({ui.node("scroll", {key = "list"}, rows)})}
	end,
}
tern.block.define("inbox", def)
tern.block.define("repositories", require("./manager"))
