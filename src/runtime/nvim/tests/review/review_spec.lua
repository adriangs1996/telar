-- nvim --headless --clean -l src/runtime/nvim/tests/review/review_spec.lua
-- The editor's side of a review on the scrollback fixture: the runtime's calls are built from
-- the fixture's real `git diff`, and what the module sends is recorded instead of sent.
local here = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local root = vim.fs.normalize(here .. "/../../../../..")
local fixture = root .. "/src/runtime/resources/review/tests/fixtures/scrollback"
package.path = root .. "/integrations/nvim/lua/?.lua;" .. root .. "/integrations/nvim/lua/?/init.lua;" .. package.path

local api = vim.api
local checks, failures = 0, 0

local function check(condition, message)
  checks = checks + 1
  if not condition then
    failures = failures + 1
    io.stderr:write("FAIL: " .. message .. "\n")
  end
end

vim.g.mapleader = " "
vim.o.number, vim.o.signcolumn = true, "yes"
-- Neovim ships no C++ parser: C's stands in, so removed lines get the old file's captures.
vim.treesitter.language.register("c", "cpp")

-- Everything sent to the runtime, decoded.
local sent = {}
vim.rpcnotify = function(_, method, ...)
  local arguments = { ... }
  sent[#sent + 1] = { method = method, message = method == "telar_review" and vim.json.decode(arguments[1]) or arguments }
end

local notices = {}
vim.notify = function(message)
  notices[#notices + 1] = message
end

local function last_sent(op)
  for index = #sent, 1, -1 do
    local message = sent[index].message
    if sent[index].method == "telar_review" and message.op == op then
      return message
    end
  end
end

local function asked_file(count)
  for index = count + 1, #sent do
    if sent[index].method == "telar_review" and sent[index].message.op == "file" then
      return true
    end
  end

  return false
end

local function settle()
  vim.wait(20, function()
    return false
  end)
end

-- The runtime's own channel and modules, as the editor gets them: `:Telar` and __telar_review.
assert(loadfile(root .. "/src/runtime/nvim/editor/bootstrap.lua"))(1, {})

-- The fixture: base committed, the agent's patch applied over it.
local repo = vim.fn.tempname()
local env = { GIT_CONFIG_GLOBAL = "/dev/null", GIT_CONFIG_NOSYSTEM = "1", HOME = repo }
local function run(command)
  local result = vim.system(command, { cwd = repo, env = env, text = true }):wait()
  assert(result.code == 0, table.concat(command, " ") .. ": " .. (result.stderr or ""))
  return result.stdout
end

vim.fn.mkdir(repo, "p")
run({ "cp", "-R", fixture .. "/base/.", repo })
run({ "git", "init", "-q" })
run({ "git", "add", "-A" })
run({ "git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "base" })
run({ "git", "apply", fixture .. "/agent.patch" })
repo = vim.uv.fs_realpath(repo)

-- Hunks as the runtime sends them, from the same diff it reads, with word ranges for runs that
-- remove as many lines as they add.
local index = 0
local function hunks_of(path)
  local hunks = {}
  local diff = run({ "git", "diff", "-U0", "--histogram", "--inter-hunk-context=3", "--no-color", "--", path })
  for line in diff:gmatch("[^\n]+") do
    local old_start, old_count, new_start, new_count = line:match("^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@")
    if old_start then
      index = index + 1
      hunks[#hunks + 1] = {
        id = ("%016x"):format(index * 4099),
        index = index,
        old_start = tonumber(old_start),
        old_count = tonumber(old_count) or 1,
        new_start = tonumber(new_start),
        new_count = tonumber(new_count) or 1,
        viewed = false,
        staged = false,
        lines = {},
        words = {},
      }
    elseif #hunks > 0 and line:match("^[ +-]") and not line:match("^%-%-%- ") and not line:match("^%+%+%+ ") then
      table.insert(hunks[#hunks].lines, { line:sub(1, 1), line:sub(2) })
    end
  end

  for _, hunk in ipairs(hunks) do
    local lines, at = hunk.lines, 1
    while at <= #lines do
      local removed, added = 0, 0
      while lines[at + removed] and lines[at + removed][1] == "-" do
        removed = removed + 1
      end

      while lines[at + removed + added] and lines[at + removed + added][1] == "+" do
        added = added + 1
      end

      if removed > 0 and removed == added then
        for pair = 0, removed - 1 do
          local old, new = lines[at + pair][2], lines[at + removed + pair][2]
          local prefix, suffix = 0, 0
          while prefix < #old and prefix < #new and old:byte(prefix + 1) == new:byte(prefix + 1) do
            prefix = prefix + 1
          end

          while suffix < #old - prefix and suffix < #new - prefix and old:byte(#old - suffix) == new:byte(#new - suffix) do
            suffix = suffix + 1
          end

          table.insert(hunk.words, { at + pair - 1, prefix, #old - suffix })
          table.insert(hunk.words, { at + removed + pair - 1, prefix, #new - suffix })
        end
      end

      at = at + math.max(1, removed + added)
    end
  end

  return hunks
end

local ring_hunks = hunks_of("src/ring.hpp")
local scrollback_hunks = hunks_of("src/scrollback.cpp")
check(#ring_hunks == 1 and ring_hunks[1].new_start == 14 and ring_hunks[1].new_count == 6, "ring.hpp has one hunk at new line 14, +6")
check(#scrollback_hunks == 2 and scrollback_hunks[1].new_start == 22 and scrollback_hunks[2].new_start == 45, "scrollback.cpp has hunks at new lines 22 and 45")

local disk = table.concat(vim.fn.readfile(repo .. "/src/scrollback.cpp"), "\n")
local review = require("telar.review")
local summary = { hunks = 5, viewed = 0, pending = 0 }

local function file_call(key, hunks, comments, path)
  return vim.json.encode({ kind = "file", key = key, path = path or "src/scrollback.cpp", hunks = hunks, comments = comments or {}, summary = summary })
end

local comments = {
  { id = "7", from = 28, to = 28, author = "you", state = "pending", source = "Keep both in one commit.", rows = 3 },
}

-- `:Telar review` asks the runtime to open the source.
vim.cmd("Telar review worktree:fix-scrollback")
local opened = last_sent("open")
check(opened and opened.source == "worktree:fix-scrollback" and opened.cwd == vim.fn.getcwd(), ":Telar review sends open with the source and the directory")
vim.cmd("Telar review")
check(last_sent("open").source == "", ":Telar review alone sends an empty source")
vim.cmd("Telar files")
check(sent[#sent].method == "telar_pick" and sent[#sent].message[1] == "files", ":Telar files still asks for the picker")

-- The window's fold options before the review, which leaving it gives back.
vim.wo.foldmethod, vim.wo.foldtext, vim.wo.foldminlines = "indent", "'before'", 3
local original_tab = api.nvim_get_current_tabpage()
local original_buf = api.nvim_get_current_buf()
api.nvim_buf_set_lines(original_buf, 0, -1, false, { "unsaved work" })
local before_open = #sent
local hidden = vim.o.hidden
vim.o.hidden = false

local open_fixture = vim.json.encode({
  kind = "open",
  key = "k1",
  source = "worktree:fix-scrollback",
  label = "fix-scrollback",
  root = repo,
  readonly = false,
  base = "0123456",
  files = {
    { path = "src/ring.hpp" },
    { path = "src/scrollback.cpp" },
    { path = "tests/scrollback_test.cpp" },
    { path = "docs/configuration.md" },
    { path = "assets/ref.png", folded = true },
  },
  hunks = 5,
  viewed = 0,
  pending = 0,
  path = "src/scrollback.cpp",
  line = 22,
})
_G.__telar_review(open_fixture)
local buf = api.nvim_get_current_buf()
local listed = {}
local names = {}
for _, item in ipairs(vim.fn.getbufinfo({ buflisted = 1 })) do
  if item.name:sub(1, #repo + 1) == repo .. "/" then
    local path = item.name:sub(#repo + 2)
    listed[path] = item.bufnr
    names[#names + 1] = path
  end
end
check(vim.deep_equal(names, { "src/ring.hpp", "src/scrollback.cpp", "tests/scrollback_test.cpp", "docs/configuration.md", "assets/ref.png" }), "every changed file gets a listed buffer: " .. vim.inspect(names))
check(vim.deep_equal(api.nvim_list_tabpages(), { original_tab }), "opening a review stays in the current tab")
check(vim.bo[original_buf].modified and api.nvim_buf_get_lines(original_buf, 0, 1, false)[1] == "unsaved work", "opening a review preserves unsaved work even with hidden disabled")
check(not asked_file(before_open) and not api.nvim_buf_is_loaded(listed["src/ring.hpp"]), "opening a review leaves background files unloaded and does not ask for their hunks")
vim.bo[original_buf].modified = false
vim.o.hidden = hidden
local before_reopen = api.nvim_list_bufs()
_G.__telar_review(open_fixture)
check(vim.deep_equal(api.nvim_list_bufs(), before_reopen) and api.nvim_get_current_buf() == buf, "reopening the review reuses its buffers and focuses the selected file")
check(api.nvim_buf_get_name(buf) == repo .. "/src/scrollback.cpp", "open edits the file under the review's root")
_G.__telar_review(file_call("k1", scrollback_hunks, comments))

local ns = api.nvim_get_namespaces().telar_review
check(api.nvim_win_get_cursor(0)[1] == 22, "the cursor starts on the line the open named")
api.nvim_set_current_buf(listed["src/ring.hpp"])
check(last_sent("file").path == "src/ring.hpp", "selecting a buffer asks for that file's review")
api.nvim_set_current_buf(buf)
check(last_sent("file").path == "src/scrollback.cpp", "returning to a buffer restores that file's review")
_G.__telar_review(file_call("k1", scrollback_hunks, comments))

local function marks()
  return api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
end

local added, words, header, removed_chunks = {}, 0, nil, 0
for _, mark in ipairs(marks()) do
  local details = mark[4]
  if details.line_hl_group == "TelarReviewAdded" then
    added[#added + 1] = mark[2] + 1
    check(details.sign_text == "▎ " and details.sign_hl_group == "TelarReviewAddedSign", "an added line has the bar sign")
  end

  words = words + (details.hl_group == "TelarReviewAddedWord" and 1 or 0)
  if mark[1] == 2 then
    header = mark
  end
end

check(vim.deep_equal(added, { 22, 23, 24, 25, 26, 28, 29, 45 }), "added lines are tinted: " .. vim.inspect(added))
check(words == 1, "the changed word of the one-for-one run at 45 is marked")
check(header and header[2] == 21 and header[4].virt_lines_above, "hunk 2's mark stands above its first line")
check(header and header[4].sign_text == "○ " and header[4].sign_hl_group == "TelarReviewUnseen", "and says in the sign column it is not viewed")

local lines = header and header[4].virt_lines or {}
check(#lines == 4, "no header row: the 4 removed lines alone: " .. #lines)
local function text_of(row)
  local parts = {}
  for _, chunk in ipairs(row) do
    parts[#parts + 1] = chunk[1]
  end

  return (table.concat(parts):gsub("^▎%s*", ""):gsub("%s+$", ""))
end

check(text_of(lines[1]) == "void Scrollback::trim(std::size_t budget) noexcept {", "the first removed line is the old trim: " .. text_of(lines[1] or {}))
local captured, removed_word = false, false
for _, row in ipairs(lines) do
  for _, chunk in ipairs(row) do
    local hl = type(chunk[2]) == "table" and chunk[2] or { chunk[2] }
    removed_chunks = removed_chunks + 1
    captured = captured or (hl[1] == "TelarReviewRemoved" and hl[2] ~= nil and hl[2]:sub(1, 1) == "@")
    removed_word = removed_word or vim.tbl_contains(hl, "TelarReviewRemovedWord")
  end
end

check(captured, "removed lines carry the old file's captures over TelarReviewRemoved")
check(not removed_word, "a run that removes 4 lines and adds 5 has no word ranges")
for _, chunk in ipairs(api.nvim_buf_get_extmark_by_id(buf, ns, 3, { details = true })[3].virt_lines[1]) do
  removed_word = removed_word or (type(chunk[2]) == "table" and vim.tbl_contains(chunk[2], "TelarReviewRemovedWord") and chunk[1] == "size")
end

check(removed_word, "the changed word of the removed line at 45 is marked")
check(lines[1] and lines[1][1][1] == "▎" and lines[1][1][2] == "TelarReviewRemovedSign", "a removed line starts with the removed sign")

-- Stacked groups combine: a removed chunk's cells differ from the tint alone and the capture alone.
vim.cmd("normal! 21Gzt")
vim.cmd("redraw")
local attrs = {}
for column = 1, 60 do
  attrs[vim.fn.screenattr(4, column)] = true
end

check(vim.tbl_count(attrs) >= 3, "removed lines draw with combined highlights")

-- Folds: every run of unchanged lines longer than 6, less 3 lines beside each hunk.
local expected = vim.json.decode(table.concat(vim.fn.readfile(here .. "/expected/folds.json"), "\n"))
local function closed()
  local result = {}
  for line = 1, api.nvim_buf_line_count(buf) do
    result[line] = vim.fn.foldclosed(line)
  end

  return result
end

check(vim.deep_equal(closed(), expected), "foldclosed() matches expected/folds.json: " .. vim.inspect(closed()))
check(vim.fn.foldtextresult(1) == "⋯ 18 unchanged lines · hunk 2 of 5", "a fold says what the hunk under it is: " .. vim.fn.foldtextresult(1))
check(vim.wo.signcolumn == "yes:2" and vim.wo.smoothscroll, "the review's window keeps two signs and scrolls by screen rows")
check(vim.wo.foldmethod == "manual" and vim.wo.foldminlines == 0 and vim.wo.foldtext == "v:lua.TelarReviewFoldText()", "the review window's fold options")

-- Keys.
local keys = {}
for _, map in ipairs(api.nvim_buf_get_keymap(buf, "n")) do
  keys[map.lhs] = map
end

for _, key in ipairs({ "]c", "[c", "]T", "[T", "]f", "[f", "]t", "[t", "gs", " rv", " rV", " rl", "<LeftMouse>", " rs", " rx", " rc", " rf", " re", " rd", " ry", " rn", " ro", " rg", " rp", " rr", " ra" }) do
  check(keys[key] and keys[key].desc and keys[key].desc ~= "", "buffer-local " .. key .. " with a desc")
end

local visual = {}
for _, map in ipairs(api.nvim_buf_get_keymap(buf, "x")) do
  visual[map.lhs] = map
end

check(visual[" rc"] and visual[" ra"], "<leader>rc and <leader>ra work on a selection")

local function press(key)
  keys[key].callback()
end

local function last_notice()
  return notices[#notices]
end

-- Hunks by line number, folded or not.
api.nvim_win_set_cursor(0, { 1, 0 })
press("]c")
check(api.nvim_win_get_cursor(0)[1] == 22, "]c from line 1 reaches hunk 2 at 22")
press("]c")
check(api.nvim_win_get_cursor(0)[1] == 45, "]c reaches the next hunk at 45")
press("]c")
check(api.nvim_get_current_buf() == listed["tests/scrollback_test.cpp"] and last_sent("file").path == "tests/scrollback_test.cpp" and last_notice() == "tests/scrollback_test.cpp", "]c past the last hunk goes on to the next file's first")
api.nvim_set_current_buf(buf)
api.nvim_win_set_cursor(0, { 22, 0 })
press("[c")
check(api.nvim_get_current_buf() == listed["src/ring.hpp"] and last_notice() == "src/ring.hpp", "[c before the first goes back to the previous file's last")
api.nvim_set_current_buf(buf)
api.nvim_win_set_cursor(0, { 45, 0 })
press("[c")
check(api.nvim_win_get_cursor(0)[1] == 22, "[c goes back to 22")

-- Turns: the hunk at 45 was written in turn 1, the one at 22 in turn 2.
local turned = vim.deepcopy(scrollback_hunks)
turned[1].turn, turned[2].turn = 2, 1
_G.__telar_review(file_call("k1", turned, comments))
api.nvim_win_set_cursor(0, { 1, 0 })
press("]T")
check(api.nvim_win_get_cursor(0)[1] == 45 and last_notice() == "turn 1 · 1 hunk", "]T from line 1 reaches turn 1's first hunk: " .. tostring(last_notice()))
press("]T")
check(api.nvim_win_get_cursor(0)[1] == 22 and last_notice() == "turn 2 · 1 hunk", "]T then reaches turn 2's")
press("]T")
check(api.nvim_win_get_cursor(0)[1] == 22 and last_notice() == "Last turn of this file.", "]T past the last says so")
press("[T")
check(api.nvim_win_get_cursor(0)[1] == 45 and last_notice() == "turn 1 · 1 hunk", "[T goes back to turn 1")
press("[T")
check(last_notice() == "First turn of this file.", "[T before the first says so")
_G.__telar_review(file_call("k1", scrollback_hunks, comments))
press("]T")
check(last_notice() == "No agent turn wrote this file's hunks.", "]T where no turn is known says so")

api.nvim_win_set_cursor(0, { 21, 0 })
vim.cmd("normal! j")
check(api.nvim_win_get_cursor(0)[1] == 22, "j steps over the removed lines")
vim.cmd("normal! k")
check(api.nvim_win_get_cursor(0)[1] == 21, "k steps back over them")
api.nvim_win_set_cursor(0, { 45, 0 })
vim.cmd("normal! k")
check(api.nvim_win_get_cursor(0)[1] == 44, "k steps over the removed line above 45")

-- Status.
api.nvim_win_set_cursor(0, { 22, 0 })
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
check(vim.deep_equal(vim.b.telar_review, { hunk = 2, hunks = 5, viewed = 0, pending = 0, folds_closed = 3, folds = 3 }), "status: " .. vim.inspect(vim.b.telar_review))
press("zR")
check(vim.b.telar_review.folds_closed == 0 and last_notice() == "Whole file. zM folds back to the diff.", "zR opens every fold and says so")
check(#marks() > 0 and header and #api.nvim_buf_get_extmark_by_id(buf, ns, 2, { details = true })[3].virt_lines == 4, "removed lines stay after zR")
press("zM")
check(vim.b.telar_review.folds_closed == 3, "zM closes them again")
api.nvim_win_set_cursor(0, { 1, 0 })
press("zo")
check(vim.fn.foldclosed(1) == -1 and vim.b.telar_review.folds_closed == 2, "zo opens the fold under the cursor")
press("zc")
check(vim.fn.foldclosed(1) == 1 and vim.b.telar_review.folds_closed == 3, "zc closes it again")
api.nvim_win_set_cursor(0, { 22, 0 })
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
-- telar's default status line reads the variable; the config runs in its own Neovim, away from
-- any user layer.
local function status_line()
  local status = vim.system({
    vim.v.progpath, "--headless", "-u", root .. "/src/runtime/nvim/config/init.lua",
    "-c", "lua vim.b.telar_review = " .. vim.inspect(vim.b.telar_review, { newline = " ", indent = "" }) .. "; io.stdout:write(TelarReview())",
    "-c", "qa!",
  }, { env = { XDG_CONFIG_HOME = repo, XDG_DATA_HOME = repo, XDG_STATE_HOME = repo }, text = true }):wait()
  return status.stdout .. status.stderr
end

local line = status_line()
check(line == "\u{f06e} hunk 2 of 5  0 of 5 viewed  0 pending  no build or test run  3 of 3 folds closed  zR whole file", "the status line: " .. line)
_G.__telar_review(vim.json.encode({ kind = "summary", key = "k1", hunks = 5, viewed = 5, pending = 0 }))
check(vim.b.telar_review.viewed == 5, "a summary updates the status")

-- The last build or test run in the worktree: its exit code when it failed, and the files changed since.
local failed = { command = "ctest -L review --output-on-failure", exit_code = 2, finished = 1, changed = 3 }
_G.__telar_review(vim.json.encode({ kind = "summary", key = "k1", hunks = 5, viewed = 0, pending = 0, evidence = failed }))
check(vim.deep_equal(vim.b.telar_review.evidence, failed), "the summary's evidence joins the status: " .. vim.inspect(vim.b.telar_review))
line = status_line()
check(line == "\u{f06e} hunk 2 of 5  0 of 5 viewed  0 pending  ✗ ctest -L review --output exit 2  3 changed since  3 of 3 folds closed  zR whole file", "a failure in the status line: " .. line)
_G.__telar_review(vim.json.encode({ kind = "summary", key = "k1", hunks = 5, viewed = 0, pending = 0, evidence = { command = "make", exit_code = 0, finished = 1, changed = 0 } }))
line = status_line()
check(line == "\u{f06e} hunk 2 of 5  0 of 5 viewed  0 pending  ✓ make  3 of 3 folds closed  zR whole file", "a success: " .. line)
_G.__telar_review(vim.json.encode({ kind = "summary", key = "k1", hunks = 5, viewed = 0, pending = 0 }))

-- Hunk actions.
api.nvim_win_set_cursor(0, { 30, 0 })
press(" rv")
check(last_notice() == "Not on a hunk. ]c goes to the next one.", "a hunk action off a hunk says so")
api.nvim_win_set_cursor(0, { 24, 0 })
sent = {}
press(" rv")
local viewed = last_sent("viewed")
check(viewed and viewed.key == "k1" and viewed.path == "src/scrollback.cpp" and viewed.id == scrollback_hunks[1].id and viewed.viewed == true, "<leader>rv sends viewed for the hunk")
check(api.nvim_win_get_cursor(0)[1] == 45, "marking viewed moves to the next unseen hunk")
press(" rv")
check(api.nvim_get_current_buf() == listed["tests/scrollback_test.cpp"] and last_notice() == "tests/scrollback_test.cpp", "marking the last goes on to the next file with a hunk not viewed")
api.nvim_set_current_buf(buf)

vim.bo[buf].modified = true
sent = {}
press(" rs")
check(last_notice() == "Write the file first (:w)." and #sent == 0, "stage refuses a modified buffer")
vim.bo[buf].modified = false
press(" rs")
local staged = last_sent("stage")
check(staged and staged.id == scrollback_hunks[2].id and staged.unstage == false, "<leader>rs sends stage")

-- Revert: any key but y is no; y edits the buffer only, and u restores it.
api.nvim_win_set_cursor(0, { 45, 0 })
api.nvim_input("n")
press(" rx")
check(api.nvim_buf_get_lines(buf, 44, 45, false)[1] == "    bytes_ += line.capacity();", "n leaves the hunk")
api.nvim_input("y")
press(" rx")
check(api.nvim_buf_get_lines(buf, 44, 45, false)[1] == "    bytes_ += line.size();", "y puts the removed line back in the buffer")
check(table.concat(vim.fn.readfile(repo .. "/src/scrollback.cpp"), "\n") == disk, "revert leaves the file on disk unchanged")
vim.cmd("undo")
check(api.nvim_buf_get_lines(buf, 44, 45, false)[1] == "    bytes_ += line.capacity();", "u restores the buffer")
vim.bo[buf].modified = false

-- Placing the same file again keeps the cursor and the marks.
local before = #marks()
api.nvim_win_set_cursor(0, { 30, 0 })
_G.__telar_review(file_call("k1", scrollback_hunks, comments))
check(api.nvim_win_get_cursor(0)[1] == 30 and #marks() == before, "a second file call places the same marks and keeps the cursor")

-- Threads: no row of the buffer's, a sign in a group of their own on each of their lines and,
-- at the end of the last, who wrote it.
local threads_ns = api.nvim_create_namespace("telar_review_threads")
local function thread_marks()
  return api.nvim_buf_get_extmarks(buf, threads_ns, 0, -1, { details = true })
end

local signed, label = nil, nil
for _, mark in ipairs(thread_marks()) do
  signed = mark[4].sign_hl_group == "TelarReviewSlot_7" and mark or signed
  label = mark[4].virt_text and mark or label
end

check(signed and signed[2] == 27 and signed[4].sign_text == "◆ " and signed[4].priority == 5000, "the thread's sign is on line 28, in TelarReviewSlot_7")
check(label and label[2] == 27 and label[4].virt_text_pos == "eol" and label[4].virt_text[1][1] == " you ", "its last line ends with who wrote it")
check(api.nvim_get_hl(0, { name = "TelarReviewSlot_7" }).fg ~= nil, "the sign is in the colour of its kind")
for _, mark in ipairs(marks()) do
  check(not mark[4].virt_lines or mark[2] ~= 27 or mark[4].virt_lines_above, "no row is kept under the thread's line")
end

_G.__telar_review(file_call("k1", scrollback_hunks, { { id = "8", from = 24, to = 26, author = "claude", state = "draft", severity = "blocker", source = "No.", rows = 3 }, { id = "9", parent = "8", from = 24, to = 26, author = "you", state = "pending", source = "Why?", rows = 0 } }))
local range = {}
for _, mark in ipairs(thread_marks()) do
  range[#range + 1] = mark[4].sign_text and (mark[2] + 1 .. mark[4].sign_text) or mark[4].virt_text[1][1]
end

table.sort(range)
check(vim.deep_equal(range, { " claude · blocker · 1 reply ", "24◆ ", "25│ ", "26│ " }), "a range is signed on each of its lines and a blocker says so: " .. vim.inspect(range))

-- A click in the sign column: a hunk's first line toggles it viewed, a thread's line opens it,
-- the text is clicked as ever.
local getmousepos = vim.fn.getmousepos
local function click(line, wincol)
  vim.fn.getmousepos = function()
    return { winid = api.nvim_get_current_win(), line = line, wincol = wincol }
  end
  local typed = keys["<LeftMouse>"].callback()
  vim.fn.getmousepos = getmousepos
  settle()
  return typed
end

sent = {}
check(click(22, 1) == "" and last_sent("viewed") and last_sent("viewed").id == scrollback_hunks[1].id and last_sent("viewed").viewed, "a click on hunk 2's sign marks it viewed")
check(click(25, 1) == "" and last_sent("open_thread") and last_sent("open_thread").id == "8", "a click on a thread's sign opens it")
check(click(25, 20) == "<LeftMouse>", "a click on the text is a click")
_G.__telar_review(file_call("k1", scrollback_hunks, comments))

-- Comments.
local function float_title()
  local config = api.nvim_win_get_config(0)
  if config.relative == "" or not config.title then
    return nil
  end

  return config.title[1][1]
end

api.nvim_win_set_cursor(0, { 28, 0 })
press(" rc")
check(float_title() == "Comment on line 28" and vim.bo.filetype == "markdown", "<leader>rc opens a markdown float: " .. tostring(float_title()))
vim.cmd("stopinsert")
api.nvim_buf_set_lines(0, 0, -1, false, { ("x"):rep(17000) })
sent = {}
vim.cmd("write")
check(#sent == 0 and last_notice() == "The comment is over 16 KiB; it was not saved." and float_title() ~= nil, "a comment over 16 KiB is refused and the float stays")
api.nvim_buf_set_lines(0, 0, -1, false, { "| a | b |", "|---|---|", "> [!WARNING]", "> `trim`" })
vim.cmd("write")
settle()
local written = last_sent("comment")
check(written and written.from == 28 and written.to == 28 and written.source == "| a | b |\n|---|---|\n> [!WARNING]\n> `trim`" and written.parent == nil, ":w sends the comment")
check(float_title() == nil, "the float closes after :w")

press(" rc")
vim.cmd("stopinsert")
vim.cmd("quit")
check(float_title() == nil, ":q on an empty comment cancels")

vim.cmd("normal 24GVjj rc")
check(float_title() == "Comment on lines 24–26", "a selection comments on its lines: " .. tostring(float_title()))
vim.cmd("stopinsert")
vim.cmd("quit")

-- Threads: ]t opens the thread, then <leader>rc replies, <leader>re edits, <leader>rd deletes.
api.nvim_win_set_cursor(0, { 1, 0 })
press("]t")
check(api.nvim_win_get_cursor(0)[1] == 28 and last_sent("open_thread").id == "7", "]t opens the next thread and tells the runtime")
press("]t")
check(last_notice() == "Last thread of this file.", "]t past the last says so")
press(" rc")
vim.cmd("stopinsert")
api.nvim_buf_set_lines(0, 0, -1, false, { "And a test." })
vim.cmd("write")
settle()
check(last_sent("comment").parent == "7", "<leader>rc on the open thread replies to it")
press(" re")
check(api.nvim_buf_get_lines(0, 0, -1, false)[1] == "Keep both in one commit.", "<leader>re opens the comment's source")
api.nvim_buf_set_lines(0, 0, -1, false, { "Keep both together." })
vim.cmd("write")
settle()
check(last_sent("comment").edit == "7" and last_sent("comment").source == "Keep both together.", "<leader>re sends the edit")
press(" rd")
check(last_sent("delete").id == "7", "<leader>rd deletes the pending comment")
press(" ro")
check(last_sent("resolve") and last_sent("resolve").id == "7", "<leader>ro resolves the open thread")
_G.__telar_review(file_call("k1", scrollback_hunks, { { id = "7", from = 28, to = 28, author = "you", state = "resolved", source = "Keep both in one commit.", rows = 3 } }))
local resolved_label = nil
for _, mark in ipairs(thread_marks()) do
  resolved_label = mark[4].virt_text and mark[4].virt_text[1][1] or resolved_label
end

check(resolved_label == " you · resolved ", "a resolved thread says so at the end of its line: " .. tostring(resolved_label))
press(" ro")
check(last_sent("reopen") and last_sent("reopen").id == "7", "<leader>ro on a resolved thread reopens it")
sent = {}
_G.__telar_review(vim.json.encode({ kind = "action", id = "7", slot = "card", action = "reopen" }))
check(last_sent("reopen") and last_sent("reopen").id == "7", "a click on Reopen does the same")

-- A thread sent to an agent shows what the agent does: ◌ at work, ▲ waiting for the person, ✎
-- once its turn changed hunks. The status line says the request the person waits on most, and
-- <leader>rg goes to the agent's pane.
local function agent_said(status, blocked)
  vim.api.nvim_exec_autocmds("User", { pattern = "TelarAgents", modeline = false, data = { { pane = 4, generation = 2, provider = "codex", status = status, blocked = blocked or "none", event = "» Edit src/scrollback.cpp" } } })
end

local function sent_thread(agent, request)
  summary.requests = { request }
  _G.__telar_review(file_call("k1", scrollback_hunks, { { id = "7", from = 28, to = 28, author = "you", state = "sent", source = "Keep both in one commit.", rows = 3, agent = agent } }))
  summary.requests = nil
end

local function thread_look()
  local sign, words = nil, nil
  for _, mark in ipairs(thread_marks()) do
    sign = mark[4].sign_text and mark[2] == 27 and mark[4].sign_text or sign
    words = mark[4].virt_text and mark[4].virt_text[1][1] or words
  end

  return sign, words, vim.b[buf].telar_review.work
end

local holding = { pane = 4, generation = 2, asked = false, ended = false, changed = 0 }
agent_said("working")
sent_thread(holding, { pane = 4, generation = 2, to = "codex · pane 4", purpose = "fix", ended = false, changed = 0 })
local sign, words, work = thread_look()
check(sign == "◌ " and words == " you · codex working ", "a thread an agent works on says so: " .. vim.inspect({ sign, words }))
check(work and work.kind == "working" and work.provider == "codex" and work.purpose == "fix" and work.pane == 4 and type(work.since) == "number", "and the status line says which agent, for what, since when: " .. vim.inspect(work))

agent_said("blocked", "permission")
sign, words, work = thread_look()
check(sign == "▲ " and words == " you · codex waits for permission ", "an agent waiting for the person: " .. vim.inspect({ sign, words }))
check(work and work.kind == "waiting" and work.blocked == "permission", "and the status line asks for the person first")

sent = {}
press(" rg")
check(sent[#sent] and sent[#sent].method == "telar_focus" and sent[#sent].message[1] == 4, "<leader>rg goes to the agent's pane")

agent_said("ready")
sent_thread({ pane = 4, generation = 2, asked = false, ended = true, changed = 2 }, { pane = 4, generation = 2, to = "codex · pane 4", purpose = "fix", ended = true, changed = 2 })
sign, words, work = thread_look()
check(sign == "✎ " and words == " you · codex changed 2 hunks ", "a turn that changed hunks says how many: " .. vim.inspect({ sign, words }))
check(work and work.kind == "changed" and work.changed == 2, "and the status line points at them")

agent_said("working", "none")
_G.__telar_review(file_call("k1", scrollback_hunks, { { id = "7", from = 28, to = 28, author = "you", state = "resolved", source = "Keep both in one commit.", rows = 3 } }))
sign, words, work = thread_look()
check(sign == "◆ " and words == " you · resolved " and work == nil, "a resolved thread names no agent: " .. vim.inspect({ sign, words, work }))

_G.__telar_review(file_call("k1", scrollback_hunks, comments))
local tinted = 0
for _, mark in ipairs(thread_marks()) do
  tinted = tinted + (mark[4].line_hl_group == "TelarReviewOpen" and 1 or 0)
end

check(tinted == 1, "the open thread's line is tinted")

-- Suggestions: <leader>rp, or a click on Apply, puts the open thread's suggestion in place of the
-- lines it is on, in the buffer only, and u takes it back; lines changed since are refused.
local anchored = api.nvim_buf_get_lines(buf, 27, 29, false)
local suggested = { "    lines_.clear();", "    // freed" }
local suggesting = {
  { id = "7", from = 28, to = 28, author = "agent", state = "draft", source = "Clear them.", rows = 3, suggestion = suggested, anchored = { anchored[1] } },
}
local function applied_lines()
  return api.nvim_buf_get_lines(buf, 27, 30, false)
end

_G.__telar_review(file_call("k1", scrollback_hunks, suggesting))
api.nvim_win_set_cursor(0, { 28, 0 })
sent = {}
press(" rp")
check(vim.deep_equal(applied_lines(), { suggested[1], suggested[2], anchored[2] }), "<leader>rp puts the suggestion in place of the line: " .. vim.inspect(applied_lines()))
check(last_sent("applied") and last_sent("applied").id == "7" and last_sent("applied").key == "k1", "and tells the runtime it applied it")
check(table.concat(vim.fn.readfile(repo .. "/src/scrollback.cpp"), "\n") == disk, "nothing is written")
vim.cmd("undo")
check(vim.deep_equal(api.nvim_buf_get_lines(buf, 27, 29, false), anchored), "u takes it back")
_G.__telar_review(vim.json.encode({ kind = "action", id = "7", slot = "card", action = "apply" }))
check(vim.deep_equal(applied_lines(), { suggested[1], suggested[2], anchored[2] }), "a click on Apply does the same")
vim.cmd("undo")

api.nvim_buf_set_lines(buf, 27, 28, false, { "    lines_.reset();" })
sent = {}
press(" rp")
check(last_notice() == "Those lines changed since the suggestion." and last_sent("applied") == nil, "lines changed in the buffer are refused: " .. tostring(last_notice()))
check(api.nvim_buf_get_lines(buf, 27, 28, false)[1] == "    lines_.reset();", "and left as they are")
vim.cmd("undo")
suggesting[1].anchored = nil
_G.__telar_review(file_call("k1", scrollback_hunks, suggesting))
press(" rp")
check(last_notice() == "Those lines changed since the suggestion." and last_sent("applied") == nil, "lines the runtime saw change are refused")
_G.__telar_review(file_call("k1", scrollback_hunks, comments))
press(" rp")
check(last_notice() == "The open thread has no suggestion.", "a thread without one says so")
vim.bo[buf].modified = false

-- Fix with agent.
press(" rf")
check(last_sent("fix") and last_sent("fix").key == "k1", "<leader>rf asks the runtime for agents")
sent = {}
_G.__telar_review(vim.json.encode({
  kind = "agents",
  key = "k1",
  title = "Fix 2 comments with…",
  purpose = "fix",
  rows = { { pane = 4, generation = 2, provider = "codex", status = "ready", worktree = "fix-scrollback", last_event = "done", busy = false } },
  left_out = 1,
  providers = { "codex", "claude" },
}))
local prompt = sent[#sent]
check(prompt and prompt.method == "telar_prompt" and prompt.message[3] == "Fix 2 comments with… · 1 agent in another worktree is not listed", "agents ask with telar's picker")
check(prompt and vim.deep_equal(prompt.message[5], { "codex · pane 4 · ready · fix-scrollback · done", "New agent…" }), "a row per agent, then New agent…")
_G.__telar_prompt_answer(prompt.message[1], true, 1)
settle()
local delivered = last_sent("send")
check(delivered and delivered.pane == 4 and delivered.generation == 2 and delivered.purpose == "fix", "picking an agent sends the comments to it")

-- Asking about a selection: the question, then the agents call, whose pick sends the question back.
vim.cmd("normal 24GVjj ra")
prompt = sent[#sent]
check(prompt.method == "telar_prompt" and prompt.message[2] == "input" and prompt.message[3] == "Ask about lines 24–26", "<leader>ra asks the question")
_G.__telar_prompt_answer(prompt.message[1], true, 0, "Why an index?")
settle()
local asked = last_sent("fix")
check(asked and vim.deep_equal(asked.ask, { path = "src/scrollback.cpp", from = 24, to = 26, question = "Why an index?" }), "the question goes with the lines")
_G.__telar_review(vim.json.encode({ kind = "agents", key = "k1", title = "Ask about lines with…", purpose = "ask", ask = asked.ask, rows = { { pane = 4, generation = 2, provider = "codex", status = "ready" } }, left_out = 0, providers = {} }))
_G.__telar_prompt_answer(sent[#sent].message[1], true, 1)
settle()
check(last_sent("send").purpose == "ask" and last_sent("send").ask.question == "Why an index?", "the pick sends the question back")
press(" rr")
check(last_sent("review_agent") and last_sent("review_agent").key == "k1", "<leader>rr asks for a reviewer")

-- A new restricted reviewer comes first; a pull request's picker offers nothing else.
local reviewer = "New reviewer · Claude Code (read-only) · read-only · no shell but telar review · no network"
local function reviewers(rows, providers)
  sent = {}
  _G.__telar_review(vim.json.encode({ kind = "agents", key = "k1", title = "Review with…", purpose = "review", reviewers = { { provider = "claude", label = reviewer } }, rows = rows, left_out = 0, providers = providers }))
  return sent[#sent]
end
prompt = reviewers({ { pane = 4, generation = 2, provider = "codex", status = "ready" } }, { "codex" })
check(vim.deep_equal(prompt.message[5], { reviewer, "codex · pane 4 · ready", "New agent…" }), "the new reviewer first: " .. vim.inspect(prompt.message[5]))
_G.__telar_prompt_answer(prompt.message[1], true, 1)
settle()
check(vim.deep_equal(last_sent("new_reviewer"), { op = "new_reviewer", key = "k1", provider = "claude" }), "picking it starts it")
prompt = reviewers({}, {})
check(vim.deep_equal(prompt.message[5], { reviewer }), "a pull request's picker: no running agent, no New agent…")

-- Theme: the tints follow telar's palette.
local theme = vim.json.decode(table.concat(vim.fn.readfile(root .. "/integrations/nvim/tests/zenburn.json"), "\n"))
require("telar.theme").apply(theme)
local function blend(fg, bg, alpha)
  local result = 0
  for _, shift in ipairs({ 16, 8, 0 }) do
    local a, b = bit.band(bit.rshift(fg, shift), 255), bit.band(bit.rshift(bg, shift), 255)
    result = result + math.floor(a * alpha + b * (1 - alpha) + 0.5) * bit.lshift(1, shift)
  end

  return result
end

local green, background = tonumber(theme.chrome.green:sub(2), 16), tonumber(theme.background:sub(2), 16)
check(api.nvim_get_hl(0, { name = "TelarReviewAdded" }).bg == blend(green, background, 0.11), "added lines are green over the theme's background")
check(api.nvim_get_hl(0, { name = "TelarReviewSlot_7" }).fg ~= nil, "thread groups are painted again after the theme")

-- Range reviews are read-only.
run({ "git", "add", "-u" })
local reviewed_tree = vim.trim(run({ "git", "write-tree" }))
local reviewed = vim.trim(run({ "git", "-c", "user.name=t", "-c", "user.email=t@t", "commit-tree", reviewed_tree, "-p", "HEAD", "-m", "reviewed" }))
run({ "git", "reset", "-q" })
local local_line = api.nvim_buf_get_lines(buf, 21, 22, false)
api.nvim_buf_set_lines(buf, 21, 22, false, { "// unrelated buffer edit" })
_G.__telar_review(vim.json.encode({ kind = "open", key = "k2", source = "HEAD~1..HEAD", root = repo, readonly = true, files = { { path = "src/scrollback.cpp" }, { path = "src/ring.hpp" } }, hunks = 3, viewed = 0, pending = 0, path = "src/scrollback.cpp", line = 22 }))
_G.__telar_review(vim.json.encode({ kind = "file", key = "k2", path = "src/scrollback.cpp", head = reviewed, status = "modified", hunks = scrollback_hunks, comments = {}, summary = summary }))
local range_buf = api.nvim_get_current_buf()
check(range_buf ~= buf and not vim.bo.modifiable and vim.bo.buflisted, "a range uses a listed, read-only buffer of its own")
local range_ring = vim.fn.bufnr("telar-review://commit/k2/src/ring.hpp")
check(vim.bo[range_ring].buflisted and not api.nvim_buf_is_loaded(range_ring), "a background snapshot is listed without loading it")
api.nvim_set_current_buf(range_ring)
check(api.nvim_get_current_tabpage() == original_tab and last_sent("file").key == "k2" and last_sent("file").path == "src/ring.hpp", "selecting a snapshot buffer uses its range in the same tab")
api.nvim_set_current_buf(buf)
check(last_sent("file").key == "k1" and last_sent("file").path == "src/scrollback.cpp", "a working-tree buffer still selects its own review")
api.nvim_set_current_buf(range_buf)
check(api.nvim_buf_get_lines(buf, 21, 22, false)[1] == "// unrelated buffer edit" and vim.bo[buf].modified, "a range leaves the modified buffer alone")
api.nvim_buf_set_lines(buf, 21, 22, false, local_line)
vim.bo[buf].modified = false
api.nvim_win_set_cursor(0, { 22, 0 })
sent = {}
press(" rs")
check(#sent == 0 and last_notice() == "This review is of a range: it is read-only.", "stage refuses a range")
press(" rx")
check(api.nvim_buf_get_lines(range_buf, 21, 22, false)[1] == "  std::size_t Scrollback::trim(std::size_t budget) noexcept {" and last_notice() == "This review is of a range: it is read-only.", "the range shows the committed line and refuses revert")

-- A range's keys need no leader: J and K step through hunks into the next file, m marks one
-- viewed and goes on, M the whole file.
local range_keys = {}
for _, map in ipairs(api.nvim_buf_get_keymap(range_buf, "n")) do
  range_keys[map.lhs] = map
end

check(range_keys.m and range_keys.M and range_keys.J and range_keys.K and range_keys.t and range_keys.T and range_keys.c, "a range maps m M J K t T c")
check(not keys.m and not keys.J and not keys.c, "a working-tree review leaves them to editing")
api.nvim_win_set_cursor(0, { 1, 0 })
range_keys.J.callback()
check(api.nvim_win_get_cursor(0)[1] == 22, "J reaches the first hunk")
api.nvim_win_set_cursor(0, { 45, 0 })
range_keys.J.callback()
check(api.nvim_get_current_buf() == range_ring, "J past the last goes on to the next file")
api.nvim_set_current_buf(range_buf)
sent = {}
range_keys.M.callback()
local marked = 0
for _, entry in ipairs(sent) do
  marked = marked + (entry.message.op == "viewed" and entry.message.viewed and 1 or 0)
end

check(marked == 2 and api.nvim_get_current_buf() == range_ring, "M marks the file's 2 hunks viewed and goes on to the next file with one not viewed")
api.nvim_set_current_buf(range_buf)

-- gs: the base beside the file, both in diff mode.
local review_win = api.nvim_get_current_win()
press("gs")
local base_win = api.nvim_get_current_win()
check(base_win ~= review_win and vim.wo[base_win].diff and vim.wo[review_win].diff, "gs opens two windows in diff mode")
check(api.nvim_buf_get_lines(0, 21, 22, false)[1] == "  void Scrollback::trim(std::size_t budget) noexcept {", "the base side holds the old text")
vim.cmd("diffoff!")
vim.cmd("close")

-- Leaving the buffer gives the window its fold options back; coming back folds again.
vim.cmd("enew")
check(vim.wo.foldmethod == "indent" and vim.wo.foldtext == "'before'" and vim.wo.foldminlines == 3, "leaving the review restores the fold options")
vim.cmd("buffer " .. buf)
check(vim.wo.foldmethod == "manual" and vim.deep_equal(closed(), expected), "coming back folds the file again")

-- ]f selects the next file's buffer in the same tab and asks for its hunks.
_G.__telar_review(file_call("k1", scrollback_hunks, comments))
press("]f")
check(api.nvim_get_current_tabpage() == original_tab and api.nvim_get_current_buf() == listed["tests/scrollback_test.cpp"] and last_sent("file").path == "tests/scrollback_test.cpp", "]f switches buffers in place and asks for the next file")
api.nvim_set_current_buf(buf)

-- The review's files beside the code, shown and hidden by <leader>rl: the file shown marked,
-- each with its flags, blockers and hunks viewed.
local function panel_win()
  return vim.fn.bufwinid("telar-review://files")
end

local function panel_lines()
  return api.nvim_buf_get_lines(vim.fn.bufnr("telar-review://files"), 0, -1, false)
end

local function panel_key(lhs)
  for _, map in ipairs(api.nvim_buf_get_keymap(vim.fn.bufnr("telar-review://files"), "n")) do
    if map.lhs == lhs then
      return map.callback
    end
  end
end

local function panel_row(path)
  for index, text in ipairs(panel_lines()) do
    if text:find(path, 1, true) then
      return index, text
    end
  end
end

check(panel_win() == -1, "the list is hidden until asked for")
press(" rl")
check(panel_win() ~= -1 and api.nvim_win_get_width(panel_win()) == 40 and api.nvim_get_current_buf() == buf, "<leader>rl shows it beside the code, 40 columns wide, and the cursor stays in the code")
_G.__telar_review(vim.json.encode({ kind = "summary", key = "k1", hunks = 5, viewed = 1, pending = 0, blockers = { ["src/scrollback.cpp"] = 2 }, files = {
  { path = "src/scrollback.cpp", group = "code", flags = "ci", hunks = 2, viewed = 0 },
  { path = "src/ring.hpp", group = "code", hunks = 1, viewed = 1 },
  { path = "tests/scrollback_test.cpp", group = "tests", hunks = 1, viewed = 0 },
  { path = "docs/configuration.md", group = "docs", hunks = 1, viewed = 0 },
  { path = "assets/ref.png", group = "folded", folded = true, hunks = 0, viewed = 0 },
} }))
local rows = panel_lines()
check(rows[1] == " REVIEW fix-scrollback" and rows[2] == " 1 of 5 hunks viewed", "the list says what is reviewed and how much is viewed: " .. vim.inspect(rows))
local groups = vim.tbl_filter(function(text)
  return vim.tbl_contains({ " flagged", " code", " tests", " docs", " folded" }, text)
end, rows)
check(vim.deep_equal(groups, { " flagged", " code", " tests", " docs", " folded" }), "files by group, flagged first: " .. vim.inspect(groups))
local _, scrollback_row = panel_row("src/scrollback.cpp")
check(scrollback_row == "▸○ src/scrollback.cpp" .. (" "):rep(9) .. "ci ◆2 0/2 ", "the file shown is marked, with its flags, blockers and hunks viewed: " .. tostring(scrollback_row))
local ring_at, ring_row = panel_row("src/ring.hpp")
check(ring_row and ring_row:sub(1, #" ✓ src/ring.hpp") == " ✓ src/ring.hpp" and vim.endswith(ring_row, " 1/1 "), "a file viewed whole is ticked: " .. tostring(ring_row))
local _, png_row = panel_row("assets/ref.png")
check(png_row and png_row:sub(1, #" · ") == " · " and vim.endswith(png_row, " folded "), "a folded file is listed, not counted: " .. tostring(png_row))

local code_win = api.nvim_get_current_win()
api.nvim_set_current_win(panel_win())
api.nvim_win_set_cursor(0, { ring_at, 0 })
panel_key("<CR>")()
check(api.nvim_get_current_win() == code_win and api.nvim_get_current_buf() == listed["src/ring.hpp"] and last_sent("file").path == "src/ring.hpp", "Enter opens the file in the code's window and goes back to it")
check(vim.startswith(select(2, panel_row("src/ring.hpp")), "▸"), "and the list marks it")
api.nvim_set_current_buf(buf)
check(vim.startswith(select(2, panel_row("src/scrollback.cpp")), "▸"), "the list follows the file the code's window shows")

api.nvim_set_current_win(panel_win())
panel_key("q")()
check(panel_win() == -1 and api.nvim_get_current_win() == code_win, "q hides the list")
_G.__telar_review(open_fixture)
check(panel_win() == -1, "hidden, it stays hidden when a review opens")
press(" rl")
_G.__telar_review(open_fixture)
check(panel_win() ~= -1 and api.nvim_get_current_win() == code_win, "shown, a review opens with it")
press(" rl")
check(panel_win() == -1, "<leader>rl hides it")
api.nvim_set_current_buf(buf)

-- An open answered from one file: the runtime sends that file with it, and the totals once it read the rest.
local partial = { hunks = 1, viewed = 0, pending = 0, partial = true }
local before = #sent
_G.__telar_review(vim.json.encode({ kind = "open", key = "k1", root = repo, files = { { path = "src/ring.hpp" }, { path = "src/scrollback.cpp" } }, hunks = 1, viewed = 0, pending = 0, path = "src/ring.hpp", line = 14, summary = partial }))
check(not asked_file(before), "open does not ask for the file the runtime sends with it")
_G.__telar_review(vim.json.encode({ kind = "file", key = "k1", path = "src/ring.hpp", hunks = ring_hunks, comments = {}, summary = partial }))
check(api.nvim_win_get_cursor(0)[1] == 14 and vim.b.telar_review.hunk == 1, "ring.hpp opens on new line 14, hunk 1")
line = status_line()
check(line:sub(1, #"\u{f06e} hunk 1 of …  telar  0 of … viewed  0 pending") == "\u{f06e} hunk 1 of …  telar  0 of … viewed  0 pending", "the totals to come: " .. line)
_G.__telar_review(vim.json.encode({ kind = "summary", key = "k1", hunks = 5, viewed = 0, pending = 0, files = { { path = "src/scrollback.cpp" }, { path = "src/ring.hpp" } } }))
line = status_line()
check(line:sub(1, #"\u{f06e} hunk 1 of 5  telar  0 of 5 viewed  0 pending") == "\u{f06e} hunk 1 of 5  telar  0 of 5 viewed  0 pending", "then the whole review's: " .. line)
check(vim.b.telar_review.partial == nil, "no longer partial")
_G.__telar_review(file_call("k1", ring_hunks, {}, "src/ring.hpp"))
check(api.nvim_win_get_cursor(0)[1] == 14 and vim.b.telar_review.hunk == 1, "placed again, it stays on new line 14, hunk 1")

-- A pull request's file kept off disk until trust opens from its commit, even if the index differs.
local committed = run({ "git", "cat-file", "blob", reviewed .. ":docs/configuration.md" })
run({ "git", "update-index", "--skip-worktree", "--", "docs/configuration.md" })
check(run({ "git", "cat-file", "blob", ":docs/configuration.md" }) ~= committed, "the index contains a different version")
os.remove(repo .. "/docs/configuration.md")
_G.__telar_review(vim.json.encode({ kind = "open", key = "k3", label = "pr:7", root = repo, readonly = true, files = { { path = "docs/configuration.md", status = "modified" } }, hunks = 1, viewed = 0, pending = 0, path = "docs/configuration.md", line = 1 }))
_G.__telar_review(vim.json.encode({ kind = "file", key = "k3", path = "docs/configuration.md", head = reviewed, status = "modified", hunks = {}, comments = {}, summary = summary }))
check(vim.bo.buftype == "nofile" and not vim.bo.modifiable, "a file kept off disk opens read-only")
check(table.concat(api.nvim_buf_get_lines(0, 0, -1, false), "\n") .. "\n" == committed, "with the reviewed commit's content")
check(vim.b.telar_review ~= nil and vim.b.telar_review.hunks == 5, "and is placed from the file the runtime sends with the open")

-- `:Telar export` posts what the person wrote and accepted to the pull request, as a pending review.
local review_module = require("telar.review")
local set = { comments = {
  { id = 1, parent = 0, path = "src/a.cpp", from = 3, to = 5, author = "you", state = "pending", source = "Mine" },
  { id = 2, parent = 0, path = "src/a.cpp", from = 9, to = 9, author = "claude", state = "accepted", source = "Accepted" },
  { id = 3, parent = 0, path = "src/a.cpp", from = 9, to = 9, author = "claude", state = "draft", source = "Draft" },
  { id = 4, parent = 0, path = "", from = 0, to = 0, author = "you", state = "sent", source = "Overall" },
  { id = 5, parent = 1, path = "src/a.cpp", from = 3, to = 5, author = "you", state = "pending", source = "Reply" },
  { id = 6, parent = 0, path = "src/a.cpp", from = 1, to = 1, author = "you", state = "dismissed", source = "Gone" },
} }
local payload, count = review_module.exported(set)
check(count == 3 and payload.body == "Overall" and payload.event == nil, "the global comment is the body; the review stays pending")
check(vim.deep_equal(payload.comments, {
  { path = "src/a.cpp", start_line = 3, start_side = "RIGHT", line = 5, side = "RIGHT", body = "Mine" },
  { path = "src/a.cpp", line = 9, side = "RIGHT", body = "Accepted" },
}), "lines carry the person's comments and accepted drafts, not drafts, replies or dismissed ones")

local bin = repo .. "/.bin"
vim.fn.mkdir(bin, "p")
vim.fn.writefile({ "#!/bin/sh", "printf '%s\\n' \"$@\" > " .. vim.fn.shellescape(bin .. "/telar-args"), "cat <<'EOF'", vim.json.encode(set), "EOF" }, bin .. "/telar")
vim.fn.writefile({ "#!/bin/sh", "cat > " .. vim.fn.shellescape(bin .. "/gh-input"), "printf '%s\\n' \"$@\" > " .. vim.fn.shellescape(bin .. "/gh-args") }, bin .. "/gh")
vim.fn.setfperm(bin .. "/telar", "rwx------")
vim.fn.setfperm(bin .. "/gh", "rwx------")
vim.env.TELAR_BIN_PATH, vim.env.PATH = bin .. "/telar", bin .. ":" .. vim.env.PATH
vim.cmd("Telar export")
vim.wait(5000, function()
  return vim.tbl_contains(notices, "Exported 3 comments to pull request #7 as a pending review: submit it on GitHub.")
end)
check(vim.fn.readfile(bin .. "/telar-args")[3] == "pr:7", ":Telar export reads the pull request's review")
check(table.concat(vim.fn.readfile(bin .. "/gh-args"), " ") == "api --method POST repos/{owner}/{repo}/pulls/7/reviews --input -", "and posts it with gh")
check(vim.deep_equal(vim.json.decode(table.concat(vim.fn.readfile(bin .. "/gh-input"), "\n")), payload), "the payload it posts")
check(vim.tbl_contains(notices, "Exported 3 comments to pull request #7 as a pending review: submit it on GitHub."), "and says so")

-- `:Telar review pr`: the open pull requests from gh, those waiting for a review first and drafts
-- last, each with its checks; the one picked is reviewed.
local pulls = {
  { number = 3, title = "Draft", author = { login = "ana" }, isDraft = true, reviewDecision = "", statusCheckRollup = {} },
  { number = 5, title = "Approved", author = { login = "bo" }, isDraft = false, reviewDecision = "APPROVED", statusCheckRollup = { { status = "COMPLETED", conclusion = "SUCCESS" } } },
  { number = 8, title = "Waiting", author = { login = "cy" }, isDraft = false, reviewDecision = "REVIEW_REQUIRED", statusCheckRollup = { { status = "COMPLETED", conclusion = "SUCCESS" }, { status = "COMPLETED", conclusion = "FAILURE" } } },
  { number = 9, title = "Running", author = { login = "di" }, isDraft = false, reviewDecision = "REVIEW_REQUIRED", statusCheckRollup = { { status = "IN_PROGRESS" } } },
}
local labels = vim.tbl_map(function(item)
  return item.label
end, review_module.pull_requests(pulls))
check(vim.deep_equal(labels, { "#9 Running · di · … checks · review required", "#8 Waiting · cy · ✗ checks · review required", "#5 Approved · bo · ✓ checks · approved", "#3 Draft · ana · draft" }), "pull requests in the order to review: " .. vim.inspect(labels))
vim.fn.writefile({ "#!/bin/sh", "printf '%s\\n' \"$@\" > " .. vim.fn.shellescape(bin .. "/gh-args"), "cat <<'EOF'", vim.json.encode(pulls), "EOF" }, bin .. "/gh")
sent = {}
vim.cmd("Telar review pr")
local offered
vim.wait(5000, function()
  offered = sent[#sent] and sent[#sent].method == "telar_prompt" and sent[#sent].message or nil
  return offered ~= nil
end)
check(offered and offered[3] == "Review a pull request" and vim.deep_equal(offered[5], labels), ":Telar review pr offers the open pull requests")
check(table.concat(vim.fn.readfile(bin .. "/gh-args"), " "):match("^pr list %-%-state open") ~= nil, "listed with gh pr list")
_G.__telar_prompt_answer(offered and offered[1] or 0, true, 2)
settle()
check(last_sent("open") and last_sent("open").source == "pr:8", "the one picked is opened as pr:N")

-- Noise: a hunk that changes only spaces folds with the unchanged lines, the lines a move took
-- elsewhere are dimmed, and C's parser names the function each hunk is in.
local noise = { "int add(int a, int b) {", "  return a + b;", "}", "", "int sub(int a, int b) {", "  int d = a - b;", "  return d;", "}", "" }
for line = 10, 25 do
  noise[#noise + 1] = ("int f%d(void) { return %d; }"):format(line, line)
end

vim.list_extend(noise, { "int mul(int a, int b) {", "  return a * b * 2;", "}" })
vim.fn.writefile(noise, repo .. "/src/noise.c")
local function hunk(index, id, old_start, old_count, new_start, new_count, lines, extra)
  return vim.tbl_extend("force", { id = id, index = index, old_start = old_start, old_count = old_count, new_start = new_start, new_count = new_count, viewed = false, staged = false, lines = lines, words = {} }, extra or {})
end

local noise_hunks = {
  hunk(1, "00000000000000a2", 6, 2, 6, 2, { { "-", "    int d = a - b;" }, { "-", "    return d;" }, { "+", "  int d = a - b;" }, { "+", "  return d;" } }, { whitespace = true }),
  hunk(2, "00000000000000a3", 27, 1, 27, 1, { { "-", "  return a * b;" }, { "+", "  return a * b * 2;" } }),
  hunk(3, "00000000000000a1", 29, 3, 28, 0, { { "-", "int neg(int a) {" }, { "-", "  return -a;" }, { "-", "}" } }, { moves = { { first = 0, count = 3, removed = true, path = "src/b.c", line = 6 } } }),
}
_G.__telar_review(vim.json.encode({ kind = "open", key = "k4", root = repo, files = { { path = "src/noise.c" } }, hunks = 3, viewed = 0, pending = 0, path = "src/noise.c", line = 27 }))
sent = {}
_G.__telar_review(vim.json.encode({ kind = "file", key = "k4", path = "src/noise.c", hunks = noise_hunks, comments = {}, summary = summary }))
local noise_buf = api.nvim_get_current_buf()
check(vim.fn.foldclosed(6) == 1 and vim.fn.foldclosed(27) == -1, "the whitespace-only hunk at 6 folds with the unchanged lines, the real one at 27 does not")
check(vim.fn.foldtextresult(1) == "⋯ 23 unchanged lines · 1 hunk changes only whitespace · mul · hunk 2 of 5", "the fold says it holds one, and names the function of the hunk under it: " .. vim.fn.foldtextresult(1))
local moved_rows = 0
for _, mark in ipairs(api.nvim_buf_get_extmarks(noise_buf, ns, 0, -1, { details = true })) do
  for _, row in ipairs(mark[4].virt_lines or {}) do
    local last = row[#row - 1] or {}
    moved_rows = moved_rows + ((last[1] == "int neg(int a) {" or last[1] == "  return -a;" or last[1] == "}") and last[2] == "TelarReviewMoved" and 1 or 0)
  end
end

check(moved_rows == 3, "the 3 removed lines a move took to src/b.c are dimmed: " .. moved_rows)
api.nvim_win_set_cursor(0, { 27, 0 })
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = noise_buf })
check(vim.b.telar_review.symbol == "mul" and last_sent("symbols") == nil, "the status names the hunk's function; the runtime is not told")
vim.cmd("normal! zR")
check(vim.fn.foldclosed(6) == -1, "zR shows the whole file")

-- A file past the runtime's cap on hunk bytes comes with none, says so once, and gs reads its
-- base from git.
vim.fn.writefile({ "int big;" }, repo .. "/src/big.c")
run({ "git", "add", "src/big.c" })
run({ "git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "big", "--", "src/big.c" })
vim.fn.writefile({ "int bigger;" }, repo .. "/src/big.c")
local big_base = vim.trim(run({ "git", "rev-parse", "HEAD" }))
_G.__telar_review(vim.json.encode({ kind = "open", key = "k5", root = repo, base = big_base, files = { { path = "src/big.c", status = "modified", too_large = true } }, hunks = 0, viewed = 0, pending = 0, path = "src/big.c" }))
notices = {}
_G.__telar_review(vim.json.encode({ kind = "file", key = "k5", path = "src/big.c", hunks = {}, comments = {}, summary = summary }))
check(vim.deep_equal(notices, { "diff too large, gs opens it side by side" }), "a file too large to diff says gs shows it: " .. vim.inspect(notices))
_G.__telar_review(vim.json.encode({ kind = "file", key = "k5", path = "src/big.c", hunks = {}, comments = {}, summary = summary }))
check(#notices == 1, "placing it again says nothing more")
press("gs")
check(vim.wo.diff and vim.deep_equal(api.nvim_buf_get_lines(0, 0, -1, false), { "int big;" }), "gs shows the base git keeps: " .. vim.inspect(api.nvim_buf_get_lines(0, 0, -1, false)))
vim.cmd("diffoff!")
vim.cmd("close")

for _, entry in ipairs(sent) do
  check(entry.method ~= "telar_review" or type(entry.message.op) == "string", "every send is a JSON object with an op")
end

vim.fn.delete(repo, "rf")
if failures > 0 then
  io.stderr:write(("%d of %d checks failed\n"):format(failures, checks))
  os.exit(1)
end

print(("ok %d checks"):format(checks))
