-- nvim --headless --clean -l src/runtime/nvim/tests/status_spec.lua
-- The editor's status line: the branch the bootstrap reads from a worktree's HEAD, and the line
-- telar's configuration draws from it, the file, its diagnostics and the cursor.
local here = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local project = vim.fs.normalize(here .. "/../../../..")
package.path = project .. "/integrations/nvim/lua/?.lua;" .. project .. "/integrations/nvim/lua/?/init.lua;" .. package.path
local checks, failures = 0, 0

local function check(condition, message)
  checks = checks + 1
  if not condition then
    failures = failures + 1
    io.stderr:write("FAIL: " .. message .. "\n")
  end
end

local function git(...)
  local result = vim.system({ "git", "-c", "user.name=telar", "-c", "user.email=telar@localhost", ... }, { env = { GIT_CONFIG_GLOBAL = "/dev/null", GIT_CONFIG_NOSYSTEM = "1" } }):wait()
  assert(result.code == 0, result.stderr)
  return vim.trim(result.stdout)
end

local root = vim.fs.normalize(vim.uv.fs_realpath(vim.fn.tempname()) or vim.fn.tempname())
vim.fn.mkdir(root .. "/repo/src", "p")
vim.fn.writefile({ "int main() {}" }, root .. "/repo/src/main.c")
git("-C", root .. "/repo", "init", "-q", "-b", "feature/status")
git("-C", root .. "/repo", "add", "-A")
git("-C", root .. "/repo", "commit", "-q", "-m", "first")
git("-C", root .. "/repo", "worktree", "add", "-q", "--detach", root .. "/detached", "HEAD")
local commit = git("-C", root .. "/repo", "rev-parse", "--short=7", "HEAD")

assert(loadfile(project .. "/src/runtime/nvim/editor/bootstrap.lua"))(0, {})

vim.cmd.edit(root .. "/repo/src/main.c")
check(vim.b.telar_branch == "feature/status", "a branch is read from HEAD, slashes and all: " .. tostring(vim.b.telar_branch))
check(vim.b.telar_worktree == "repo", "the worktree is named by its directory: " .. tostring(vim.b.telar_worktree))

