-- What the runtime runs in a Neovim it embeds, before Neovim reads the user's configuration.
-- It is telar's side of the conversation inside Neovim: every `telar_*` notification the
-- runtime accepts is sent from here, and every `__telar_*` function is one the runtime calls.
local channel, modules = ...

-- telar's own modules, as this runtime has them: nothing is installed on the host.
for name, source in pairs(modules) do
  package.preload[name] = function()
    return assert(loadstring(source, "=" .. name))()
  end
end

-- Plugins that cannot work in telar's window, by the module they are required by: each draws
-- what the window already draws natively. A configuration that loads one, as LazyVim does
-- noice.nvim, gets an inert module in its place, which takes any call and does nothing, and the
-- person is told once. package.preload is where require looks first, before the loaders
-- lazy.nvim and vim.loader put ahead of the runtimepath's.
local incompatible = {
  noice = { plugin = "noice.nvim", reason = "telar draws the command line, the messages and the completion menu itself" },
}

local inert
inert = setmetatable({}, {
  __index = function()
    return inert
  end,
  __call = function() end,
})

local told = {}
setmetatable(package.preload, {
  __index = function(_, name)
    local known = incompatible[name:match("^[^.]+")]
    if not known then
      return nil
    end

    return function()
      if not told[known.plugin] then
        told[known.plugin] = true
        vim.schedule(function()
          vim.notify(known.plugin .. " is off in telar: " .. known.reason .. ".", vim.log.levels.WARN)
        end)
      end

      return inert
    end
  end,
})

-- vim.ui.select and vim.ui.input ask the runtime, which shows them natively, and nothing loaded
-- later can put its own in their place, nor in the place of vim.ui.open below. The answer comes
-- back through __telar_prompt_answer.
local pending, last = {}, 0
local function ask(kind, title, initial, choices, done, origin)
  last = last + 1
  pending[last] = done
  vim.rpcnotify(channel, "telar_prompt", last, kind, tostring(title or ""), tostring(initial or ""), choices, tostring(origin or ""))
end

-- Who asks, as the selector shows it beside its title: the language server whose code actions
-- these are, or the kind the caller gives.
local function origin(items, opts)
  local first = type(items[1]) == "table" and items[1] or {}
  local context = type(first.ctx) == "table" and first.ctx or {}
  if opts.kind == "codeaction" and context.client_id then
    local client = vim.lsp.get_client_by_id(context.client_id)
    if client then
      return client.name
    end
  end

  return type(opts.kind) == "string" and opts.kind or ""
end

local function select(items, opts, on_choice)
  opts = opts or {}
  local format = opts.format_item or tostring
  local choices = {}
  for index, item in ipairs(items) do
    choices[index] = tostring(format(item))
  end

  ask("select", opts.prompt, "", choices, function(accepted, index)
    if accepted and items[index] ~= nil then
      on_choice(items[index], index)
    else
      on_choice(nil, nil)
    end
  end, origin(items, opts))
end

local function input(opts, on_confirm)
  opts = opts or {}
  ask("input", opts.prompt, opts.default, {}, function(accepted, _, text)
    on_confirm(accepted and text or nil)
  end)
end

function _G.__telar_prompt_answer(id, accepted, index, text)
  local done = pending[id]
  pending[id] = nil
  if done then
    vim.schedule(function()
      done(accepted, index, text)
    end)
  end
end

local ui = vim.ui

-- A link of the web or of mail opens where the person is, which is not always where this
-- Neovim runs: `gx` and anything else that calls vim.ui.open reach the runtime. A file is of
-- this host, and opens here as it always did.
local function open(target, ...)
  if type(target) == "string" and (target:match("^https?://") or target:match("^mailto:")) then
    vim.rpcnotify(channel, "telar_open", target)
    return nil, nil
  end

  return ui.open(target, ...)
end

local own = { select = select, input = input, open = open }
local guarded = setmetatable({}, {
  __index = function(_, key)
    return own[key] or ui[key]
  end,
  __newindex = function(_, key, value)
    if own[key] == nil then
      ui[key] = value
    end
  end,
})
package.loaded["vim.ui"] = guarded
vim.ui = guarded

local group = vim.api.nvim_create_augroup("TelarEmbed", { clear = true })

-- The window's theme is the colorscheme. A colorscheme the configuration or a plugin sets
-- afterwards is replaced by it again.
local theme, applying = nil, false
local function paint()
  if theme == nil or applying then
    return
  end

  applying = true
  pcall(function()
    require("telar.theme").apply(theme, vim.g.telar_tint)
  end)
  applying = false
end

function _G.__telar_theme(colors)
  theme = colors
  paint()
