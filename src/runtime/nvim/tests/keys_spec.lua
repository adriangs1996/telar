local config = vim.fs.joinpath(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)), "../config/init.lua")
local child = vim.fn.jobstart({ vim.v.progpath, "--embed", "--headless", "-i", "NONE", "-u", config }, {
  rpc = true,
  env = { XDG_CONFIG_HOME = vim.fn.tempname() },
})
assert(child > 0)

local function eval(lua)
  return vim.rpcrequest(child, "nvim_exec_lua", lua, {})
end

local function press(keys)
  vim.rpcrequest(child, "nvim_input", keys)
end

local function guide()
  return eval([[
    for _, window in ipairs(vim.api.nvim_list_wins()) do
      local config = vim.api.nvim_win_get_config(window)
      if config.relative == 'editor' then
        return { config.title[1][1], vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(window), 0, -1, false) }
      end
    end
    return false
  ]])
end

local function shows(title, line)
  assert(vim.wait(1000, function()
    local shown = guide()
    return shown and shown[1] == title and vim.tbl_contains(shown[2], line)
  end), "Expected " .. title .. " to show " .. line)
end

local function action(expected)
  assert(vim.wait(1000, function()
    return eval("return vim.g.test_action") == expected
  end), "Expected mapping to run " .. expected)
  assert(guide() == false)
end

local ok, failure = pcall(function()
  eval([[
    vim.o.timeoutlen = 30
    vim.keymap.del('n', '<leader>f')
    vim.keymap.set('n', '<leader>fb', function() vim.g.test_action = 'global' end, { desc = 'Global buffers' })
    vim.keymap.set('n', '<leader>fb', function() vim.g.test_action = 'buffers ' .. vim.v.count end,
      { buffer = 0, desc = 'Buffers' })
    vim.keymap.set('x', '<leader>ra', function() vim.g.test_action = 'visual ' .. vim.fn.mode() end,
      { buffer = 0, desc = 'Ask agent' })
    vim.keymap.set('n', '<leader>q', function() vim.g.test_action = 'short' end, { desc = 'Short action' })
    vim.keymap.set('n', '<leader>qa', '<Nop>', { desc = 'Long action' })
    vim.keymap.set('n', '<leader>zz', function() vim.g.test_action = 'last' end)
    for key in ('abcdefghijklmnopqrstuvwxy'):gmatch('.') do
      vim.keymap.set('n', '<leader>z' .. key, '<Nop>', { desc = 'More keys' })
    end
  ]])

  press("2<Space>")
  shows(" Space ", "f  …")
  press("f")
  shows(" Space f ", "b  Buffers")
  vim.wait(120, function() return false end)
  press("b")
  action("buffers 2")

  press("<Space>f")
  shows(" Space f ", "b  Buffers")
  press("<Esc>")
  assert(vim.wait(1000, function() return guide() == false end), "Escape closes the guide")

  eval("vim.g.test_action = nil")
  press("<Space>fb")
  action("buffers 0")

  press("v<Space>")
  shows(" Space ", "r  …")
  press("ra")
  action("visual v")

  press("<Esc><Space>")
  shows(" Space ", "q  Short action …")
  press("q")
  shows(" Space q ", "<Enter>  Short action")
  press("<CR>")
  action("short")

  eval("vim.o.lines = 12")
  press("<Space>z")
  shows(" Space z ", "a  More keys")
  press("<PageDown><PageDown><PageDown><PageDown>")
  shows(" Space z ", "z  ")
  press("z")
  action("last")
end)

vim.fn.jobstop(child)
assert(ok, failure)
