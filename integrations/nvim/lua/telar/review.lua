-- Review mode: the diff of a change set drawn on the real buffers. The runtime owns the change
-- set and calls `receive` with one JSON object per call; this module places marks, virtual
-- lines and folds, keeps rows for what the window draws (slots), and sends what the keys ask
-- for. The contract is src/runtime/review/README.md, "The editor's side".
local M = {}

local api = vim.api
local ns = api.nvim_create_namespace("telar_review")
local group = api.nvim_create_augroup("TelarReview", { clear = true })
local info, warn = vim.log.levels.INFO, vim.log.levels.WARN

local most_comment_bytes = 16384
local most_message_bytes = 65536
local context = 3
local folded_run = 6
-- Thread slots take this plus the comment id as their mark; hunk headers take their index.
local thread_mark = 0x40000000

-- By key: the `open` call, with its summary.
local reviews = {}
-- By buffer: what was placed in it.
local buffers = {}
-- By slot group name: where its rows are.
local slots = {}
-- By thread root id: the rows the window measured, with the sources they were measured for.
local heights = {}
local latest = nil
-- By buffer: the line an `open` asked for, until its `file` places it.
local waiting = {}
local opening = false
local active_buf, active_key

local function notify(message, level)
  vim.notify(message, level or info)
end

local function send(message)
  local json = vim.json.encode(message)
  if #json > most_message_bytes then
    notify("That is too large to send to telar.", warn)
    return
  end

  vim.rpcnotify(vim.g.telar_channel, "telar_review", json)
end

-- Colors -----------------------------------------------------------------------------------

local function hex(value)
  return type(value) == "string" and tonumber(value:sub(2), 16) or nil
end

local function color_of(name, key)
  return api.nvim_get_hl(0, { name = name, link = false })[key]
end

local function blend(fg, bg, alpha)
  local function channel(shift)
    local a, b = bit.band(bit.rshift(fg, shift), 255), bit.band(bit.rshift(bg, shift), 255)
    return math.floor(a * alpha + b * (1 - alpha) + 0.5)
  end

  return channel(16) * 65536 + channel(8) * 256 + channel(0)
end

-- Slot groups made so far, painted again when a theme clears every group, with the rows each keeps.
local defined = {}
local slot_bg = nil

-- From the theme's palette roles when telar's theme is on, from the colorscheme's own groups
-- otherwise.
local function paint()
  local found, palette = pcall(function()
    return require("telar.tint").colors()
  end)
  local c = found and palette or nil
  local normal = color_of("Normal", "bg")
  local bg = hex(c and c.bg.editor) or normal or (vim.o.background == "light" and 0xffffff or 0)
  local green = hex(c and c.states.success) or color_of("Added", "fg") or 0x40a040
  local red = hex(c and c.states.danger) or color_of("Removed", "fg") or 0xc04040
  local subtext = hex(c and c.fg.fg2) or color_of("Comment", "fg")

  local set = api.nvim_set_hl
  set(0, "TelarReviewAdded", { bg = blend(green, bg, 0.11) })
  set(0, "TelarReviewAddedWord", { bg = blend(green, bg, 0.32) })
  set(0, "TelarReviewAddedSign", { fg = green })
  set(0, "TelarReviewRemoved", { bg = blend(red, bg, 0.11) })
  set(0, "TelarReviewRemovedWord", { bg = blend(red, bg, 0.32) })
  set(0, "TelarReviewRemovedSign", { fg = red, bg = blend(red, bg, 0.11) })
  set(0, "TelarReviewFold", { fg = subtext, italic = true })
  -- The lines a move took away: dimmed, as the lines it put elsewhere say where they came from.
  set(0, "TelarReviewMoved", { fg = subtext, bg = blend(subtext or red, bg, 0.06), italic = true })
  set(0, "TelarReviewMovedSign", { fg = subtext, bg = blend(subtext or red, bg, 0.06) })

  -- The README asks for Normal's background; a transparent theme has none, and takes the palette's.
  slot_bg = normal or bg
  for name in pairs(defined) do
    set(0, name, { bg = slot_bg })
  end
end

paint()
api.nvim_create_autocmd("ColorScheme", { group = group, callback = paint })
api.nvim_create_autocmd("User", { group = group, pattern = "TelarTheme", callback = paint })

-- Hunks ------------------------------------------------------------------------------------

