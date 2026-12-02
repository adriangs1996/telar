-- nvim --headless --clean -l src/runtime/nvim/tests/review/trust_spec.lua
-- A pull request's worktree, marked untrusted as the review makes it: the editor's bootstrap
-- starts no language server for its files, whatever the configuration asks, until `:Telar trust`.
local here = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local bootstrap = vim.fs.normalize(here .. "/../../editor/bootstrap.lua")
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
git("-C", root .. "/repo", "init", "-q", "-b", "main")
git("-C", root .. "/repo", "add", "-A")
git("-C", root .. "/repo", "commit", "-q", "-m", "first")
git("-C", root .. "/repo", "worktree", "add", "-q", "--detach", root .. "/repo-worktrees/pr-7", "main")
local directory = git("-C", root .. "/repo-worktrees/pr-7", "rev-parse", "--absolute-git-dir")
vim.fn.writefile({}, directory .. "/telar-untrusted")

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

vim.cmd.edit(root .. "/repo-worktrees/pr-7/main.c")
check(vim.bo.filetype == "c", "the file has its type")
check(started == 0 and #vim.lsp.get_clients() == 0, "no language server starts in an untrusted worktree")

vim.cmd.edit(root .. "/repo/main.c")
check(started == 1, "the repository itself is trusted")

vim.cmd.edit(root .. "/repo-worktrees/pr-7/main.c")
vim.cmd("Telar trust")
check(vim.uv.fs_stat(directory .. "/telar-trusted") ~= nil and vim.uv.fs_stat(directory .. "/telar-untrusted") == nil, "trusting renames the marker")
check(started == 2, "after trust, what the configuration starts starts")

vim.fn.delete(root, "rf")
if failures > 0 then
  io.stderr:write(("%d of %d checks failed\n"):format(failures, checks))
  os.exit(1)
end

print(("ok %d checks"):format(checks))
