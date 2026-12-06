-- nvim --headless --clean -l src/runtime/nvim/tests/files_spec.lua
-- What the bootstrap tells of the files beside the editor, and does when the explorer changes
-- them: the files written, and the buffers and language servers of files it moves.
local here = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local project = vim.fs.normalize(here .. "/../../../..")
local checks, failures = 0, 0

local function check(condition, message)
  checks = checks + 1
  if not condition then
    failures = failures + 1
    io.stderr:write("FAIL: " .. message .. "\n")
  end
end

-- What the bootstrap tells the runtime, by the notification's name.
local told = {}
vim.rpcnotify = function(_, name, ...)
  told[name] = told[name] or {}
  table.insert(told[name], { ... })
end

-- Runs what the bootstrap scheduled, and takes what it told under `name`.
local function take(name)
  vim.wait(50, function()
    return false
  end)
  local taken = told[name] or {}
  told[name] = nil
  return taken
end

local root = vim.fn.tempname()
vim.fn.mkdir(root .. "/src", "p")
-- Neovim names a buffer by the real path, which a temporary directory's is not on macOS.
root = vim.fs.normalize(vim.uv.fs_realpath(root))
vim.fn.writefile({ "one" }, root .. "/src/a.txt")
vim.fn.writefile({ "two" }, root .. "/src/b.txt")

-- What a language server would be started with, past the bootstrap's own wrapper.
local started
vim.lsp.start = function(config)
  started = config
end

assert(loadfile(project .. "/src/runtime/nvim/editor/bootstrap.lua"))(0, {})

-- `:w` and `:wa` tell the files written, together; `:w NAME` the file it made.
vim.cmd.edit(root .. "/src/a.txt")
vim.cmd("silent write")
local written = take("telar_written")
check(#written == 1 and vim.deep_equal(written[1][1], { root .. "/src/a.txt" }), "a file written is told: " .. vim.inspect(written))

vim.cmd.edit(root .. "/src/b.txt")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "changed" })
vim.cmd.buffer(vim.fn.bufnr(root .. "/src/a.txt"))
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "changed" })
vim.cmd("silent wall")
written = take("telar_written")
local paths = written[1] and written[1][1] or {}
table.sort(paths)
check(#written == 1 and vim.deep_equal(paths, { root .. "/src/a.txt", root .. "/src/b.txt" }), "the files of :wa are told at once: " .. vim.inspect(written))

vim.cmd("silent write " .. vim.fn.fnameescape(root .. "/src/c.txt"))
written = take("telar_written")
check(#written == 1 and vim.deep_equal(written[1][1], { root .. "/src/c.txt" }), ":w NAME tells the file it made: " .. vim.inspect(written))

-- A language server is told that it may hear of the explorer's moves.
vim.lsp.start({ name = "fake", cmd = { "fake" }, capabilities = { general = { positionEncodings = { "utf-16" } } } })
check(vim.tbl_get(started, "capabilities", "workspace", "fileOperations", "willRename") == true and vim.tbl_get(started, "capabilities", "workspace", "fileOperations", "didRename") == true, "a server hears of moves: " .. vim.inspect(started))
check(vim.tbl_get(started, "capabilities", "general", "positionEncodings", 1) == "utf-16", "what the configuration asked of a server stays")

-- A server that asked to hear of the moves of its files: a move of src/a.txt to src/moved.txt
-- edits user.txt, which names it, and a.txt itself, which moves with its buffer.
vim.cmd("silent %bwipeout!")
vim.fn.writefile({ "uses a" }, root .. "/src/user.txt")
vim.fn.writefile({ "kept" }, root .. "/src/open.txt")
vim.fn.writefile({ "one" }, root .. "/src/a.txt")
vim.cmd.edit(root .. "/src/open.txt")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "not written" })
vim.cmd.edit(root .. "/src/a.txt")

local function replace(path, text)
  return { textDocument = { uri = vim.uri_from_fname(path), version = vim.NIL }, edits = { { range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 99 } }, newText = text } } }
end