end

vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = paint })

-- The registers + and * are the clipboard of whoever is typing, wherever this Neovim runs. What
-- is yanked goes to the runtime; what is put is read from the window's clipboard, as the
-- runtime's clipboard_read policy lets it, and is the last text yanked here when it may not.
-- A paste of the window's own clipboard arrives as nvim_paste.
if vim.g.clipboard == nil then
  local kept = { {}, "v" }
  local function copy(lines, regtype)
    kept = { lines, regtype }
    vim.rpcnotify(channel, "telar_clipboard", table.concat(lines, "\n"))
  end

  -- The runtime's answer to a read: an OSC 52 reply, empty when the clipboard was not read.
  -- It always answers within its own 30 seconds, which the wait outlasts.
  local answer = nil
  function _G.__telar_clipboard(reply)
    answer = reply
  end

  local function paste()
    answer = nil
    vim.rpcnotify(channel, "telar_clipboard_read")
    vim.wait(35000, function()
      return answer ~= nil
    end, 10)

    local encoded = answer and answer:match("^\27%]52;%a;([%w+/=]+)\27\\$")
    answer = nil
    local ok, text = pcall(vim.base64.decode, encoded or "")
    if not ok or text == "" then
      return kept
    end

    -- What was yanked here keeps its kind, a block's included; Neovim tells the rest by their
    -- last line.
    if text == table.concat(kept[1], "\n") then
      return kept
    end

    return vim.split(text, "\n", { plain = true })
  end

  vim.g.clipboard = {
    name = "telar",
    copy = { ["+"] = copy, ["*"] = copy },
    paste = { ["+"] = paste, ["*"] = paste },
    cache_enabled = 0,
  }
end

-- The directory of the current window, which `:lcd` and `:tcd` change without telling the UI.
local directory = nil
local function report()
  local current = vim.fn.getcwd()
  if current ~= directory then
    directory = current
    vim.rpcnotify(channel, "telar_directory", current)
  end
end

vim.api.nvim_create_autocmd({ "DirChanged", "WinEnter", "TabEnter", "VimEnter" }, { group = group, callback = report })

-- Command and a click follows the link under the pointer, as it does in a terminal of telar.
vim.keymap.set("n", "<D-LeftMouse>", "<LeftMouse>gx", { remap = true, silent = true, desc = "Open the link under the pointer" })

