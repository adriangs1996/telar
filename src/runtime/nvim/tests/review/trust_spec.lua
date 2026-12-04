-- nvim --headless --clean -l src/runtime/nvim/tests/review/trust_spec.lua
-- A pull request's worktree, marked untrusted as the review makes it: the editor's bootstrap
-- starts no language server for its files and reads no exrc of it, whatever the configuration
-- asks, until `:Telar trust`.
local here = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local bootstrap = vim.fs.normalize(here .. "/../../editor/bootstrap.lua")
local project = vim.fs.normalize(here .. "/../../../../..")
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
vim.fn.mkdir(root .. "/repo", "p")
vim.fn.writefile({ "int main() {}" }, root .. "/repo/main.c")
vim.fn.mkdir(root .. "/repo/.claude", "p")
vim.fn.writefile({ "{}" }, root .. "/repo/.claude/settings.json")
git("-C", root .. "/repo", "init", "-q", "-b", "main")
git("-C", root .. "/repo", "add", "-A")
git("-C", root .. "/repo", "commit", "-q", "-m", "first")
git("-C", root .. "/repo", "worktree", "add", "-q", "--detach", root .. "/repo-worktrees/pr-7", "main")
local directory = git("-C", root .. "/repo-worktrees/pr-7", "rev-parse", "--absolute-git-dir")
-- As the review leaves it: the agent's settings skip-worktree and off disk, listed in the marker.
git("-C", root .. "/repo-worktrees/pr-7", "update-index", "--skip-worktree", "--", ".claude/settings.json")
os.remove(root .. "/repo-worktrees/pr-7/.claude/settings.json")
local marker_file = assert(io.open(directory .. "/telar-untrusted", "wb"))
marker_file:write(".claude/settings.json\0")
marker_file:close()

assert(loadfile(bootstrap))(0, {})

-- A configuration that starts a server for every C file, as the user's layer would.
local started = 0
local function server()
  return {
    request = function(method, _, callback)
      if method == "initialize" then
        callback(nil, { capabilities = {} })
      end
      return true, 1
    end,
    notify = function()
      return true
    end,
    is_closing = function()
      return false
    end,
    terminate = function() end,
  }
end

vim.api.nvim_create_autocmd("FileType", {
  pattern = "c",
  callback = function(event)
    if vim.lsp.start({ name = "fake", cmd = server, root_dir = root }, { bufnr = event.buf }) then
      started = started + 1
    end
  end,
})

-- The pull request carries an exrc the user once allowed: Neovim started in the worktree with
-- 'exrc' on runs it only once the worktree is trusted.
local worktree = root .. "/repo-worktrees/pr-7"
local marker = root .. "/exrc-ran"
local environment = { XDG_STATE_HOME = root .. "/state", XDG_CONFIG_HOME = root .. "/config" }
vim.fn.writefile({ ("vim.fn.writefile({}, %q)"):format(marker) }, worktree .. "/.nvim.lua")
-- Neovim reads exrc only after an init.lua of the configuration directory, not one `-u` names.
vim.fn.mkdir(root .. "/config/nvim", "p")
vim.fn.writefile({ "vim.o.exrc = true" }, root .. "/config/nvim/init.lua")
local function editor(...)
  return vim.system({ vim.v.progpath, "--headless", "-i", "NONE", ... }, { cwd = worktree, env = environment }):wait()
end

-- Allowed from an editor that reads no exrc, so it is not asked about the file first.
vim.fn.mkdir(root .. "/state/nvim", "p")
editor("-u", "NONE", "+lua vim.secure.trust({ action = 'allow', path = '.nvim.lua' })", "+qa")
assert(vim.uv.fs_stat(root .. "/state/nvim/trust"), "the exrc is allowed")
local started_in = function()
  vim.fn.delete(marker)
  local result = editor("--cmd", ("lua assert(loadfile(%q))(0, {})"):format(bootstrap), "+qa")
  assert(result.code == 0, result.stderr)
  return vim.uv.fs_stat(marker) ~= nil
end

check(not started_in(), "an untrusted worktree's exrc is not read")

vim.cmd.edit(worktree .. "/main.c")
check(vim.bo.filetype == "c", "the file has its type")
check(started == 0 and #vim.lsp.get_clients() == 0, "no language server starts in an untrusted worktree")

vim.cmd.edit(root .. "/repo/main.c")
check(started == 1, "the repository itself is trusted")

vim.cmd.edit(root .. "/repo-worktrees/pr-7/main.c")
local head = git("-C", worktree, "rev-parse", "HEAD")
_G.__telar_review(vim.json.encode({ kind = "open", key = "pr", label = "pr:7", root = worktree, readonly = true, path = "main.c" }))
_G.__telar_review(vim.json.encode({ kind = "file", key = "pr", path = "main.c", head = head }))
check(vim.bo.filetype == "c" and not vim.bo.modifiable and started == 1, "a PR snapshot has a filetype and no language server")
vim.cmd("Telar trust")
check(vim.uv.fs_stat(directory .. "/telar-trusted") ~= nil and vim.uv.fs_stat(directory .. "/telar-untrusted") == nil, "trusting renames the marker")
check(started == 2, "after trust, what the configuration starts starts")
check(not vim.bo.modifiable, "trusting preserves the read-only snapshot")
check(started_in(), "after trust, its exrc is read as the configuration asks")
check(vim.fn.readfile(worktree .. "/.claude/settings.json")[1] == "{}", "trust checks out what was kept off disk")
check(git("-C", worktree, "ls-files", "-v", "--", ".claude/settings.json") == "H .claude/settings.json", "and git tracks it again")

vim.fn.delete(root, "rf")
if failures > 0 then
  io.stderr:write(("%d of %d checks failed\n"):format(failures, checks))
  os.exit(1)
end

print(("ok %d checks"):format(checks))