-- The agents the runtime tells of, as each buffer's worktree has them: the one that needs the
-- person most first, and none that asks nothing of the person. Whatever follows them, as a
-- review's threads do, hears of every one.
local heard = nil
vim.api.nvim_create_autocmd("User", {
  pattern = "TelarAgents",
  callback = function(event)
    heard = event.data
  end,
})
_G.__telar_agents(vim.json.encode({
  { pane = 1, provider = "claude", status = "working", directory = root .. "/repo/src" },
  { pane = 2, provider = "codex", status = "blocked", directory = root .. "/repo" },
  { pane = 3, provider = "pi", status = "ready", directory = root .. "/repo" },
  { pane = 4, provider = "claude", status = "done", directory = root .. "/detached" },
}))
check(heard and #heard == 4 and heard[3].provider == "pi", "User TelarAgents hands over every agent: " .. vim.inspect(heard))
local here = vim.b.telar_agents or {}
check(#here == 2 and here[1].pane == 2 and here[1].status == "blocked" and here[2].pane == 1, "the worktree's agents, the blocked one first: " .. vim.inspect(here))

vim.cmd.edit(root .. "/detached/src/main.c")
check(vim.b.telar_branch == commit, "a detached worktree is at its commit: " .. tostring(vim.b.telar_branch))
check(vim.b.telar_worktree == "detached" and #(vim.b.telar_agents or {}) == 1 and vim.b.telar_agents[1].pane == 4, "another worktree has its own agents: " .. vim.inspect(vim.b.telar_agents))
vim.cmd.enew()
vim.cmd.cd(root .. "/repo")
vim.api.nvim_exec_autocmds("FocusGained", {})
check(vim.b.telar_branch == "feature/status", "a buffer without a name is in the editor's directory: " .. tostring(vim.b.telar_branch))
vim.cmd.cd(root)
vim.cmd.edit(root .. "/loose.txt")
check(vim.b.telar_branch == nil and vim.b.telar_worktree == nil and vim.b.telar_agents == nil, "a file outside a repository has no branch, worktree or agents")

-- The line, in a Neovim on telar's configuration alone.
local child = vim.fn.jobstart({ vim.v.progpath, "--embed", "--headless", "-i", "NONE", "-u", project .. "/src/runtime/nvim/config/init.lua" }, {
  rpc = true,
  cwd = root .. "/repo",
  env = { XDG_CONFIG_HOME = vim.fn.tempname() },
})
assert(child > 0)

local function line(setup, columns)
  return vim.rpcrequest(child, "nvim_exec_lua", setup .. ([[
    vim.o.columns = %d
    local drawn = vim.api.nvim_eval_statusline(vim.o.statusline, { highlights = true })
    local groups = {}
    for _, highlight in ipairs(drawn.highlights) do
      groups[#groups + 1] = highlight.group
    end
    return { drawn.str, groups }
  ]]):format(columns or 200), {})
end

local drawn = line([[
  vim.cmd.edit("src/main.c")
  vim.b.telar_worktree = "repo"
  vim.b.telar_branch = "feature/status"
  vim.b.telar_agents = { { pane = 2, provider = "codex", status = "blocked" }, { pane = 1, provider = "claude", status = "working" } }
  vim.bo.modified = true
  local namespace = vim.api.nvim_create_namespace("status_spec")
  vim.diagnostic.set(namespace, 0, {
    { lnum = 0, col = 0, message = "e", severity = vim.diagnostic.severity.ERROR },
    { lnum = 0, col = 1, message = "w", severity = vim.diagnostic.severity.WARN },
    { lnum = 0, col = 2, message = "w", severity = vim.diagnostic.severity.WARN },
  })
]])
local text, groups = drawn[1], table.concat(drawn[2], ",")
check(text:match("^ NORMAL  ") ~= nil, "the line opens with the mode: " .. text)
check(text:find("\u{f0645} repo  \u{e0a0} feature/status  main.c", 1, true) ~= nil, "the worktree, the branch and the file's name: " .. text)
check(text:find("\u{f27a} codex needs input %+1  \u{f057} 1 \u{f071} 2  1:1 $") ~= nil, "the agent that needs the person, the others counted, the problems and the cursor: " .. text)
check(groups:find("TelarStatusDim,StatusLine,DiagnosticWarn,StatusLine,DiagnosticWarn", 1, true) ~= nil, "the branch is dimmed, a changed name and a blocked agent warn: " .. groups)

text = line([[
  vim.cmd.normal({ "v", bang = true })
]], 40)[1]
vim.rpcrequest(child, "nvim_input", "<Esc>")
check(text:match("^ V  \u{f0645}  main.c") ~= nil and text:find("feature/status", 1, true) == nil and text:find(" \u{f27a} +1  ", 1, true) ~= nil, "a narrow line keeps the mode's letter, the icons, the file and the cursor: " .. text)

text = line([[
  vim.cmd.edit(vim.fn.fnameescape("src/100%.c"))
  vim.b.telar_branch, vim.b.telar_worktree, vim.b.telar_agents = nil, nil, nil
  vim.diagnostic.reset()
]])[1]
check(text:find(" NORMAL  100%.c", 1, true) ~= nil, "a % in a name is shown, and no branch without one: " .. text)
check(text:find("\u{f057}", 1, true) == nil, "a buffer without diagnostics counts none: " .. text)

-- The request of a review the person waits on most: the agent at work and for how long, one
-- waiting for them, or one done with hunks to review.
local function review_line(work)
  return line(([[
    vim.cmd("edit! src/main.c")
    vim.b.telar_review = { hunk = 1, hunks = 5, viewed = 0, pending = 0, folds = 0, folds_closed = 0, work = %s }
  ]]):format(work))[1]
end

text = review_line([[{ kind = "working", provider = "claude", purpose = "fix", since = vim.uv.now() - 72000, others = 1 }]])
check(text:find("● claude · fix · 1:12 +1  \u{f06e} hunk 1 of 5", 1, true) ~= nil, "an agent at work, for what and for how long, before the hunk: " .. text)
text = review_line([[{ kind = "waiting", provider = "codex", purpose = "ask", blocked = "permission", others = 0 }]])
check(text:find("▲ codex waits for your permission  ", 1, true) ~= nil, "an agent waiting for the person: " .. text)
text = review_line([[{ kind = "changed", provider = "claude", purpose = "fix", changed = 2, others = 0 }]])
check(text:find("✓ claude finished · 2 hunks to review  ", 1, true) ~= nil, "a turn done, with its hunks to review: " .. text)

vim.fn.jobstop(child)
vim.fn.delete(root, "rf")
io.stdout:write(("%d checks, %d failures\n"):format(checks, failures))
os.exit(failures == 0 and 0 or 1)
