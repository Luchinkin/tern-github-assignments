--!strict
local M = {}
M.path = tern.plugin.data .. "/repositories.json"
export type List = {[string]: boolean}

function M.valid(name: string): boolean
	local owner, repo = name:match("^([%w%-]+)/([%w_.%-]+)$")
	return owner ~= nil and repo ~= nil and #owner <= 39 and #repo <= 100 and repo ~= "." and repo ~= ".."
end

function M.parse(input: string): string?
	local name = input:match("^%s*(.-)%s*$") or ""
	name = name:gsub("^https?://github%.com/", ""):gsub("/+$", "")
	return if M.valid(name) then name else nil
end

function M.find(list: List, name: string): string?
	local key = name:lower()
	for repo in list do if repo:lower() == key then return repo end end
	return nil
end

function M.decode(raw: string): List
	if not raw:match("^%s*{") then error("Expected a JSON object mapping owner/repo to true or false", 0) end
	local list = tern.json.decode(raw)
	local seen: {[string]: boolean} = {}
	for repo, enabled in list do
		if not M.valid(repo) or type(enabled) ~= "boolean" then error("Expected owner/repo and true or false: " .. repo, 0) end
		if seen[repo:lower()] then error("Duplicate repository: " .. repo, 0) end
		seen[repo:lower()] = true
	end
	return list
end

function M.read(): string
	return tern.fs.read(M.path, 128 * 1024)
end

function M.initialize()
	local legacy = tern.kv.get("repository")
	if not tern.fs.exists(M.path) then
		local list: List = {}
		if legacy and legacy ~= "" then list[legacy] = true end
		tern.fs.write(M.path, tern.json.encode(list, true) .. "\n")
	end
	if legacy ~= nil then
		M.decode(M.read())
		tern.kv.set("repository", nil)
	end
end

function M.forget(name: string)
	local key = "scope." .. name:lower()
	local scope = tern.kv.get(key)
	if scope then
		tern.kv.set(scope, nil)
		tern.kv.set(key, nil)
	end
end

-- Use the displayed revision as a precondition: don't replace an agent's edit
-- with the pane's earlier list, even if its background refresh hasn't fired.
function M.change(raw: string, action: string, name: string)
	local list = M.decode(raw)
	if action == "add" then
		local repo = M.parse(name)
		if not repo then error("Enter owner/repository or a GitHub repository URL.", 0) end
		local existing = M.find(list, repo)
		if existing then error(existing .. (if list[existing] then " is already watched." else " is disabled. Choose Enable to resume."), 0) end
		list[repo] = true
	elseif list[name] == nil then error("Repository no longer listed.", 0)
	elseif action == "delete" then list[name] = nil
	elseif action == "disable" then list[name] = false
	elseif action == "enable" then list[name] = true
	else error("Unknown repository action", 0) end
	local text = tern.json.encode(list, true) .. "\n"
	if #text > 128 * 1024 then error("Repository list is too large.", 0) end
	if M.read() ~= raw then error("The file changed. Review the updated list and try again.", 0) end
	tern.fs.write(M.path, text)
	if action == "disable" or action == "delete" then M.forget(name) end
	return true
end

return M