-- What Neovim's own tab line does not say of a tab page, by the buffer of its window in use,
-- nor of a listed buffer: whether it has changes not written, and how many warnings and
-- errors its diagnostics have. Each list is told when it changes, and holds no more than the
-- runtime takes.
local most_marks = 128
local marked = {}
local function tell_marks(method, entries)
  local marks, key = {}, {}
  for _, entry in ipairs(entries) do
    local modified = vim.bo[entry[2]].modified
    local diagnostics = #vim.diagnostic.get(entry[2], { severity = { min = vim.diagnostic.severity.WARN } })
    if (modified or diagnostics > 0) and #marks < most_marks then
      marks[#marks + 1] = { entry[1], modified, diagnostics }
      key[#key + 1] = entry[1] .. (modified and "+" or "-") .. diagnostics
    end
  end

  local now = table.concat(key, ",")
  if now ~= marked[method] then
    marked[method] = now
    vim.rpcnotify(channel, method, marks)
  end
end

local function tell_tabs()
  local pages, buffers = {}, {}
  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    local found, window = pcall(vim.api.nvim_tabpage_get_win, tab)
    if found then
      pages[#pages + 1] = { tab, vim.api.nvim_win_get_buf(window) }
    end
  end

  for _, buffer in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[buffer].buflisted then
      buffers[#buffers + 1] = { buffer, buffer }
    end
  end

  tell_marks("telar_tabs", pages)
  tell_marks("telar_buffer_marks", buffers)
end

-- The files the listed buffers show, for what lists files beside the editor: each by its
-- absolute path, with whether its buffer has changes not written and whether it is the one
-- being edited. Told when the list changes, and no more of it than the runtime takes.
local most_files, most_file_bytes = 64, 32768
local filed = nil
local function tell_files()
  local files, key, bytes = {}, {}, 0
  local edited = vim.api.nvim_get_current_buf()
  for _, buffer in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(buffer)
    if vim.bo[buffer].buflisted and vim.bo[buffer].buftype == "" and name:sub(1, 1) == "/" and #files < most_files and bytes + #name <= most_file_bytes then
      local modified = vim.bo[buffer].modified
      files[#files + 1] = { name, modified, buffer == edited }
      key[#key + 1] = name .. (modified and "+" or "-") .. (buffer == edited and "*" or "")
      bytes = bytes + #name
    end
  end

  local now = table.concat(key, "\n")
  if now ~= filed then
    filed = now
    vim.rpcnotify(channel, "telar_files", files)
  end
end

local reporting_files = false
vim.api.nvim_create_autocmd({ "BufModifiedSet", "BufEnter", "BufWritePost", "WinEnter", "TabEnter", "TabClosed", "DiagnosticChanged", "BufAdd", "BufDelete", "BufWipeout", "BufFilePost", "VimEnter" }, {
  group = group,
  callback = function()
    if reporting_files then
      return
    end

    reporting_files = true
    vim.schedule(function()
      reporting_files = false
      tell_tabs()
      tell_files()
    end)
  end,
})

-- The files written, for what lists files beside the editor to read their directories again:
-- told once the writes of a command are done, `:wa`'s together. No path says more were written
-- than a message holds.
local written, written_bytes = {}, 0
vim.api.nvim_create_autocmd("BufWritePost", {
  group = group,
  callback = function(event)
    -- The file written, which `:w NAME` makes another than the buffer's.
    local name = vim.fn.fnamemodify(event.match, ":p")
    if name:sub(1, 1) ~= "/" or written[name] then
      return
    end

    if next(written) == nil then
      vim.schedule(function()
        local paths = vim.tbl_keys(written)
        local fits = #paths <= most_files and written_bytes <= most_file_bytes
        written, written_bytes = {}, 0
        vim.rpcnotify(channel, "telar_written", fits and paths or {})
      end)
    end

    written[name] = true
    written_bytes = written_bytes + #name
  end,
})

-- A file the explorer moved, or a directory with what is below it: the buffer that shows it
-- shows it under its new name, with its changes and its undo, and nothing is written for it.
-- One without changes reads the file again where it is now, so Neovim knows it as written; one
-- with changes keeps them, and its first `:w` there asks for `!`, as after `:file`.
local function rename(buffer, name, moved)
  local renamed, problem = pcall(vim.api.nvim_buf_set_name, buffer, moved)
  if not renamed then
    vim.notify(("Telar: %s moved to %s, but its buffer keeps the old name: %s"):format(name, moved, problem), vim.log.levels.WARN)
    return
  end

  -- Neovim keeps the old name in a buffer of its own, for the alternate file. The file is not
  -- there any more, and that buffer would be in the way of the name when the move is undone.
  for _, other in ipairs(vim.api.nvim_list_bufs()) do
    if other ~= buffer and vim.api.nvim_buf_get_name(other) == name and not vim.api.nvim_buf_is_loaded(other) then
      pcall(vim.api.nvim_buf_delete, other, { force = true })
    end
  end

  if not vim.bo[buffer].modified and vim.api.nvim_buf_is_loaded(buffer) then
    vim.api.nvim_buf_call(buffer, function()
      local view = vim.fn.winsaveview()
      pcall(vim.cmd, "silent! keepalt edit")
      vim.fn.winrestview(view)
    end)
  end
end

-- Neovim names a buffer by the real path of its directory, and the explorer may have reached
-- the file through a symbolic link: the path as Neovim would name it.
local function named(path)
  local head, tail = path:match("^(.*)/([^/]*)$")
  local real = head and vim.uv.fs_realpath(head == "" and "/" or head)
  if not real then
    return path
  end

  return (real == "/" and "" or real) .. "/" .. tail
end

local function within(name, path)
  return name == path or name:sub(1, #path + 1) == path .. "/"
end

-- Whether `client` asked to hear of `kind` ("willRename" or "didRename") for `path`, by the
-- filters of its fileOperations.
local function hears(client, kind, path)
  local operation = vim.tbl_get(client.server_capabilities or {}, "workspace", "fileOperations", kind)
  local stat = operation and vim.uv.fs_stat(path)
  local folder = stat and stat.type == "directory"
  for _, filter in ipairs(operation and operation.filters or {}) do
    local pattern = filter.pattern or {}
    local ignore = pattern.options and pattern.options.ignoreCase
    local kind_matches = pattern.matches == nil or (pattern.matches == "folder") == folder
    local ok, glob = pcall(vim.glob.to_lpeg, ignore and pattern.glob:lower() or pattern.glob)
    if (filter.scheme == nil or filter.scheme == "file") and kind_matches and ok and glob:match(ignore and path:lower() or path) then
      return true
    end
  end

  return false
end

-- How long the language servers are waited for, all together: the runtime makes the moves
-- without them past three seconds.
local will_move_patience = 2000

-- The explorer is about to move `moves`, each `{ from, to }`: the language servers that asked
-- to hear of it update what names those files, as their own rename would. A file the edit
-- changed is written when nothing was left unwritten in it, unless it is one that moves: the
-- explorer moves only the file it saw, and its buffer follows it with the changes.
function _G.__telar_will_move(moves)
  local deadline = vim.uv.now() + will_move_patience
  local before = {}
  for _, buffer in ipairs(vim.api.nvim_list_bufs()) do
    before[buffer] = { loaded = vim.api.nvim_buf_is_loaded(buffer), modified = vim.bo[buffer].modified }
  end

  for _, client in ipairs(vim.lsp.get_clients()) do
    local files = {}
    for _, move in ipairs(moves) do
      local from = named(move[1])
      if hears(client, "willRename", from) then
        table.insert(files, { oldUri = vim.uri_from_fname(from), newUri = vim.uri_from_fname(named(move[2])) })
      end
    end

    local left = deadline - vim.uv.now()
    if #files > 0 and left > 0 then
      local ok, answer = pcall(client.request_sync, client, "workspace/willRenameFiles", { files = files }, left)
      if ok and answer and answer.result then
        pcall(vim.lsp.util.apply_workspace_edit, answer.result, client.offset_encoding)
      end
    end
  end

  for _, buffer in ipairs(vim.api.nvim_list_bufs()) do
    local was = before[buffer]
    local name = vim.api.nvim_buf_get_name(buffer)
    local moving = vim.iter(moves):any(function(move)
      return within(name, named(move[1]))
    end)

    if vim.bo[buffer].modified and vim.bo[buffer].buftype == "" and not moving and not (was and was.modified) then
      vim.api.nvim_buf_call(buffer, function()
        pcall(vim.cmd, "silent update")
      end)

      -- A file the edit opened goes back to how it was: not loaded, or not there at all.
      if not vim.bo[buffer].modified and not (was and was.loaded) then
        pcall(vim.api.nvim_buf_delete, buffer, { unload = was ~= nil })
      end
    end
  end
end

function _G.__telar_moved(from, to)
  from = named(from)
  -- A file deleted: the buffer without changes goes with it, and one with changes stays, for
  -- `:w` to write the file again.
  if to == "" then
    for _, buffer in ipairs(vim.api.nvim_list_bufs()) do
      if vim.bo[buffer].buftype == "" and not vim.bo[buffer].modified and within(vim.api.nvim_buf_get_name(buffer), from) then
        pcall(vim.api.nvim_buf_delete, buffer, {})
      end
    end

    vim.schedule(function()
      tell_tabs()
      tell_files()
    end)
    return
  end

  for _, buffer in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_is_valid(buffer) and vim.api.nvim_buf_get_name(buffer) or ""
    if vim.bo[buffer].buftype == "" and within(name, from) then
      rename(buffer, name, to .. name:sub(#from + 1))
    end
  end

  for _, client in ipairs(vim.lsp.get_clients()) do
    if hears(client, "didRename", to) then
      client:notify("workspace/didRenameFiles", { files = { { oldUri = vim.uri_from_fname(from), newUri = vim.uri_from_fname(to) } } })
    end
  end

  vim.schedule(function()
    tell_tabs()
    tell_files()
  end)
end

-- The row of the status line of the whole editor, which the window draws natively: the one
-- above the command line while 'laststatus' is 3, and none otherwise.
local status_row = nil
local function tell_status()
  local row = vim.o.laststatus == 3 and vim.o.lines - vim.o.cmdheight - 1 or -1
  if row ~= status_row then
    status_row = row
    vim.rpcnotify(channel, "telar_status", row)
  end
end

-- A status line that comes or goes resizes the windows, whoever set the option and when.
vim.api.nvim_create_autocmd({ "VimEnter", "UIEnter", "VimResized", "WinResized" }, { group = group, callback = tell_status })
vim.api.nvim_create_autocmd("OptionSet", { group = group, pattern = { "laststatus", "cmdheight" }, callback = tell_status })

-- The pane's header shows the file being edited, unless the configuration names something else.
vim.o.title = true
vim.o.titlestring = "%t%( %M%)"

-- Moves to the window on a side. Without one there, the runtime is told, and the pane on that
-- side takes the focus.
local sides = { left = "h", down = "j", up = "k", right = "l" }
function _G.__telar_navigate(direction)
  local key = sides[direction]
  if key == nil then
    return
  end

  local before = vim.api.nvim_get_current_win()
  vim.cmd("wincmd " .. key)
  if vim.api.nvim_get_current_win() == before then
    vim.rpcnotify(channel, "telar_navigate", direction)
  end
end

-- What a float's own configuration says of its frame: the sides Neovim draws a border on, as
-- top 1, right 2, bottom 4 and left 8, its title and its footer. The window draws them itself.
local function flat(value)
  if type(value) == "string" then
    return value
  end

  local parts = {}
  for _, chunk in ipairs(type(value) == "table" and value or {}) do
    parts[#parts + 1] = tostring(type(chunk) == "table" and chunk[1] or chunk)
  end

  return table.concat(parts)
end

local function bordered(border)
  if type(border) == "string" then
    if border == "" or border == "none" then
      return 0
    end

    return border == "shadow" and 6 or 15
  end

  if type(border) ~= "table" or #border == 0 then
    return 0
  end

  -- Eight characters from the top left corner, clockwise; a shorter list repeats.
  local function drawn(index)
    local part = border[((index - 1) % #border) + 1]
    if type(part) == "table" then
      part = part[1]
    end

    return part ~= nil and part ~= ""
  end

  return (drawn(2) and 1 or 0) + (drawn(4) and 2 or 0) + (drawn(6) and 4 or 0) + (drawn(8) and 8 or 0)
end

function _G.__telar_float(window)
  local found, config = pcall(vim.api.nvim_win_get_config, window)
  if found and config.relative ~= "" then
    vim.rpcnotify(channel, "telar_float", window, bordered(config.border), flat(config.title), flat(config.footer))
  end
end

-- The command line as the window draws it. Neovim sends `:` uncolored, so its text is parsed
-- here as Vim script, with the Lua of `:lua` and the shell command of `:!` in their own
-- languages, and sent with what it completes: `[text, [[bytes, rgb or -1, attributes]...],
-- completion type]`. A run's attributes are bold 1 and italic 2.
local capture_styles = {}
local function capture_style(capture, language)
  local key = capture .. "." .. language
  local found = capture_styles[key]
  if found == nil then
    found = false
    -- `@function.call.lua` falls back as the highlighter does: `@function.call`, `@function`.
    local name = "@" .. key
    while name do
      local highlight = vim.api.nvim_get_hl(0, { name = name, link = false, create = false })
      if highlight.fg then
        found = { highlight.fg, (highlight.bold and 1 or 0) + (highlight.italic and 2 or 0) }
        break
      end

      name = name:match("^(.+)%.[^.]+$")
    end

    capture_styles[key] = found
  end

  return found or nil
end

vim.api.nvim_create_autocmd("ColorScheme", {
  group = group,
  callback = function()
    capture_styles = {}
  end,
})

-- The styles of a text's bytes, from one parse of it in `language`, offset by `from` bytes.
local function color_bytes(styles, text, language, from)
  local parsed, parser = pcall(vim.treesitter.get_string_parser, text, language)
  if not parsed then
    return
  end

  parser:parse(true)
  parser:for_each_tree(function(tree, tree_language)
    local name = tree_language:lang()
    local query = vim.treesitter.query.get(name, "highlights")
    if query == nil then
      return
    end

    -- A capture later in a tree, or in an injected one, is the narrower: it wins.
    for id, node in query:iter_captures(tree:root(), text) do
      local capture = query.captures[id]
      local style = capture:sub(1, 1) ~= "_" and capture ~= "spell" and capture ~= "nospell" and capture_style(capture, name)
      if style then
        local _, _, first, _, _, last = node:range(true)
        for byte = first + 1, math.min(last, #text) do
          styles[from + byte] = style
        end
      end
    end
  end)
end

local maximum_colored_bytes = 1024
local function cmdline_runs(text)
  if #text > maximum_colored_bytes then
    return {}
  end

  local styles = {}
  color_bytes(styles, text, "vim", 0)
  -- Vim script has no grammar for a shell command: a shell's, when one is installed.
  local bang = text:match("^%s*!()")
  if bang and pcall(vim.treesitter.language.add, "bash") then
    color_bytes(styles, text:sub(bang), "bash", bang - 1)
  end

  local runs, style, bytes = {}, nil, 0
  for byte = 1, #text do
    if styles[byte] ~= style and bytes > 0 then
      runs[#runs + 1] = { bytes, style and style[1] or -1, style and style[2] or 0 }
      bytes = 0
    end

    style = styles[byte]
    bytes = bytes + 1
  end

  if bytes > 0 and (style or #runs > 0) then
    runs[#runs + 1] = { bytes, style and style[1] or -1, style and style[2] or 0 }
  end

  return runs
end

local function tell_cmdline()
  if vim.fn.getcmdtype() ~= ":" then
    return
  end

  local text = vim.fn.getcmdline()
  local colored, runs = pcall(cmdline_runs, text)
  vim.rpcnotify(channel, "telar_cmdline", text, colored and runs or {}, vim.fn.getcmdcompltype())
end

vim.api.nvim_create_autocmd({ "CmdlineEnter", "CmdlineChanged" }, { group = group, callback = tell_cmdline })

-- The first parse loads the grammars and their queries, which takes a moment: it is taken
-- once Neovim is idle after starting, not on the first key typed after `:`.
vim.api.nvim_create_autocmd("UIEnter", {
  group = group,
  once = true,
  callback = function()
    vim.defer_fn(function()
      pcall(cmdline_runs, "lua vim.fn.has('nvim')")
    end, 1500)
  end,
})

-- The git directory of the worktree `path` is in, or nil.
-- The `.git` of the worktree `path` is in, or nil.
local function dot_git(path)
  return vim.fs.find(".git", { upward = true, path = vim.fs.dirname(path) })[1]
end

local function git_directory(path)
  local dot = dot_git(path)
  local stat = dot and vim.uv.fs_stat(dot)
  if not stat or stat.type == "directory" then
    return dot
  end

  local file = io.open(dot, "r")
  local named = file and file:read("*l")
  if file then
    file:close()
  end

  local directory = named and named:match("^gitdir: (.+)$")
  if directory and not directory:match("^/") then
    directory = vim.fs.joinpath(vim.fs.dirname(dot), directory)
  end

  return directory and vim.fs.normalize(directory)
end

-- Where a buffer's file is, for a status line: vim.b.telar_worktree, the name of its worktree's
-- directory; vim.b.telar_branch, the branch it is on or the commit a detached one is at; and
-- vim.b.telar_agents, the agents working in that worktree, the one that needs the person most
-- first. The branch is read from the worktree's HEAD, without a git process, and again when the
-- editor gets the focus back, as a terminal beside it may have switched it. A buffer without a
-- name is in the editor's directory.
local function branch_of(directory)
  local file = directory and io.open(directory .. "/HEAD", "r")
  local head = file and file:read("*l")
  if file then
    file:close()
  end

  local ref = head and head:match("^ref: refs/heads/(.+)$")
  -- shortcut: a reftable repository's HEAD names no branch, so it shows none; read its tables when they are common.
  if ref == ".invalid" or not head then
    return nil
  end

  return ref or (head:match("^%x+$") and head:sub(1, 7))
end

-- As the runtime told them, each with the `.git` of its directory; the `.git` of each buffer.
local agents, dots = {}, {}
-- Ready and unknown agents ask nothing of the person: they are not shown.
local urgency = { blocked = 1, failed = 2, done = 3, working = 4 }

local function real_dot(path)
  local dot = dot_git(path)
  return dot and (vim.uv.fs_realpath(dot) or dot)
end

local function tell_agents(buffer)
  local dot, here = dots[buffer], {}
  for _, agent in ipairs(dot and agents or {}) do
    if agent.dot == dot and urgency[agent.status] then
      here[#here + 1] = { pane = agent.pane, provider = agent.provider, status = agent.status }
    end
  end

  table.sort(here, function(a, b)
    return urgency[a.status] < urgency[b.status]
  end)
  local now = #here > 0 and here or nil
  if not vim.deep_equal(vim.b[buffer].telar_agents, now) then
    vim.b[buffer].telar_agents = now
    return true
  end

  return false
end

function _G.__telar_agents(json)
  local ok, told = pcall(vim.json.decode, json)
  if not ok or type(told) ~= "table" then
    return
  end

  for _, agent in ipairs(told) do
    agent.dot = type(agent.directory) == "string" and real_dot(agent.directory .. "/") or nil
  end

  agents = told
  vim.api.nvim_exec_autocmds("User", { pattern = "TelarAgents", modeline = false, data = told })
  if tell_agents(vim.api.nvim_get_current_buf()) then
    vim.cmd.redrawstatus()
  end
end

-- A click on the agent the status line shows goes to its pane; with more than one, the person
-- picks which.
function _G.__telar_agent_click()
  local here = vim.b.telar_agents or {}
  local function focus(agent)
    if agent then
      vim.rpcnotify(channel, "telar_focus", agent.pane)
    end
  end

  if #here == 1 then
    return focus(here[1])
  end

  vim.ui.select(here, {
    prompt = "Agents in this worktree",
    format_item = function(agent)
      return agent.provider .. " " .. agent.status
    end,
  }, focus)
end

vim.api.nvim_create_autocmd({ "BufEnter", "BufFilePost", "DirChanged", "FocusGained" }, {
  group = group,
  callback = function(event)
    local buffer = vim.api.nvim_buf_is_valid(event.buf) and event.buf or vim.api.nvim_get_current_buf()
    if vim.bo[buffer].buftype ~= "" then
      return
    end

    local name = vim.api.nvim_buf_get_name(buffer)
    local path = name ~= "" and name or vim.fn.getcwd() .. "/"
    local dot = real_dot(path)
    local branch = branch_of(git_directory(path))
    local worktree = dot and vim.fs.basename(vim.fs.dirname(dot)) or nil
    local changed = vim.b[buffer].telar_branch ~= branch or vim.b[buffer].telar_worktree ~= worktree

    dots[buffer] = dot
    vim.b[buffer].telar_branch = branch
    vim.b[buffer].telar_worktree = worktree
    if tell_agents(buffer) or changed then
      vim.cmd.redrawstatus()
    end
  end,
})

vim.api.nvim_create_autocmd("BufWipeout", {
  group = group,
  callback = function(event)
    dots[event.buf] = nil
  end,
})

-- A pull request's worktree is untrusted until `:Telar trust`: no language server starts for a
-- file in it and none of its project files is read, whatever the user's configuration asks. Set
-- before that configuration is read.
local function untrusted_path(path)
  local directory = path ~= "" and git_directory(path)
  return directory and vim.uv.fs_stat(directory .. "/telar-untrusted") ~= nil
end

local function blocks_lsp(buffer)
  buffer = buffer or 0
  return vim.b[buffer].telar_review_path ~= nil or untrusted_path(vim.api.nvim_buf_get_name(buffer))
end

-- 'exrc' (.nvim.lua, .nvimrc, .exrc) and plugins that read project settings go through it.
local secure_read = vim.secure.read
vim.secure.read = function(path)
  if type(path) == "string" and untrusted_path(vim.fn.fnamemodify(path, ":p")) then
    return nil
  end

  return secure_read(path)
end

for _, name in ipairs({ "start", "start_client" }) do
  local start = vim.lsp[name]
  vim.lsp[name] = function(config, options)
    local buffer = type(options) == "table" and options.bufnr or nil
    if blocks_lsp(buffer) then
      return nil
    end

    -- The explorer's moves are told to the language servers, as a rename of theirs would be.
    if type(config) == "table" then
      local operations = { workspace = { fileOperations = { willRename = true, didRename = true } } }
      config = vim.tbl_extend("force", config, { capabilities = vim.tbl_deep_extend("force", config.capabilities or {}, operations) })
    end

    return start(config, options)
  end
end

local function trust()
  local name = vim.b.telar_review_path or vim.api.nvim_buf_get_name(0)
  local directory = name ~= "" and git_directory(name)
  if not directory or not vim.uv.fs_stat(directory .. "/telar-untrusted") then
    vim.notify("Telar: this file is not in an untrusted worktree")
    return
  end

  -- The project configuration the review kept off disk is checked out first: if git cannot,
  -- the worktree stays untrusted.
  local marker = io.open(directory .. "/telar-untrusted", "rb")
  local listed = marker and marker:read("a") or ""
  if marker then
    marker:close()
  end

  if listed ~= "" then
    local top = vim.system({ "git", "-C", vim.fs.dirname(name), "rev-parse", "--show-toplevel" }, { text = true }):wait()
    local root = top.code == 0 and vim.trim(top.stdout)
    for _, command in ipairs({ { "update-index", "--no-skip-worktree", "-z", "--stdin" }, { "checkout-index", "--force", "-z", "--stdin" } }) do
      local result = root and vim.system(vim.list_extend({ "git" }, command), { cwd = root, stdin = listed, text = true }):wait()
      if not result or result.code ~= 0 then
        vim.notify("Telar: git could not check out the project configuration; the worktree stays untrusted", vim.log.levels.ERROR)
        return
      end
    end
  end

  assert(vim.uv.fs_rename(directory .. "/telar-untrusted", directory .. "/telar-trusted"))
  -- What the configuration starts for a file's type starts now, in every buffer of the worktree.
  for _, buffer in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buffer) and vim.bo[buffer].filetype ~= "" and git_directory(vim.api.nvim_buf_get_name(buffer)) == directory then
      vim.api.nvim_exec_autocmds("FileType", { buffer = buffer, modeline = false })
    end
  end

  vim.notify("Telar: this worktree is trusted")
end

-- `:Telar files`, `:Telar grep`, `:Telar buffers` and `:Telar messages` ask the window for its
-- picker, and `:Telar explore` for its explorer, on the directory of the file being edited with
-- that file selected. `:Telar review [SOURCE]` reviews a change set, the uncommitted one by default,
-- and `:Telar review pr` one of the open pull requests; `:Telar trust` trusts a pull request's worktree, `:Telar export` posts its review to GitHub.
local sources = { "files", "grep", "buffers", "messages" }
vim.api.nvim_create_user_command("Telar", function(command)
  local name, source = command.fargs[1], command.fargs[2]
  if name == "review" and #command.fargs <= 2 then
    require("telar.review").open(source)
  elseif #command.fargs > 1 then
    vim.notify("Telar: only review takes a source", vim.log.levels.ERROR)
  elseif vim.tbl_contains(sources, name) then
    vim.rpcnotify(channel, "telar_pick", name)
  elseif name == "trust" then
    trust()
  elseif name == "export" then
    require("telar.review").export()
  elseif name == "explore" then
    vim.rpcnotify(channel, "telar_explore", vim.b.telar_review_path or (vim.bo.buftype == "" and vim.api.nvim_buf_get_name(0) or ""))
  else
    vim.notify("Telar: files, grep, buffers, messages, explore, review, trust or export", vim.log.levels.ERROR)
  end
end, {
  nargs = "+",
  complete = function(_, line)
    if line:match("^%S+%s+review%s+%S*$") then
      return { "pr", "uncommitted" }
    end

    return line:match("^%S+%s+%S*$") and { "files", "grep", "buffers", "messages", "explore", "review", "trust", "export" } or {}
  end,
})

-- What the runtime tells the review of the files it shows: one JSON object a call.
function _G.__telar_review(json)
  require("telar.review").receive(json)
end

-- The listed buffers that the file picker can open by path, most recently used first.
function _G.__telar_buffers(token)
  local buffers = vim.fn.getbufinfo({ buflisted = 1 })
  table.sort(buffers, function(one, other)
    return one.lastused > other.lastused
  end)

  local names = {}
  for _, buffer in ipairs(buffers) do
    if buffer.name ~= "" and not vim.b[buffer.bufnr].telar_review_path then
      names[#names + 1] = vim.fn.fnamemodify(buffer.name, ":~:.")
    end
  end

  vim.rpcnotify(channel, "telar_buffers", token, names)
end

-- A file shown in a float that takes no focus, over the cells a picker leaves for it, with
-- what a search matched on its line marked in that window alone. The buffers it loads only to
-- show are dropped when it closes.
local preview, loaded = nil, {}
local function close_preview()
  if preview ~= nil and vim.api.nvim_win_is_valid(preview) then
    vim.api.nvim_win_close(preview, true)
  end

  preview = nil
  for buffer in pairs(loaded) do
    if vim.api.nvim_buf_is_valid(buffer) and not vim.bo[buffer].buflisted and #vim.fn.win_findbuf(buffer) == 0 then
      pcall(vim.api.nvim_buf_delete, buffer, {})
    end
  end

  loaded = {}
end

function _G.__telar_preview(path, line, row, column, columns, rows, match_column, match_bytes)
  if columns == 0 or rows == 0 or path == "" then
    close_preview()
    return
  end

  local known = vim.fn.bufexists(path) == 1
  local buffer = vim.fn.bufadd(path)
  if not known then
    loaded[buffer] = true
  end

  if not pcall(vim.fn.bufload, buffer) then
    return
  end

  local config = { relative = "editor", row = row, col = column, width = columns, height = rows, focusable = false, style = "minimal", zindex = 250 }
  if preview ~= nil and vim.api.nvim_win_is_valid(preview) then
    vim.api.nvim_win_set_buf(preview, buffer)
    vim.api.nvim_win_set_config(preview, config)
  else
    config.noautocmd = true
    preview = vim.api.nvim_open_win(buffer, false, config)
  end

  vim.wo[preview].number = true
  vim.wo[preview].wrap = false
  vim.wo[preview].cursorline = line > 0
  vim.fn.clearmatches(preview)
  if line > 0 and (match_column or 0) > 0 and (match_bytes or 0) > 0 then
    vim.fn.matchaddpos("Search", { { line, match_column, match_bytes } }, 10, -1, { window = preview })
  end

  if line > 0 then
    pcall(vim.api.nvim_win_set_cursor, preview, { line, 0 })
    vim.api.nvim_win_call(preview, function()
      vim.cmd("normal! zz")
    end)
  end
end

-- Places as `{path, line, column, text}`, into the quickfix list.
function _G.__telar_list(places)
  local items = {}
  for index, place in ipairs(places) do
    items[index] = { filename = place[1], lnum = place[2], col = place[3], text = place[4] }
  end

  vim.fn.setqflist({}, " ", { title = "telar", items = items })
  vim.cmd("botright copen")
end