local asked, heard = {}, {}
local server = {
  id = 1,
  offset_encoding = "utf-16",
  server_capabilities = {
    workspace = {
      fileOperations = {
        willRename = { filters = { { scheme = "file", pattern = { glob = "**/*.txt", matches = "file" } } } },
        didRename = { filters = { { pattern = { glob = "**/*.txt" } } } },
      },
    },
  },
  request_sync = function(_, method, parameters)
    table.insert(asked, { method, parameters })
    return { result = { documentChanges = { replace(root .. "/src/user.txt", "uses moved"), replace(root .. "/src/a.txt", "one, edited"), replace(root .. "/src/open.txt", "also edited") } } }
  end,
  notify = function(_, method, parameters)
    table.insert(heard, { method, parameters })
  end,
}
vim.lsp.get_clients = function()
  return { server }
end

_G.__telar_will_move({ { root .. "/src/a.txt", root .. "/src/moved.txt" }, { root .. "/src/dir", root .. "/src/other" } })
check(#asked == 1 and asked[1][1] == "workspace/willRenameFiles" and #asked[1][2].files == 1, "the server is asked of the files it hears of: " .. vim.inspect(asked))
check(asked[1] and asked[1][2].files[1].oldUri == vim.uri_from_fname(root .. "/src/a.txt") and asked[1][2].files[1].newUri == vim.uri_from_fname(root .. "/src/moved.txt"), "with where the file is and where it goes")
check(vim.deep_equal(vim.fn.readfile(root .. "/src/user.txt"), { "uses moved" }), "a file the edit changed is written")
check(vim.fn.bufloaded(root .. "/src/user.txt") == 0, "and is not left open")
check(vim.deep_equal(vim.fn.readfile(root .. "/src/a.txt"), { "one" }) and vim.bo[vim.fn.bufnr(root .. "/src/a.txt")].modified, "the file that moves keeps the edit in its buffer")
check(vim.deep_equal(vim.fn.readfile(root .. "/src/open.txt"), { "kept" }), "a buffer left unwritten is not written")

vim.uv.fs_rename(root .. "/src/a.txt", root .. "/src/moved.txt")
_G.__telar_moved(root .. "/src/a.txt", root .. "/src/moved.txt")
check(#heard == 1 and heard[1][1] == "workspace/didRenameFiles" and heard[1][2].files[1].newUri == vim.uri_from_fname(root .. "/src/moved.txt"), "the server hears of the move once made: " .. vim.inspect(heard))
check(vim.api.nvim_buf_get_name(0) == root .. "/src/moved.txt" and vim.bo.modified, "the buffer follows the file with its edit")

-- A buffer that cannot take the new name, as one another loaded buffer has, says so.
local notices = {}
vim.notify = function(message, level)
  table.insert(notices, { message, level })
end
vim.cmd.edit(root .. "/src/user.txt")
_G.__telar_moved(root .. "/src/user.txt", root .. "/src/moved.txt")
check(#notices == 1 and notices[1][2] == vim.log.levels.WARN and notices[1][1]:find("keeps the old name", 1, true), "a buffer left with its old name warns: " .. vim.inspect(notices))

-- A file deleted takes its buffer without changes along, and leaves the one with changes.
vim.fn.writefile({ "gone" }, root .. "/src/gone.txt")
vim.fn.writefile({ "kept" }, root .. "/src/dirty.txt")
vim.cmd.edit(root .. "/src/gone.txt")
vim.cmd.edit(root .. "/src/dirty.txt")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "changes" })
vim.fn.delete(root .. "/src/gone.txt")
vim.fn.delete(root .. "/src/dirty.txt")
_G.__telar_moved(root .. "/src/gone.txt", "")
_G.__telar_moved(root .. "/src/dirty.txt", "")
check(vim.fn.bufexists(root .. "/src/gone.txt") == 0, "a clean buffer of a deleted file goes")
check(vim.fn.bufexists(root .. "/src/dirty.txt") == 1 and vim.bo[vim.fn.bufnr(root .. "/src/dirty.txt")].modified, "one with changes stays")

vim.fn.delete(root, "rf")
io.stdout:write(("%d checks, %d failures\n"):format(checks, failures))
os.exit(failures == 0 and 0 or 1)
