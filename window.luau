--!strict
-- Use gh's signed-in identity and direct repository reads, not eventually
-- consistent issue search. No credentials or issue bodies enter plugin storage.
local watches = require("./watches")
local selection = [[
    id
    issues(first:25, after:%s, orderBy:{field:CREATED_AT,direction:DESC}) {
      pageInfo { hasNextPage endCursor }
      nodes {
        number title state createdAt
        assignees(first:10) { nodes { login } }
        timelineItems(first:10, itemTypes:[ASSIGNED_EVENT]) {
          nodes { ... on AssignedEvent { createdAt assignee { ... on User { login } } } }
        }
      }
    }
]]

local function timestamp(s: string): number
	-- Only differences between GitHub's UTC timestamps are used.
	return os.time({year = tonumber(s:sub(1,4)) :: number, month = tonumber(s:sub(6,7)) :: number, day = tonumber(s:sub(9,10)) :: number,
		hour = tonumber(s:sub(12,13)), min = tonumber(s:sub(15,16)), sec = tonumber(s:sub(18,19))})
end

local function assignedAtCreation(issue: any, login: string): boolean
	if issue.state ~= "OPEN" then return false end
	for _, user in issue.assignees.nodes do
		if string.lower(user.login) ~= login then continue end
		for _, event in issue.timelineItems.nodes do
			if type(event.assignee) ~= "table" or type(event.assignee.login) ~= "string" or string.lower(event.assignee.login) ~= login then continue end
			-- GitHub can stamp an initial assignment one second after creation.
			local delay = timestamp(event.createdAt) - timestamp(issue.createdAt)
			return delay >= 0 and delay <= 1
		end
	end
	return false
end

local function load(): (watches.List, string)
	local raw = watches.read()
	return watches.decode(raw), raw
end

local block = "github-assignments.inbox"
local function deliver(cx: WindowCx, matches: {any})
	local old = tern.kv.get("inbox")
	local issues: {any} = {}
	local seen: {[string]: boolean} = {}
	local function add(issue: any)
		local key = issue.repo:lower() .. "#" .. issue.number
		if not seen[key] and #issues < 25 then
			table.insert(issues, {repo = issue.repo, number = issue.number, title = (string.gsub(issue.title, "%s+", " "))})
			seen[key] = true
		end
	end
	for _, issue in matches do add(issue) end
	if old then for _, issue in old.issues do add(issue) end end
	tern.kv.set("inbox", {revision = tostring(tern.now()), issues = issues})
	tern.kv.set("latest", {repo = issues[1].repo, number = issues[1].number})
	for _, pane in cx.session:panes() do
		if pane.block == block and not pane.exited then
			cx.session:event(pane.pane, {ev = "action", id = "main.list", act = "refresh"})
			return
		end
	end
	local pane = cx:new_block(block, nil, "tab", {focus = false})
	if pane then
		cx.layout:park(pane)
	else
		cx:toast("info", "GitHub · " .. issues[1].repo .. "#" .. issues[1].number, issues[1].title)
	end
end

-- Batch repositories in one GraphQL request. Only repositories with more
-- unseen issues need another page. A failed field never advances its cursor.
type Job = {repo: string, after: string?, scope: string?, previous: number?, newest: number, matches: {any}}
local function request(jobs: {Job}): {string}
	local fields = {"query { viewer { login }"}
	for i, job in jobs do
		local owner, repo = unpack(job.repo:split("/"))
		local cursor = if job.after then tern.json.encode(job.after) else "null"
		table.insert(fields, string.format('r%d: repository(owner:"%s", name:"%s") { %s }', i, owner, repo, string.format(selection, cursor)))
	end
	table.insert(fields, "}")
	return {"gh", "api", "graphql", "--hostname", "github.com", "-f", "query=" .. table.concat(fields, "\n")}
end

local busy = false
local lastRaw: string? = nil
local nextPoll = 0