-- The runs of changes of a hunk as the runtime's runsOf finds them, and the new and old line of
-- each of its lines.
local function walk(hunk)
  local adds = false
  for _, line in ipairs(hunk.lines) do
    adds = adds or line[1] ~= "-"
  end

  local new = adds and hunk.new_start or hunk.new_start + 1
  local old = hunk.old_count > 0 and hunk.old_start or hunk.old_start + 1
  local runs, new_at, old_at, run = {}, {}, {}, nil
  for index, line in ipairs(hunk.lines) do
    local mark = line[1]
    if mark ~= "+" then
      old_at[index] = old
      old = old + 1
    end

    if mark ~= "-" then
      new_at[index] = new
      new = new + 1
    end

    if mark == " " then
      run = nil
    else
      if run == nil or (mark == "-" and run.added > 0) then
        run = { first = index, removed = 0, added = 0, line = new_at[index] or new }
        runs[#runs + 1] = run
      end

      if mark == "-" then
        run.removed = run.removed + 1
      else
        run.added = run.added + 1
      end
    end
  end

  return runs, new_at, old_at
end

local function sides(hunk)
  local new, old = {}, {}
  for _, line in ipairs(hunk.lines) do
    if line[1] ~= "-" then
      new[#new + 1] = line[2]
    end

    if line[1] ~= "+" then
      old[#old + 1] = line[2]
    end
  end

  return new, old
end

-- The lines of a blob git keeps, `rev:path`; nil when git cannot read it. No hook or fsmonitor
-- runs, and cat-file applies no filter.
local function blob_lines(root, object)
  local read = vim.system({ "git", "-C", root, "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "cat-file", "blob", object }, {
    text = true,
    env = { GIT_NO_LAZY_FETCH = "1", GIT_TERMINAL_PROMPT = "0" },
  }):wait()
  if read.code ~= 0 then
    return nil
  end

  local lines = vim.split(read.stdout, "\n", { plain = true })
  if lines[#lines] == "" then
    lines[#lines] = nil
  end

  return lines
end

-- The base's lines, rebuilt by undoing the hunks over the buffer. Only while the buffer holds
-- what the hunks were taken from: nil once it is modified or differs.
local function base_of(buf, hunks)
  if vim.bo[buf].modified then
    return nil
  end

  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local out, at = {}, 1
  for _, hunk in ipairs(hunks) do
    local start = hunk.new_count > 0 and hunk.new_start or hunk.new_start + 1
    for index = at, start - 1 do
      out[#out + 1] = lines[index]
    end

    local new, old = sides(hunk)
    for index, text in ipairs(new) do
      if lines[start + index - 1] ~= text then
        return nil
      end
    end

    vim.list_extend(out, old)
    at = math.max(at, start + #new)
  end

  for index = at, #lines do
    out[#out + 1] = lines[index]
  end

  return out
end

-- One parse of the base in the buffer's language, for the colors of removed lines.
local function parse_base(base, buf)
  local language = base and vim.treesitter.language.get_lang(vim.bo[buf].filetype)
  if not language then
    return nil
  end

  local text = table.concat(base, "\n")
  local parsed, parser = pcall(vim.treesitter.get_string_parser, text, language)
  local query = parsed and vim.treesitter.query.get(language, "highlights")
  if not query then
    return nil
  end

  return { text = text, lines = base, language = language, query = query, root = parser:parse()[1]:root() }
end

-- The capture group of each byte of the base's rows `from` to `to` (from 1): a later, narrower
-- capture wins.
local function captures(old, from, to)
  local rows = {}
  for id, node in old.query:iter_captures(old.root, old.text, from - 1, to) do
    local name = old.query.captures[id]
    if name:sub(1, 1) ~= "_" and name ~= "spell" and name ~= "nospell" and name ~= "conceal" then
      local hl = "@" .. name .. "." .. old.language
      local start_row, start_col, end_row, end_col = node:range()
      for row = math.max(start_row + 1, from), math.min(end_row + 1, to) do
        local bytes = rows[row] or {}
        rows[row] = bytes
        local last = row == end_row + 1 and end_col or #(old.lines[row] or "")
        for byte = (row == start_row + 1 and start_col or 0) + 1, last do
          bytes[byte] = hl
        end
      end
    end
  end

  return rows
end

-- A removed line as one virtual line: its text in chunks of the old file's captures and the
-- changed words, on the removed tint to the window's edge; a moved one, dimmed.
local function removed_row(text, colors, words, prefix, moved)
  local row = { unpack(prefix) }
  if moved then
    row[#row + 1] = { text, "TelarReviewMoved" }
    row[#row + 1] = { (" "):rep(vim.o.columns), "TelarReviewMoved" }
    return row
  end

  local from, key, hl = 1, nil, nil
  for byte = 1, #text + 1 do
    local capture = colors and colors[byte]
    local word = false
    for _, range in ipairs(words) do
      word = word or (byte > range[1] and byte <= range[2])
    end

    local now = byte <= #text and (capture or "") .. (word and "+" or "") or nil
    if now ~= key then
      if key then
        row[#row + 1] = { text:sub(from, byte - 1), hl }
      end

      from, key, hl = byte, now, { "TelarReviewRemoved" }
      hl[#hl + 1] = capture or nil
      hl[#hl + 1] = word and "TelarReviewRemovedWord" or nil
    end
  end

  row[#row + 1] = { (" "):rep(vim.o.columns), "TelarReviewRemoved" }
  return row
end

-- Slots ------------------------------------------------------------------------------------

local function put_slot(name, slot, rows)
  if not defined[name] then
    api.nvim_set_hl(0, name, { bg = slot_bg })
  end

  -- The runtime sees the rows a grid shows; told those the slot keeps, it knows how many a
  -- window's top hides.
  if defined[name] ~= rows then
    defined[name] = rows
    vim.rpcnotify(vim.g.telar_channel, "telar_slot", name, rows)
  end

  local lines = {}
  for index = 1, rows do
    lines[index] = slot.indent and { { slot.indent }, { " ", name } } or { { " ", name } }
  end

  vim.list_extend(lines, slot.tail)
  slot.rows = rows
  slots[name] = slot
  api.nvim_buf_set_extmark(slot.buf, ns, slot.row, 0, {
    id = slot.mark,
    virt_lines = lines,
    virt_lines_above = slot.above,
    virt_lines_leftcol = slot.indent ~= nil,
  })
end

local function signature(thread)
  local parts = { thread.source }
  for _, reply in ipairs(thread.replies) do
    parts[#parts + 1] = reply.source
  end

  return table.concat(parts, "\0")
end

-- Folds and status ---------------------------------------------------------------------------

function _G.TelarReviewFoldText()
  local from, to = vim.v.foldstart, vim.v.foldend
  local state = buffers[api.nvim_get_current_buf()]
  local spaced = state and state.whitespace and state.whitespace[from]
  local text = ("⋯ %d unchanged lines, %d–%d"):format(to - from + 1, from, to)
  if spaced then
    text = text .. (" · %d %s only whitespace"):format(spaced, spaced == 1 and "hunk changes" or "hunks change")
  end

  return { { text, "TelarReviewFold" } }
end

-- Every run of unchanged lines longer than folded_run, less `context` lines beside each hunk. A
-- hunk that changes only whitespace counts as unchanged lines; `whitespace` gets, by the first
-- line of each fold that holds some, how many.
local function folds_of(all, count, whitespace)
  local folds, from, hunks = {}, 1, {}
  for _, hunk in ipairs(all) do
    if not hunk.whitespace then
      hunks[#hunks + 1] = hunk
    end
  end

  if #hunks == 0 and #all == 0 then
    return folds
  end

  local function gap(first, last, before, after)
    local start, stop = first + (before and context or 0), last - (after and context or 0)
    if last - first + 1 > folded_run and start <= stop then
      folds[#folds + 1] = { start, stop }
    end
  end

  for _, hunk in ipairs(hunks) do
    gap(from, hunk.top - 1, from > 1, true)
    from = math.max(from, hunk.bottom + 1)
  end

  gap(from, count, from > 1, false)
  for _, hunk in ipairs(all) do
    for _, fold in ipairs(hunk.whitespace and folds or {}) do
      if hunk.top >= fold[1] and hunk.top <= fold[2] then
        whitespace[fold[1]] = (whitespace[fold[1]] or 0) + 1
      end
    end
  end

  return folds
end

local fold_options = { "foldmethod", "foldminlines", "foldtext", "foldenable", "foldlevel" }
local review_options = { foldmethod = "manual", foldminlines = 0, foldtext = "v:lua.TelarReviewFoldText()", foldenable = true, foldlevel = 0 }

local function apply_window(win, state)
  if vim.w[win].telar_review_folds == nil then
    local saved = {}
    for _, name in ipairs(fold_options) do
      saved[name] = api.nvim_get_option_value(name, { scope = "local", win = win })
    end

    vim.w[win].telar_review_folds = saved
  end

  for name, value in pairs(review_options) do
    api.nvim_set_option_value(name, value, { scope = "local", win = win })
  end

  api.nvim_win_call(win, function()
    local view = vim.fn.winsaveview()
    vim.cmd("normal! zE")
    for _, fold in ipairs(state.folds) do
      vim.cmd(fold[1] .. "," .. fold[2] .. "fold")
    end

    vim.fn.winrestview(view)
  end)
end

local function restore_window(win)
  local saved = vim.w[win].telar_review_folds
  if saved == nil then
    return
  end

  vim.w[win].telar_review_folds = nil
  for name, value in pairs(saved) do
    api.nvim_set_option_value(name, value, { scope = "local", win = win })
  end
end

-- Where a hunk is now: its header's mark follows the edits above it.
local function span(buf, hunk)
  local mark = api.nvim_buf_get_extmark_by_id(buf, ns, hunk.index, {})
  local top = mark[1] and mark[1] + 1 or hunk.top
  return top, top + hunk.bottom - hunk.top
end

local function refresh(buf)
  local state = buffers[buf]
  local review = state and reviews[state.key]
  if not review then
    return
  end

  local win = vim.fn.bufwinid(buf)
  local line = win ~= -1 and api.nvim_win_get_cursor(win)[1] or 1
  local index = state.hunks[1] and state.hunks[1].index or 0
  for _, hunk in ipairs(state.hunks) do
    if span(buf, hunk) > line then
      break
    end

    index = hunk.index
  end

  local closed = 0
  if win ~= -1 then
    api.nvim_win_call(win, function()
      for _, fold in ipairs(state.folds) do
        closed = closed + (vim.fn.foldclosed(fold[1]) ~= -1 and 1 or 0)
      end
    end)
  end

  local summary = review.summary
  local status = { hunk = index, hunks = summary.hunks, viewed = summary.viewed, pending = summary.pending, folds_closed = closed, folds = #state.folds, evidence = summary.evidence, partial = summary.partial }
  if not vim.deep_equal(status, state.status) then
    state.status = status
    vim.b[buf].telar_review = status
    vim.cmd.redrawstatus()
  end
end

-- Placing a file ---------------------------------------------------------------------------

local map_keys

-- What a tree-sitter node that defines something is called, and what a name inside it is.
local function defines(kind)
  return not kind:find("call") and not kind:find("parameter") and not kind:find("argument") and (kind:find("function") or kind:find("method") or kind:find("class") or kind:find("struct") or kind:find("impl") or kind:find("trait") or kind:find("interface") or kind:find("module") or kind:find("namespace")) ~= nil
end

local names = { identifier = true, field_identifier = true, qualified_identifier = true, type_identifier = true, property_identifier = true, destructor_name = true, operator_name = true, name = true, constant = true }
local symbol_bytes = 200

local function name_of(node, buf)
  local named = node:field("name")[1]
  local declarator = not named and node:field("declarator")[1]
  while declarator and not names[declarator:type()] do
    declarator = declarator:field("declarator")[1]
  end

  named = named or declarator
  return named and vim.treesitter.get_node_text(named, buf):gsub("%s+", " "):sub(1, symbol_bytes)
end

-- The function, class or method each hunk is in, from the buffer's tree-sitter parser, by hunk
-- id; none without a parser. One parse for the whole file.
local function symbols_of(buf, hunks)
  local language = vim.treesitter.language.get_lang(vim.bo[buf].filetype)
  local found, parser = pcall(vim.treesitter.get_parser, buf, language, { error = false })
  local tree = found and parser and parser:parse()[1]
  local symbols = {}
  if not tree then
    return symbols
  end

  local root = tree:root()
  for _, hunk in ipairs(hunks) do
    local row = hunk.top - 1
    local column = #((api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""):match("^%s*"))
    local node = root:named_descendant_for_range(row, column, row, column)
    while node and not symbols[hunk.id] do
      symbols[hunk.id] = defines(node:type()) and name_of(node, buf) or nil
      node = node:parent()
    end
  end

  return symbols
end

-- Tells the runtime the symbols of the file's hunks when they are not the ones it was told.
local function send_symbols(buf, state)
  local symbols = symbols_of(buf, state.hunks)
  if vim.deep_equal(symbols, state.symbols or {}) then
    return
  end

  state.symbols = symbols
  send({ op = "symbols", key = state.key, path = state.path, symbols = next(symbols) and symbols or vim.empty_dict() })
end

local function first_unseen(state)
  for _, hunk in ipairs(state.hunks) do
    if not hunk.viewed then
      return hunk.top
    end
  end

  return state.hunks[1] and state.hunks[1].top
end

-- The entry of `path` in the review's file list.
local function file_of(review, path)
  for _, file in ipairs(review and review.files or {}) do
    if file.path == path then
      return file
    end
  end
end

local function place(buf, data)
  local review = reviews[data.key]
  local state = buffers[buf]
  local first = state == nil
  state = state or {}
  buffers[buf] = state
  state.key, state.path = data.key, data.path
  state.base = data.base or review.base

  local hunks = data.hunks or {}
  table.sort(hunks, function(one, other)
    return one.new_start < other.new_start
  end)
  state.hunks = hunks

  for name, slot in pairs(slots) do
    if slot.buf == buf then
      slots[name] = nil
    end
  end

  api.nvim_buf_clear_namespace(buf, ns, 0, -1)

  local count = api.nvim_buf_line_count(buf)
  local win = vim.fn.bufwinid(buf)
  -- shortcut: the removed lines' sign and gutter are sized for the first window showing the
  -- buffer; another window with other number or sign columns misaligns them until placed again.
  local textoff = win ~= -1 and vim.fn.getwininfo(win)[1].textoff or 0
  local indent = textoff > 0 and (" "):rep(textoff) or nil
  local prefix = textoff > 0 and { { "▎", "TelarReviewRemovedSign" }, { (" "):rep(textoff - 1), "TelarReviewRemoved" } } or {}
  local moved_prefix = textoff > 0 and { { "▎", "TelarReviewMovedSign" }, { (" "):rep(textoff - 1), "TelarReviewMoved" } } or {}
  local old = parse_base(base_of(buf, hunks), buf)

  -- Slots take fixed mark ids, so they are placed before the marks Neovim numbers itself.
  local threads, by_id = {}, {}
  for _, comment in ipairs(data.comments or {}) do
    by_id[comment.id] = comment
    comment.replies = comment.replies or {}
  end

  for _, comment in ipairs(data.comments or {}) do
    local root = comment.parent and by_id[comment.parent]
    if root then
      root.replies[#root.replies + 1] = comment
    else
      threads[#threads + 1] = comment
    end
  end

  table.sort(threads, function(one, other)
    return one.to < other.to or (one.to == other.to and tonumber(one.id) < tonumber(other.id))
  end)
  state.threads = threads
  if state.open and not by_id[state.open] then
    state.open = nil
  end

  for _, thread in ipairs(threads) do
    local rows, sig = thread.rows or 1, signature(thread)
    for _, reply in ipairs(thread.replies) do
      rows = rows + (reply.rows or 0)
    end

    local measured = heights[thread.id]
    if measured and measured.sig == sig then
      rows = measured.rows
    end

    put_slot("TelarReviewSlot_" .. thread.id, { buf = buf, mark = thread_mark + tonumber(thread.id), row = math.min(thread.to, count) - 1, above = false, tail = {}, thread = thread.id, sig = sig }, rows)
  end

  local marks = {}
  for _, hunk in ipairs(hunks) do
    local runs, new_at, old_at = walk(hunk)
    -- The removed lines a move took elsewhere, by their place among the hunk's lines.
    local moved = {}
    for _, move in ipairs(hunk.moves or {}) do
      for index = move.first + 1, move.first + move.count do
        moved[index] = move.removed or nil
      end
    end

    local words = {}
    for _, word in ipairs(hunk.words or {}) do
      local list = words[word[1] + 1] or {}
      words[word[1] + 1] = list
      list[#list + 1] = { word[2], word[3] }
    end

    hunk.top = math.max(1, math.min(runs[1] and runs[1].line or hunk.new_start, count))
    hunk.bottom = math.max(hunk.top, math.min(hunk.new_count > 0 and hunk.new_start + hunk.new_count - 1 or hunk.top, count))

    for number, run in ipairs(runs) do
      local rows = {}
      local colors = old and run.removed > 0 and captures(old, old_at[run.first], old_at[run.first + run.removed - 1])
      for index = run.first, run.first + run.removed - 1 do
        rows[#rows + 1] = removed_row(hunk.lines[index][2], colors and colors[old_at[index]], words[index] or {}, moved[index] and moved_prefix or prefix, moved[index])
      end

      -- Removed lines stand above the lines that took their place, or above the line after
      -- them; past the last line, under it.
      local line, above = math.max(run.line, 1), true
      if line > count then
        line, above = count, false
      end

      if number == 1 then
        put_slot("TelarReviewHunk_" .. hunk.index, { buf = buf, mark = hunk.index, row = line - 1, above = above, indent = indent, tail = rows }, 1)
      elseif #rows > 0 then
        marks[#marks + 1] = { line - 1, 0, { virt_lines = rows, virt_lines_above = above, virt_lines_leftcol = indent ~= nil } }
      end

      for index = run.first + run.removed, run.first + run.removed + run.added - 1 do
        local row = new_at[index] - 1
        if row < count then
          marks[#marks + 1] = { row, 0, { line_hl_group = "TelarReviewAdded", sign_text = "▎", sign_hl_group = "TelarReviewAddedSign" } }
          for _, word in ipairs(words[index] or {}) do
            marks[#marks + 1] = { row, word[1], { end_col = word[2], hl_group = "TelarReviewAddedWord", strict = false } }
          end
        end
      end
    end
  end

  for _, mark in ipairs(marks) do
    api.nvim_buf_set_extmark(buf, ns, mark[1], mark[2], mark[3])
  end

  state.whitespace = {}
  state.folds = folds_of(hunks, count, state.whitespace)
  review.summary = data.summary or review.summary

  local line = waiting[buf]
  waiting[buf] = nil
  if first and not line then
    line = first_unseen(state)
  end

  for _, window in ipairs(vim.fn.win_findbuf(buf)) do
    apply_window(window, state)
    if line then
      api.nvim_win_set_cursor(window, { math.min(line, count), 0 })
      api.nvim_win_call(window, function()
        vim.cmd("normal! zv")
      end)
    end
  end

  if first then
    map_keys(buf)
    -- A file past the runtime's cap on hunk bytes comes with none.
    local file = file_of(review, data.path)
    if file and file.too_large then
      notify("diff too large, gs opens it side by side")
    end
  end

  send_symbols(buf, state)
  refresh(buf)
end

local function buffer_name(review, path)
  return review.readonly and ("telar-review://commit/" .. vim.uri_encode(review.key) .. "/" .. path) or vim.fs.joinpath(review.root, path)
end

local function buffer_of(review, path)
  local name = buffer_name(review, path)
  local real = not review.readonly and vim.uv.fs_realpath(name) or name
  for _, buf in ipairs(api.nvim_list_bufs()) do
    local named = api.nvim_buf_get_name(buf)
    if named == name or named == real then
      return buf
    end
  end
end

local function load_snapshot(buf, review, path, head, status)
  if not head then
    notify("No commit was supplied for " .. path .. ".", warn)
    return false
  end

  if vim.b[buf].telar_review_head == head then
    return true
  end

  local lines = status == "deleted" and {} or blob_lines(review.root, head .. ":" .. path)
  if not lines then
    notify("git could not read the reviewed version of " .. path .. ".", warn)
    return false
  end

  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
  vim.b[buf].telar_review_head = head
  return true
end

local function open_file(review, path)
  local buf = vim.fn.bufadd(buffer_name(review, path))
  local tab = review.tabs[path]
  if tab and api.nvim_tabpage_is_valid(tab) then
    local file = vim.t[tab].telar_review_file
    if file and file.key == review.key and file.buf == buf and api.nvim_win_get_buf(api.nvim_tabpage_get_win(tab)) == buf then
      api.nvim_set_current_tabpage(tab)
      return buf
    end
  end

  if review.readonly then
    if not vim.b[buf].telar_review_path then
      vim.bo[buf].buftype = "nofile"
      vim.bo[buf].bufhidden = "hide"
      vim.bo[buf].swapfile = false
      vim.bo[buf].modifiable = false
      vim.b[buf].telar_review_path = vim.fs.joinpath(review.root, path)
    end
  else
    vim.bo[buf].buflisted = true
  end

  local current = api.nvim_get_current_buf()
  if current ~= buf then
    local window = vim.iter(vim.fn.win_findbuf(buf)):find(function(win)
      return api.nvim_win_get_config(win).relative == ""
    end)
    if window then
      api.nvim_set_current_win(window)
    elseif api.nvim_buf_get_name(current) == "" and not vim.bo[current].modified and #api.nvim_tabpage_list_wins(0) == 1 then
      api.nvim_win_set_buf(0, buf)
    else
      vim.cmd("tab sbuffer " .. buf)
    end
  end

  tab = api.nvim_get_current_tabpage()
  review.tabs[path] = tab
  vim.t[tab].telar_review_file = { key = review.key, path = path, buf = buf }
  return buf
end

-- Only the file on screen needs its hunks and cards. Entering a tab again also tells the
-- runtime which file is on screen now.
local function ask_file(buf)
  if opening then
    return
  end

  local tab_file = vim.t.telar_review_file
  if tab_file and tab_file.buf ~= buf then
    tab_file = nil
  end

  local review = reviews[tab_file and tab_file.key or latest]
  local path
  if review and review.readonly then
    path = tab_file and tab_file.path
  elseif review then
    local root = vim.uv.fs_realpath(review.root) or review.root
    local name = api.nvim_buf_get_name(buf)
    local real = vim.uv.fs_realpath(name) or vim.fs.normalize(name)
    if real:sub(1, #root + 1) == root .. "/" then
      local relative = real:sub(#root + 2)
      path = file_of(review, relative) and relative
    end
  end

  if not review or not path then
    return
  end

  if active_buf ~= buf or active_key ~= review.key then
    active_buf, active_key = buf, review.key
    latest = review.key
    send({ op = "file", key = review.key, path = path })
  end
end

-- Keys -------------------------------------------------------------------------------------

local function current()
  local buf = api.nvim_get_current_buf()
  local state = buffers[buf]
  return state, state and reviews[state.key], buf
end

local function jump(line)
  vim.cmd("normal! m'")
  api.nvim_win_set_cursor(0, { math.min(line, api.nvim_buf_line_count(0)), 0 })
  vim.cmd("normal! zv")
end

local function hunk_under(state, buf)
  local line = api.nvim_win_get_cursor(0)[1]
  for _, hunk in ipairs(state.hunks) do
    local top, bottom = span(buf, hunk)
    if line >= top and line <= bottom then
      return hunk
    end
  end

  notify("Not on a hunk. ]c goes to the next one.")
end

local function next_hunk(forward)
  local state, _, buf = current()
  local line = api.nvim_win_get_cursor(0)[1]
  local from, to, step = 1, #state.hunks, 1
  if not forward then
    from, to, step = to, from, -1
  end

  for index = from, to, step do
    local top = span(buf, state.hunks[index])
    if (forward and top > line) or (not forward and top < line) then
      jump(top)
      return
    end
  end

  notify(forward and "Last hunk of this file. ]f goes to the next file." or "First hunk of this file. [f goes to the previous file.")
end

-- The first hunk of the next or previous turn of an agent that wrote this file's hunks.
local function next_turn(forward)
  local state, _, buf = current()
  local line = api.nvim_win_get_cursor(0)[1]
  local here, turns = nil, {}
  for _, hunk in ipairs(state.hunks) do
    local top, bottom = span(buf, hunk)
    if line >= top and line <= bottom then
      here = hunk.turn
    end

    if hunk.turn then
      turns[hunk.turn] = (turns[hunk.turn] or 0) + 1
    end
  end

  local target
  for turn in pairs(turns) do
    local ahead = forward and turn > (here or 0) and (not target or turn < target)
    local behind = not forward and turn < (here or math.huge) and (not target or turn > target)
    if ahead or behind then
      target = turn
    end
  end

  if not target then
    notify(next(turns) == nil and "No agent turn wrote this file's hunks." or forward and "Last turn of this file." or "First turn of this file.")
    return
  end

  for _, hunk in ipairs(state.hunks) do
    if hunk.turn == target then
      jump((span(buf, hunk)))
      break
    end
  end

  notify(("turn %d · %d %s"):format(target, turns[target], turns[target] == 1 and "hunk" or "hunks"))
end

local function next_file(forward)
  local state, review = current()
  local files, at = review.files or {}, nil
  for index, file in ipairs(files) do
    at = file.path == state.path and index or at
  end

  local index = at or (forward and 0 or #files + 1)
  repeat
    index = index + (forward and 1 or -1)
  until files[index] == nil or not files[index].folded

  local file = files[index]
  if file == nil then
    notify(forward and "Last file of the review." or "First file of the review.")
    return
  end

  local buf = open_file(review, file.path)
  local placed = buffers[buf]
  local line = placed and first_unseen(placed)
  if line then
    jump(line)
  end

  ask_file(buf)
end

local function toggle_viewed(hunk)
  local state, review, buf = current()
  hunk = hunk or hunk_under(state, buf)
  if not hunk then
    return
  end

  hunk.viewed = not hunk.viewed
  send({ op = "viewed", key = review.key, path = state.path, id = hunk.id, viewed = hunk.viewed })
  if not hunk.viewed then
    return
  end

  local top = span(buf, hunk)
  for _, other in ipairs(state.hunks) do
    local other_top = span(buf, other)
    if other_top > top and not other.viewed then
      jump(other_top)
      return
    end
  end

  notify("Viewed. ]f goes to the next file.")
end

local function writable(review)
  if review.readonly then
    notify("This review is of a range: it is read-only.", warn)
    return false
  end

  return true
end

local function stage()
  local state, review, buf = current()
  if not writable(review) then
    return
  end

  local hunk = hunk_under(state, buf)
  if not hunk then
    return
  end

  if vim.bo[buf].modified then
    notify("Write the file first (:w).", warn)
    return
  end

  send({ op = "stage", key = review.key, path = state.path, id = hunk.id, unstage = hunk.staged == true })
end

-- Puts the hunk's removed lines back in the buffer, in place of its added ones. Nothing is
-- written: `u` undoes it, `:w` keeps it.
local function revert()
  local state, review, buf = current()
  if not writable(review) then
    return
  end

  local hunk = hunk_under(state, buf)
  if not hunk then
    return
  end

  local name = ("@@ -%d,%d +%d,%d @@"):format(hunk.old_start, hunk.old_count, hunk.new_start, hunk.new_count)
  api.nvim_echo({ { ("Revert hunk %s? y/n"):format(name), "Question" } }, false, {})
  local asked, answer = pcall(vim.fn.getcharstr)
  api.nvim_echo({ { "" } }, false, {})
  if not asked or answer ~= "y" then
    return
  end

  local new, old = sides(hunk)
  local start = span(buf, hunk) - 1
  if hunk.new_count == 0 then
    -- A hunk that only removes: its mark sits on the line after the removal, or on the last.
    start = math.min(hunk.new_start, api.nvim_buf_line_count(buf))
  end

  if not vim.deep_equal(api.nvim_buf_get_lines(buf, start, start + #new, false), new) then
    notify("Hunk changed since; it was not reverted.", warn)
    return
  end

  api.nvim_buf_set_lines(buf, start, start + #new, false, old)
end

-- The base beside the file, both in diff mode, to search or yank removed lines.
local function side_by_side()
  local state, review, buf = current()
  local file = file_of(review, state.path)
  local base
  if file and file.too_large then
    -- No hunks came to undo: the base is git's.
    base = file.status == "added" and {} or blob_lines(review.root, state.base .. ":" .. (file.old_path or state.path))
    if not base then
      notify("git could not read the base of this file.", warn)
      return
    end
  else
    base = base_of(buf, state.hunks)
  end

  if not base then
    notify("Write the file first (:w).", warn)
    return
  end

  local name = "telar-review://base/" .. state.path
  local stale = vim.fn.bufnr(name)
  if stale ~= -1 then
    api.nvim_buf_delete(stale, { force = true })
  end

  local filetype = vim.bo[buf].filetype
  vim.cmd("diffthis")
  vim.cmd("leftabove vnew")
  local scratch = api.nvim_get_current_buf()
  vim.bo[scratch].buftype = "nofile"
  vim.bo[scratch].bufhidden = "wipe"
  vim.bo[scratch].swapfile = false
  api.nvim_buf_set_name(scratch, name)
  api.nvim_buf_set_lines(scratch, 0, -1, false, base)
  vim.bo[scratch].modifiable = false
  vim.b[scratch].telar_review_path = vim.b[buf].telar_review_path
  vim.bo[scratch].filetype = filetype
  vim.cmd("diffthis")
end

local function fold_key(keys, notice)
  return function()
    pcall(vim.cmd.normal, { (vim.v.count > 0 and vim.v.count or "") .. keys, bang = true })
    refresh(api.nvim_get_current_buf())
    if notice then
      notify(notice)
    end
  end
end

-- Threads and comments --------------------------------------------------------------------

local function thread_of(state, id)
  for _, thread in ipairs(state.threads) do
    if thread.id == id then
      return thread
    end

    for _, reply in ipairs(thread.replies) do
      if reply.id == id then
        return thread
      end
    end
  end
end

local function open_thread(state, review, thread)
  state.open = thread.id
  jump(thread.to)
  send({ op = "open_thread", key = review.key, id = thread.id })
end

local function next_thread(forward)
  local state, review = current()
  local line = api.nvim_win_get_cursor(0)[1]
  local threads, target = state.threads, nil
  for index, thread in ipairs(threads) do
    if thread.id == state.open and thread.to == line then
      target = threads[index + (forward and 1 or -1)] or false
    end
  end

  if target == nil then
    for index = forward and 1 or #threads, forward and #threads or 1, forward and 1 or -1 do
      local thread = threads[index]
      if (forward and thread.to > line) or (not forward and thread.to < line) then
        target = thread
        break
      end
    end
  end

  if not target then
    notify(forward and "Last thread of this file." or "First thread of this file.")
    return
  end

  open_thread(state, review, target)
end

-- The open thread, when the cursor is on its lines.
local function opened(state)
  local thread = state.open and thread_of(state, state.open)
  local line = api.nvim_win_get_cursor(0)[1]
  return thread and line >= thread.from and line <= thread.to and thread or nil
end

local function float(title, lines, done)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].bufhidden = "wipe"
  api.nvim_buf_set_name(buf, "telar-review://comment/" .. buf)
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modified = false
  vim.bo[buf].filetype = "markdown"

  local width = math.max(20, math.min(80, vim.o.columns - 4))
  local win = api.nvim_open_win(buf, true, { relative = "cursor", row = 1, col = 0, width = width, height = 10, border = "rounded", title = title, style = "minimal" })

  local function empty()
    local text = api.nvim_buf_get_lines(buf, 0, -1, false)
    return #text == 1 and text[1] == ""
  end

  local function close()
    vim.schedule(function()
      if api.nvim_win_is_valid(win) then
        api.nvim_win_close(win, true)
      end
    end)
  end

  api.nvim_create_autocmd("BufWriteCmd", {
    buffer = buf,
    callback = function()
      local source = table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
      if #source > most_comment_bytes then
        notify("The comment is over 16 KiB; it was not saved.", warn)
        return
      end

      vim.bo[buf].modified = false
      if source:match("%S") then
        done(source)
      end

      close()
    end,
  })

  -- An empty comment closes without asking to write it.
  api.nvim_create_autocmd("QuitPre", {
    buffer = buf,
    callback = function()
      if empty() then
        vim.bo[buf].modified = false
      end
    end,
  })

  vim.keymap.set("n", "<Esc>", function()
    if empty() then
      close()
    end
  end, { buffer = buf, desc = "Cancel an empty comment" })

  if empty() then
    vim.cmd.startinsert()
  end

  return buf, win
end

local function anchor(from, to)
  return from == to and ("Comment on line %d"):format(from) or ("Comment on lines %d–%d"):format(from, to)
end

local function selection()
  local from, to = vim.fn.line("v"), vim.fn.line(".")
  api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
  return math.min(from, to), math.max(from, to)
end

local function comment(visual)
  local state, review = current()
  local from, to, parent
  if visual then
    from, to = selection()
  else
    local thread = opened(state)
    from = api.nvim_win_get_cursor(0)[1]
    to = from
    if thread then
      from, to, parent = thread.from, thread.to, thread.id
    end
  end

  return float(anchor(from, to), { "" }, function(source)
    send({ op = "comment", key = review.key, path = state.path, from = from, to = to, source = source, parent = parent })
  end)
end

-- The person's own pending comment on the open thread: the last one, replies included.
local function own_pending(state)
  local thread = state.open and thread_of(state, state.open)
  if not thread then
    notify("No open thread. ]t opens the next one.")
    return nil
  end

  local found = nil
  for _, item in ipairs({ thread, unpack(thread.replies) }) do
    if item.author == "you" and item.state == "pending" then
      found = item
    end
  end

  if not found then
    notify("No pending comment of yours in this thread.")
  end

  return found
end

local function edit()
  local state, review = current()
  local item = own_pending(state)
  if item then
    return float(anchor(item.from, item.to), vim.split(item.source, "\n", { plain = true }), function(source)
      send({ op = "comment", key = review.key, path = state.path, from = item.from, to = item.to, source = source, edit = item.id })
    end)
  end
end

local function delete()
  local state, review = current()
  local item = own_pending(state)
  if item then
    send({ op = "delete", key = review.key, id = item.id })
  end
end

local function on_thread(op)
  return function()
    local state, review = current()
    if not state.open then
      notify("No open thread. ]t opens the next one.")
      return
    end

    send({ op = op, key = review.key, id = state.open })
  end
end

local function on_draft(op)
  return function()
    local state, review = current()
    local thread = state.open and thread_of(state, state.open)
    for _, item in ipairs(thread and { thread, unpack(thread.replies) } or {}) do
      if item.state == "draft" then
        send({ op = op, key = review.key, id = item.id })
        return
      end
    end

    notify(thread and "The open thread has no draft." or "No open thread. ]t opens the next one.")
  end
end

-- The suggestion of comment `id`, or the open thread's last one not applied, in place of the
-- lines it is on. Nothing is written: `u` undoes it, `:w` keeps it.
local function apply(id)
  local state, review, buf = current()
  if not writable(review) then
    return
  end

  local thread = state.open and thread_of(state, state.open)
  local found = nil
  for _, item in ipairs(thread and { thread, unpack(thread.replies) } or {}) do
    if item.suggestion and (item.id == id or (not id and item.state ~= "applied")) then
      found = item
    end
  end

  if not found then
    notify(thread and "The open thread has no suggestion." or "No open thread. ]t opens the next one.")
    return
  end

  if not found.anchored or not vim.deep_equal(api.nvim_buf_get_lines(buf, found.from - 1, found.to, false), found.anchored) then
    notify("Those lines changed since the suggestion.", warn)
    return
  end

  api.nvim_buf_set_lines(buf, found.from - 1, found.to, false, found.suggestion)
  send({ op = "applied", key = review.key, id = found.id })
end

local function ask_agents(op)
  return function()
    local _, review = current()
    send({ op = op, key = review.key })
  end
end

local function ask(visual)
  local state, review = current()
  local from, to
  if visual then
    from, to = selection()
  else
    from = api.nvim_win_get_cursor(0)[1]
    to = from
  end

  vim.ui.input({ prompt = from == to and ("Ask about line %d"):format(from) or ("Ask about lines %d–%d"):format(from, to) }, function(question)
    if question and question:match("%S") then
      send({ op = "fix", key = review.key, ask = { path = state.path, from = from, to = to, question = question } })
    end
  end)
end

function map_keys(buf)
  local function map(modes, lhs, fn, desc)
    vim.keymap.set(modes, lhs, fn, { buffer = buf, desc = desc, silent = true })
  end

  map("n", "]c", function() next_hunk(true) end, "Review: next hunk")
  map("n", "[c", function() next_hunk(false) end, "Review: previous hunk")
  map("n", "]T", function() next_turn(true) end, "Review: first hunk of the next agent turn")
  map("n", "[T", function() next_turn(false) end, "Review: first hunk of the previous agent turn")
  map("n", "]f", function() next_file(true) end, "Review: next file")
  map("n", "[f", function() next_file(false) end, "Review: previous file")
  map("n", "]t", function() next_thread(true) end, "Review: open the next thread")
  map("n", "[t", function() next_thread(false) end, "Review: open the previous thread")
  map("n", "gs", side_by_side, "Review: the base side by side, in diff mode")
  map("n", "zR", fold_key("zR", "Whole file. zM folds back to the diff."), "Review: the whole file")
  map("n", "zM", fold_key("zM"), "Review: fold unchanged lines")
  map("n", "zo", fold_key("zo"), "Review: open the fold")
  map("n", "zc", fold_key("zc"), "Review: close the fold")
  map("n", "za", fold_key("za"), "Review: toggle the fold")
  map("n", "<leader>rv", function() toggle_viewed() end, "Review: toggle viewed on the hunk")
  map("n", "<leader>rs", stage, "Review: stage or unstage the hunk")
  map("n", "<leader>rx", revert, "Review: revert the hunk in the buffer")
  map("n", "<leader>rc", function() comment(false) end, "Review: comment on the line, or reply to the open thread")
  map("x", "<leader>rc", function() comment(true) end, "Review: comment on the selected lines")
  map("n", "<leader>rf", ask_agents("fix"), "Review: fix pending comments with an agent")
  map("n", "<leader>re", edit, "Review: edit your pending comment")
  map("n", "<leader>rd", delete, "Review: delete your pending comment")
  map("n", "<leader>ro", on_thread("expand"), "Review: expand or collapse the open thread")
  map("n", "<leader>rO", on_thread("show_all"), "Review: show the open thread over the pane")
  map("n", "<leader>ry", on_draft("accept"), "Review: accept the open draft")
  map("n", "<leader>rn", on_draft("dismiss"), "Review: dismiss the open draft")
  map("n", "<leader>rp", function() apply() end, "Review: apply the open thread's suggestion to the buffer")
  map("n", "<leader>rr", ask_agents("review_agent"), "Review: review with an agent")
  map("n", "<leader>ra", function() ask(false) end, "Review: ask an agent about the line")
  map("x", "<leader>ra", function() ask(true) end, "Review: ask an agent about the selected lines")

  api.nvim_create_autocmd("CursorMoved", {
    group = group,
    buffer = buf,
    callback = function()
      refresh(buf)
    end,
  })
end

api.nvim_create_autocmd("BufWinEnter", {
  group = group,
  callback = function(event)
    local win = api.nvim_get_current_win()
    local state = buffers[event.buf]
    if state then
      apply_window(win, state)
    else
      restore_window(win)
    end
  end,
})

api.nvim_create_autocmd("BufWipeout", {
  group = group,
  callback = function(event)
    buffers[event.buf] = nil
    for name, slot in pairs(slots) do
      if slot.buf == event.buf then
        slots[name] = nil
      end
    end
  end,
})

-- The runtime's calls ----------------------------------------------------------------------

-- The pick sends back the call's purpose and question: the runtime keeps neither.
local function agents(data)
  local key = data.key
  -- A new reviewer first: a fresh session judges a change more fairly than its author.
  local items = vim.list_extend(vim.list_extend({}, data.reviewers or {}), data.rows or {})
  if #(data.providers or {}) > 0 then
    items[#items + 1] = "new"
  end

  local title = data.title or "Agents"
  local left_out = data.left_out or 0
  if left_out > 0 then
    title = title .. (left_out == 1 and " · 1 agent in another worktree is not listed" or (" · %d agents in other worktrees are not listed"):format(left_out))
  end

  vim.ui.select(items, {
    prompt = title,
    format_item = function(item)
      if item == "new" then
        return "New agent…"
      elseif item.label then
        return item.label
      end

      local parts = { item.provider, "pane " .. tostring(item.pane), item.status, item.worktree }
      parts[#parts + 1] = item.busy and "busy · the prompt would land mid-turn" or item.last_event
      return table.concat(vim.tbl_filter(function(part)
        return part ~= nil and part ~= ""
      end, parts), " · ")
    end,
  }, function(item)
    if item == nil then
      return
    end

    if item == "new" then
      vim.ui.select(data.providers or {}, { prompt = "New agent…" }, function(provider)
        if provider then
          send({ op = "new_agent", key = key, provider = provider, purpose = data.purpose, ask = data.ask })
        end
      end)
    elseif item.label then
      send({ op = "new_reviewer", key = key, provider = item.provider })
    elseif item.busy then
      notify(item.provider .. " · pane " .. tostring(item.pane) .. " is busy: the prompt would land mid-turn.", warn)
    else
      send({ op = "send", key = key, pane = item.pane, generation = item.generation, purpose = data.purpose, ask = data.ask })
    end
  end)
end

local function action(data)
  local state, review, buf = current()
  if not state then
    return
  end

  if data.slot == "hunk" then
    for _, hunk in ipairs(state.hunks) do
      if hunk.index == tonumber(data.id) and data.action == "toggle_viewed" then
        jump(span(buf, hunk))
        toggle_viewed(hunk)
      end
    end

    return
  end

  local thread = thread_of(state, data.id)
  if not thread then
    return
  end

  open_thread(state, review, thread)
  local run = ({
    reply = function()
      comment(false)
    end,
    edit = edit,
    delete = delete,
    expand = on_thread("expand"),
    show_all = on_thread("show_all"),
    accept = on_draft("accept"),
    dismiss = on_draft("dismiss"),
    apply = function()
      apply(data.id)
    end,
  })[data.action]
  if run then
    run()
  end
end

local levels = { info = info, warn = warn, error = vim.log.levels.ERROR }

api.nvim_create_autocmd({ "BufEnter", "TabEnter" }, {
  group = group,
  callback = function(event)
    ask_file(event.buf)
  end,
})

local handlers = {
  open = function(data)
    local summary = data.summary or {}
    data.summary = { hunks = data.hunks or 0, viewed = data.viewed or 0, pending = data.pending or 0, evidence = summary.evidence, partial = summary.partial }
    data.tabs = reviews[data.key] and reviews[data.key].tabs or {}
    reviews[data.key] = data
    latest = data.key
    if not data.path then
      return
    end

    opening = true
    local opened, buf = pcall(function()
      for _, file in ipairs(data.files or {}) do
        open_file(data, file.path)
      end

      return open_file(data, data.path)
    end)
    opening = false
    if not opened then
      notify(buf, error)
      return
    end

    active_buf, active_key = buf, data.key
    if buffers[buf] and buffers[buf].key == data.key and data.line then
      jump(data.line)
    else
      waiting[buf] = data.line
    end
  end,
  file = function(data)
    local review = reviews[data.key]
    local buf = review and buffer_of(review, data.path)
    if not buf then
      return
    end

    if review.readonly then
      if not load_snapshot(buf, review, data.path, data.head, data.status) then
        return
      end

      if vim.bo[buf].filetype == "" then
        vim.bo[buf].filetype = vim.filetype.match({ filename = vim.b[buf].telar_review_path, buf = buf }) or ""
      end
    end

    place(buf, data)
  end,
  summary = function(data)
    local review = reviews[data.key or latest]
    if not review then
      return
    end

    -- The summary of a review read whole lists its files again, in the lens's order.
    review.summary = data
    review.files = data.files or review.files
    for buf, state in pairs(buffers) do
      if state.key == review.key then
        refresh(buf)
      end
    end
  end,
  notify = function(data)
    notify(data.message, levels[data.level] or info)
  end,
  agents = agents,
  measured = function(data)
    local name = (data.slot == "hunk" and "TelarReviewHunk_" or "TelarReviewSlot_") .. tostring(data.id)
    local slot = slots[name]
    if not slot or not api.nvim_buf_is_valid(slot.buf) then
      return
    end

    put_slot(name, slot, data.rows)
    if slot.thread then
      heights[slot.thread] = { rows = data.rows, sig = slot.sig }
    end
  end,
  action = action,
}

-- One call of the runtime: a JSON object whose `kind` says what it carries.
function M.receive(json)
  local decoded, data = pcall(vim.json.decode, json, { luanil = { object = true, array = true } })
  local handler = decoded and type(data) == "table" and handlers[data.kind]
  if handler then
    handler(data)
  end
end

-- What `:Telar export` posts: the comments the person wrote and the drafts they accepted, as
-- GitHub review comments on the lines they hold, global ones as the review's body. No `event`:
-- the review stays pending on GitHub until the person submits it there.
function M.exported(set)
  local body, comments = {}, {}
  for _, comment in ipairs(set.comments or {}) do
    local approved = comment.state == "accepted" or (comment.author == "you" and (comment.state == "pending" or comment.state == "sent"))
    if approved and (comment.parent or 0) == 0 then
      if comment.path == "" then
        body[#body + 1] = comment.source
      elseif (comment.from or 0) > 0 then
        local entry = { path = comment.path, line = comment.to, side = "RIGHT", body = comment.source }
        if comment.from < comment.to then
          entry.start_line, entry.start_side = comment.from, "RIGHT"
        end

        comments[#comments + 1] = entry
      end
    end
  end

  local payload = { comments = comments }
  if #body > 0 then
    payload.body = table.concat(body, "\n\n")
  end

  return payload, #body + #comments
end

-- `:Telar export`: the review of pull request N, posted to it through `gh` as a pending review.
-- shortcut: GitHub places each comment on the pull request's latest head, not the one reviewed;
-- pass `commit_id` once the change set carries its head.
function M.export()
  local review = latest and reviews[latest]
  local number = review and (review.label or ""):match("^pr:(%d+)$")
  if not number then
    notify("Only the review of a pull request (pr:N) exports to GitHub.", warn)
    return
  end

  local function failed(what, result)
    notify(what .. ": " .. (vim.split(vim.trim(result.stderr or ""), "\n")[1] or ""), vim.log.levels.ERROR)
  end

  vim.system({ require("telar").bin(), "review", "--json", review.label }, { cwd = review.root, text = true }, vim.schedule_wrap(function(read)
    local decoded, set = pcall(vim.json.decode, read.stdout or "", { luanil = { object = true, array = true } })
    if read.code ~= 0 or not decoded or type(set) ~= "table" then
      return failed("Could not read the review", read)
    end

    local payload, count = M.exported(set)
    if count == 0 then
      return notify("Nothing to export: no comment of yours and no draft you accepted.", info)
    end

    local started, error = pcall(vim.system, { "gh", "api", "--method", "POST", ("repos/{owner}/{repo}/pulls/%s/reviews"):format(number), "--input", "-" }, { cwd = review.root, stdin = vim.json.encode(payload), text = true }, vim.schedule_wrap(function(posted)
      if posted.code ~= 0 then
        return failed("gh could not export the review", posted)
      end

      notify(("Exported %d comments to pull request #%s as a pending review: submit it on GitHub."):format(count, number), info)
    end))
    if not started then
      failed("gh could not start", { stderr = tostring(error) })
    end
  end))
end

-- `:Telar review [SOURCE]`.
function M.open(source)
  send({ op = "open", source = source or "", cwd = vim.fn.getcwd() })
end

return M
