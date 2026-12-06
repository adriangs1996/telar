-- nvim --headless --clean -l src/runtime/nvim/tests/open_spec.lua
-- Where the runtime's open script shows a file: never in a window of a special buffer.
local here = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local open = assert(loadfile(vim.fs.normalize(here .. "/../editor/open.lua")))
local checks, failures = 0, 0

local function check(condition, message)
  checks = checks + 1
  if not condition then
    failures = failures + 1
    io.stderr:write("FAIL: " .. message .. "\n")
  end
end

local root = vim.fn.tempname()
vim.fn.mkdir(root, "p")
root = vim.fs.normalize(vim.uv.fs_realpath(root))
for _, file in ipairs({ "a.txt", "b.txt", "c.txt", "d.txt" }) do
  vim.fn.writefile({ "one", "two" }, root .. "/" .. file)
end

local function shown()
  return vim.fs.basename(vim.api.nvim_buf_get_name(0))
end

-- From the quickfix list, the file goes to the window last used for a file, which the list keeps.
vim.cmd.edit(root .. "/a.txt")
local editing = vim.api.nvim_get_current_win()
vim.fn.setqflist({ { filename = root .. "/a.txt", lnum = 1 } })
vim.cmd("copen")
local list = vim.api.nvim_get_current_win()
open(root .. "/b.txt", 2, 1, 0)
check(vim.api.nvim_get_current_win() == editing and shown() == "b.txt", "the file is shown where files are, not in the list")
check(vim.bo[vim.api.nvim_win_get_buf(list)].buftype == "quickfix", "the list stays")
check(vim.api.nvim_win_get_cursor(0)[1] == 2, "at the line asked")

-- A split from the list splits the window of files, not the list.
vim.api.nvim_set_current_win(list)
open(root .. "/c.txt", 0, 0, 2)
check(shown() == "c.txt" and vim.fn.winwidth(0) < vim.o.columns and vim.bo[vim.api.nvim_win_get_buf(list)].buftype == "quickfix", "the split is beside the file")

-- A tab page with only help opens the file in a split of its own.
vim.cmd("tabnew")
vim.bo.buftype = "nofile"
local help = vim.api.nvim_get_current_win()
open(root .. "/d.txt", 0, 0, 0)
check(shown() == "d.txt" and vim.api.nvim_get_current_win() ~= help and vim.api.nvim_win_is_valid(help), "a special window alone is split")

-- In place, a window that already shows the file takes the focus.
vim.cmd("tabonly")
vim.cmd("only")
vim.cmd.edit(root .. "/a.txt")
local first = vim.api.nvim_get_current_win()
vim.cmd.vsplit(root .. "/b.txt")
open(root .. "/a.txt", 0, 0, 0)
check(vim.api.nvim_get_current_win() == first and #vim.api.nvim_tabpage_list_wins(0) == 2, "the window that shows it is chosen")

vim.fn.delete(root, "rf")
io.stdout:write(("%d checks, %d failures\n"):format(checks, failures))
os.exit(failures == 0 and 0 or 1)