local function check(manual: boolean, cx: WindowCx?, remind: boolean?)
	if busy then
		if manual and cx then cx:toast("info", "GitHub check already in progress") end
		return
	end
	local ok, list, raw = pcall(load)
	if not ok then
		if manual and cx then cx:toast("error", "Check repositories.json", tostring(list)) end
		return
	end
	local last = if remind then tern.kv.get("latest") else nil
	if remind and (not last or not list[watches.find(list, last.repo) or ""]) then
		if cx then cx:toast("info", "No recent assignment in an enabled repository") end
		return
	end
	local queue: {Job} = {}
	local health = tern.kv.get("health") or {}
	if not last then
		lastRaw, nextPoll = raw, tern.now() + 30000
		-- A paused watch starts from the current head when resumed. Keep
		-- existing inbox entries, but don't replay issues created while off.
		local changed = false
		for name in health do
			if not list[name] then
				watches.forget(name)
				health[name], changed = nil, true
			end
		end
		if changed then tern.kv.set("health", health) end
	end
	for repo, enabled in list do
		if enabled and (not last or repo:lower() == last.repo:lower()) then
			table.insert(queue, {repo = repo, newest = 0, matches = {}})
		end
	end
	if #queue == 0 then
		if manual and cx then cx:toast("info", "No enabled repositories", "Open Manage GitHub Repositories to add one.") end
		return
	end
	busy = true
	local complete: {Job} = {}
	local failures = 0
	local changed = false
	local index = 1
	local function report(repo: string, status: string)
		if health[repo] ~= status then health[repo], changed = status, true end
		if status ~= "Watching" then failures += 1 end
	end
	local function consume(job: Job, repository: any, login: string)
		local scope = "cursor." .. repository.id .. "." .. login
		if not job.scope then
			job.scope = scope
			job.previous = if last then last.number - 1 else tern.kv.get(scope)
		elseif job.scope ~= scope then report(job.repo, "Account changed"); return end
		local issues = repository.issues
		local more = job.previous ~= nil
		for _, issue in issues.nodes do
			job.newest = math.max(job.newest, issue.number)
			if not job.previous or issue.number <= job.previous then more = false; break end
			if (not last or issue.number == last.number) and assignedAtCreation(issue, login) then
				issue.repo = job.repo
				table.insert(job.matches, issue)
			end
		end
		if more and issues.pageInfo.hasNextPage then
			job.after = issues.pageInfo.endCursor
			table.insert(queue, job)
			return
		end
		table.insert(complete, job)
		report(job.repo, "Watching")
	end
	local function batch(current: WindowCx?)
		local jobs: {Job} = {}
		while index <= #queue and #jobs < 8 do
			table.insert(jobs, queue[index])
			index += 1
		end
		local function receive(r: ProcessResult, fresh: WindowCx?)
			local readable, revision = pcall(watches.read)
			if not fresh or not readable or revision ~= raw then busy = false; return end
			local decoded, result = pcall(tern.json.decode, r.stdout)
			local data = if decoded and type(result) == "table" and type(result.data) == "table" then result.data else nil
			for i, job in jobs do
				local repo = if data then data["r" .. i] else nil
				if type(repo) == "table" and type(repo.issues) == "table" and type(data.viewer) == "table" then
					consume(job, repo, string.lower(data.viewer.login))
				else
					report(job.repo, if r.timed_out then "Timed out" elseif data then "Check name or access" else "Check GitHub connection")
				end
			end
			if index <= #queue then batch(fresh); return end
			busy = false
			if changed then tern.kv.set("health", health) end
			-- A config edit can cancel a batch. Don't advance any cursor until
			-- the entire response belongs to the same watch list.
			local freshIssues: {any} = {}
			for _, job in complete do
				local cursor = tern.kv.get(job.scope :: string)
				for _, issue in job.matches do
					if last or (cursor and issue.number > cursor) then table.insert(freshIssues, issue) end
				end
			end
			if #freshIssues > 0 then
				table.sort(freshIssues, function(a, b) return a.createdAt > b.createdAt end)
				deliver(fresh, freshIssues)
			elseif manual then
				if failures > 0 then fresh:toast("error", "GitHub check failed", "Check gh auth status and repository access.")
				else fresh:toast("info", if last then "Last assignment is no longer open or assigned to you" else "No new GitHub assignments") end
			end
			if last then return end
			for _, job in complete do
				local key, scope = "scope." .. job.repo:lower(), job.scope :: string
				if tern.kv.get(key) ~= scope then tern.kv.set(key, scope) end
				local cursor = tern.kv.get(scope)
				if not cursor or job.newest > cursor then tern.kv.set(scope, job.newest) end
			end
		end
		local started = pcall(function()
			tern.process.run(request(jobs), {timeout_ms = 15000, env = {GH_PROMPT_DISABLED = "1"}}, receive)
			return true
		end)
		if not started then
			busy = false
			for _, job in queue do report(job.repo, "Install GitHub CLI") end
			if changed then tern.kv.set("health", health) end
			if manual and current then current:toast("error", "Install GitHub CLI (gh) and sign in first") end
		end
	end
	batch(cx)
end

tern.command({id = "watch", title = "Manage GitHub Repositories", icon = "settings", run = function(cx)
	for _, pane in cx.session:panes() do
		if pane.block == "github-assignments.repositories" and not pane.exited then cx.layout:focus(pane.pane); return end
	end
	cx:new_block("github-assignments.repositories", nil, "tab")
end})
tern.command({id = "check", title = "Check GitHub Assignments", run = function(cx) check(true, cx) end})
tern.command({id = "remind", title = "Remind Me About Last GitHub Assignment", run = function(cx) check(true, cx, true) end})
tern.command({id = "open", title = "Open Last GitHub Assignment", run = function(cx)
	local last = tern.kv.get("latest")
	if last and watches.valid(last.repo) then
		cx:open("https://github.com/" .. last.repo .. "/issues/" .. last.number)
	else cx:toast("info", "No new GitHub assignments yet") end
end})

local function tick(cx: WindowCx?)
	tern.timer(3000, tick)
	local ok, raw = pcall(watches.read)
	if ok and (lastRaw ~= raw or tern.now() >= nextPoll) then check(false, cx) end
end
watches.initialize()
tern.timer(0, tick)
