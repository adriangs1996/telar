-- Shows a file where it is asked to, then moves the cursor; the runtime sends it whole with each
-- file it opens, so it works before the bootstrap ran. In place, a window of the tab page that
-- already shows the file takes the focus. A float is not such a window: the picker's preview
-- shows the file too, and is gone as soon as the file is chosen, which `:drop` would move to.
-- Nor is a window of a special buffer, a quickfix list, help or a review: the file goes to the
-- window last used for a file, and only when the tab page has none to a split of its own.
local path, line, column, where = ...
local name = vim.fn.fnameescape(path)

local function plain(window)
  return vim.api.nvim_win_is_valid(window)
    and vim.api.nvim_win_get_config(window).relative == ""
    and vim.bo[vim.api.nvim_win_get_buf(window)].buftype == ""
end

local function plain_window()
  local last = vim.fn.win_getid(vim.fn.winnr("#"))
  if last ~= 0 and plain(last) then
    return last
  end

  for _, window in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if plain(window) then
      return window
    end
  end
end

if where ~= 3 and not plain(vim.api.nvim_get_current_win()) then
  local window = plain_window()
  if window then
    vim.api.nvim_set_current_win(window)
  elseif where == 0 then
    where = 1
  end
end

if where == 1 then
  vim.cmd.split(name)
elseif where == 2 then
  vim.cmd.vsplit(name)
elseif where == 3 then
  vim.cmd.tabedit(name)
else
  local buffer = vim.fn.bufadd(path)
  local showing = nil
  for _, window in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_buf(window) == buffer and vim.api.nvim_win_get_config(window).relative == "" then
      showing = window
      break
    end
  end

  if showing then
    vim.api.nvim_set_current_win(showing)
  else
    vim.cmd.edit(name)
  end
end

if line > 0 then
  pcall(vim.api.nvim_win_set_cursor, 0, { line, math.max(column - 1, 0) })
end
