-- Review mode: the diff of a change set drawn on the real buffers. The runtime owns the change
-- set and calls `receive` with one JSON object per call; this module places marks, virtual
-- lines and folds, marks each thread in the sign column, where the window finds it to draw the
-- thread beside the code, and sends what the keys ask for. The contract is
-- src/runtime/resources/review/README.md, "The editor's side".
local M = {}

local api = vim.api
local ns = api.nvim_create_namespace("telar_review")
-- The threads' marks, placed again on their own when the open thread changes.
local threads_ns = api.nvim_create_namespace("telar_review_threads")
local group = api.nvim_create_augroup("TelarReview", { clear = true })
local info, warn = vim.log.levels.INFO, vim.log.levels.WARN

local most_comment_bytes = 16384
local most_message_bytes = 65536
local context = 3
local folded_run = 6

-- By key: the `open` call, with its summary.
local reviews = {}
-- By buffer: what was placed in it.
local buffers = {}
local latest = nil
-- By buffer: where to put the cursor once its `file` places it: a line an `open` asked for, or
-- `first`, `last` or `unseen` hunk when a key went to another file.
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

-- The thread groups made so far, by name, with the kind each is painted as: a theme clears them.
local thread_kinds = {}
local thread_colors = {}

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
  local accent = hex(c and c.accent.primary) or color_of("Function", "fg") or 0x8080ff
  local warning = hex(c and c.states.warn) or color_of("DiagnosticWarn", "fg") or 0xc0a040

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

  -- A hunk's viewed mark in the sign column, and what the fold above it says of it.
  set(0, "TelarReviewUnseen", { fg = accent })
  set(0, "TelarReviewViewed", { fg = green })
  set(0, "TelarReviewSymbol", { fg = accent, italic = true })
  -- The open thread's lines, and the label at the end of a thread's last line.
  set(0, "TelarReviewOpen", { bg = blend(accent, bg, 0.16) })
  set(0, "TelarReviewChip", { fg = subtext, bg = blend(subtext or accent, bg, 0.12) })
  set(0, "TelarReviewChipBlocker", { fg = red, bg = blend(red, bg, 0.14) })

  -- A thread's sign: a blocker, should fix, the person's own, an agent's, or settled; while an
  -- agent holds it, at work, waiting for the person, or done with lines changed.
  thread_colors = { blocker = red, warning = warning, you = accent, agent = warning, done = subtext, working = accent, waiting = warning, changed = green }
  for name, kind in pairs(thread_kinds) do
    set(0, name, { fg = thread_colors[kind] })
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

-- Folds and status ---------------------------------------------------------------------------

-- A fold says how many lines it holds and, of the hunk under it, what a header said: the symbol
-- it is in, where it is among the review's hunks, the agent turn that wrote it and its move.
function _G.TelarReviewFoldText()
  local from, to = vim.v.foldstart, vim.v.foldend
  local state = buffers[api.nvim_get_current_buf()]
  local spaced = state and state.whitespace and state.whitespace[from]
  local text = ("⋯ %d unchanged lines"):format(to - from + 1)
  if spaced then
    text = text .. (" · %d %s only whitespace"):format(spaced, spaced == 1 and "hunk changes" or "hunks change")
  end

  local chunks = { { text, "TelarReviewFold" } }
  local hunk = state and state.after and state.after[from]
  if not hunk then
    return chunks
  end

  local symbol = state.symbols and state.symbols[hunk.id]
  if symbol then
    chunks[#chunks + 1] = { " · ", "TelarReviewFold" }
    chunks[#chunks + 1] = { symbol, "TelarReviewSymbol" }
  end

  local review = reviews[state.key]
  local summary = review and review.summary or {}
  local parts = { ("hunk %d of %s"):format(hunk.index, summary.partial and "…" or tostring(summary.hunks or "…")) }
  parts[#parts + 1] = hunk.turn and ("t" .. hunk.turn) or nil
  local move = hunk.moves and hunk.moves[1]
  if move then
    parts[#parts + 1] = (move.removed and "moved to %s:%d" or "moved from %s:%d"):format(move.path, move.line)
  end

  chunks[#chunks + 1] = { " · " .. table.concat(parts, " · "), "TelarReviewFold" }
  return chunks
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

-- Scrolled by screen rows, a removed line or a fold never jumps away whole; two signs fit a
-- thread's beside a hunk's, in a column as wide whatever the lines on screen hold.
local fold_options = { "foldmethod", "foldminlines", "foldtext", "foldenable", "foldlevel", "smoothscroll", "signcolumn" }
local review_options = { foldmethod = "manual", foldminlines = 0, foldtext = "v:lua.TelarReviewFoldText()", foldenable = true, foldlevel = 0, smoothscroll = true, signcolumn = "yes:2" }

local function set_options(win)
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
end

local function apply_window(win, state)
  set_options(win)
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

-- Where a hunk is now: its mark follows the edits above it.
local function span(buf, hunk)
  local mark = api.nvim_buf_get_extmark_by_id(buf, ns, hunk.index, {})
  local top = mark[1] and mark[1] + 1 or hunk.top
  return top, top + hunk.bottom - hunk.top
end

-- What the runtime last said of each agent, by pane: its generation, provider, status, why it
-- is blocked, its last event, and since when, by vim.uv.now(), it has held that status.
local live = {}

-- What the agent a request went to does with it: working, waiting for the person, or done
-- with hunks changed; nil once it is done with none, or gone. `sent` is a thread's `agent` or
-- one of the review's `requests`.
local function work_of(sent)
  if not sent then
    return nil
  elseif sent.ended then
    return sent.changed > 0 and "changed" or nil
  end

  local agent = live[sent.pane]
  if not agent or agent.generation ~= sent.generation then
    return nil
  end

  return agent.status == "blocked" and "waiting" or "working"
end

-- What a thread's label says of its agent: `claude working`, `claude waits for permission`,
-- `claude changed 2 hunks`.
local waits = { permission = " waits for permission", question = " has a question" }

local function work_words(sent, work)
  local agent = live[sent.pane] or {}
  local who = agent.provider or "agent"
  if work == "changed" then
    return ("%s changed %d hunk%s"):format(who, sent.changed, sent.changed == 1 and "" or "s")
  elseif work == "waiting" then
    return who .. (waits[agent.blocked] or " waits for you")
  end

  return who .. (sent.asked and " is writing…" or " working")
end

-- The request of the review the person waits on most, for the status line: one waiting for
-- them, then one at work, then one done with hunks to review; with how many more there are.
local work_rank = { waiting = 1, working = 2, changed = 3 }

local function review_work(summary)
  local best, kind, more = nil, nil, 0
  for _, request in ipairs(summary.requests or {}) do
    local work = work_of(request)
    if work then
      more = more + 1
      if not best or work_rank[work] < work_rank[kind] then
        best, kind = request, work
      end
    end
  end

  if not best then
    return nil
  end

  local agent = live[best.pane] or {}
  return { kind = kind, pane = best.pane, provider = agent.provider or "agent", purpose = best.purpose, since = agent.since, blocked = agent.blocked, changed = best.changed, others = more - 1 }
end

-- Once a second while an agent works on a request of a review shown, for the status line's clock.
local clock = vim.uv.new_timer()
local ticking = false

local function tick()
  local working = false
  for _, state in pairs(buffers) do
    local work = state.status and state.status.work
    working = working or (work ~= nil and work.kind ~= "changed")
  end

  if working ~= ticking then
    ticking = working
    if working then
      clock:start(1000, 1000, vim.schedule_wrap(function()
        vim.cmd.redrawstatus()
      end))
    else
      clock:stop()
    end
  end
end

local function refresh(buf)
  local state = buffers[buf]
  local review = state and reviews[state.key]
  if not review then
    return
  end

  local win = vim.fn.bufwinid(buf)
  local line = win ~= -1 and api.nvim_win_get_cursor(win)[1] or 1
  local under = state.hunks[1]
  for _, hunk in ipairs(state.hunks) do
    if span(buf, hunk) > line then
      break
    end

    under = hunk
  end

  local index = under and under.index or 0

  local closed = 0
  if win ~= -1 then
    api.nvim_win_call(win, function()
      for _, fold in ipairs(state.folds) do
        closed = closed + (vim.fn.foldclosed(fold[1]) ~= -1 and 1 or 0)
      end
    end)
  end

  local summary = review.summary
  local symbol = under and state.symbols and state.symbols[under.id]
  local status = { hunk = index, symbol = symbol, hunks = summary.hunks, viewed = summary.viewed, pending = summary.pending, folds_closed = closed, folds = #state.folds, evidence = summary.evidence, partial = summary.partial, work = review_work(summary) }
  if not vim.deep_equal(status, state.status) then
    state.status = status
    vim.b[buf].telar_review = status
    vim.cmd.redrawstatus()
    tick()
  end
end

-- Placing a file ---------------------------------------------------------------------------

local map_keys
local draw_panel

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

-- How a thread's sign is painted: settled, a blocker, should fix, the person's own or an agent's.
local settled = { accepted = true, dismissed = true, applied = true, outdated = true, resolved = true }

local function kind_of(thread)
  local work = thread.state ~= "resolved" and work_of(thread.agent)
  if work then
    return work
  elseif settled[thread.state] then
    return "done"
  end

  return thread.severity == "blocker" and "blocker" or thread.severity == "should fix" and "warning" or thread.author == "you" and "you" or "agent"
end

local work_signs = { working = "◌", waiting = "▲", changed = "✎" }

-- Each thread in the sign column of its lines, ◆ on the first and │ on the rest, in a group of
-- its own: the runtime finds those cells in the grid and the window draws the thread beside
-- them, in no row of the buffer's. The last line ends with who wrote it, and the open thread's
-- lines are tinted.
local function mark_threads(buf, state)
  api.nvim_buf_clear_namespace(buf, threads_ns, 0, -1)
  local count = api.nvim_buf_line_count(buf)
  for _, thread in ipairs(state.threads or {}) do
    local name = "TelarReviewSlot_" .. thread.id
    local kind = kind_of(thread)
    if thread_kinds[name] ~= kind then
      thread_kinds[name] = kind
      api.nvim_set_hl(0, name, { fg = thread_colors[kind] })
    end

    local from = math.min(math.max(thread.from, 1), count)
    local to = math.min(math.max(thread.to, from), count)
    local open = state.open == thread.id or nil
    for line = from, to do
      api.nvim_buf_set_extmark(buf, threads_ns, line - 1, 0, {
        sign_text = line == from and (work_signs[kind] or "◆") or "│",
        sign_hl_group = name,
        line_hl_group = open and "TelarReviewOpen",
        priority = 5000,
      })
    end

    local label = { thread.author }
    label[#label + 1] = thread.severity
    label[#label + 1] = thread.state == "resolved" and "resolved" or nil
    label[#label + 1] = work_signs[kind] and work_words(thread.agent, kind) or nil
    label[#label + 1] = #thread.replies > 0 and tostring(#thread.replies) .. (#thread.replies == 1 and " reply" or " replies") or nil
    api.nvim_buf_set_extmark(buf, threads_ns, to - 1, 0, {
      virt_text = { { " " .. table.concat(label, " · ") .. " ", kind == "blocker" and "TelarReviewChipBlocker" or "TelarReviewChip" } },
      virt_text_pos = "eol",
    })
  end
end

-- The line a key that went to another file puts the cursor on, once it is placed.
local function target_of(buf, state, where)
  local hunks = state.hunks
  if where == "unseen" then
    for _, hunk in ipairs(hunks) do
      if not hunk.viewed then
        return (span(buf, hunk))
      end
    end
  end

  local hunk = where == "last" and hunks[#hunks] or hunks[1]
  return hunk and (span(buf, hunk))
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

  api.nvim_buf_clear_namespace(buf, ns, 0, -1)

  -- The review's sign column first: the removed lines draw a gutter as wide as the window's.
  for _, window in ipairs(vim.fn.win_findbuf(buf)) do
    set_options(window)
  end

  local count = api.nvim_buf_line_count(buf)
  local win = vim.fn.bufwinid(buf)
  -- shortcut: the removed lines' sign and gutter are sized for the first window showing the
  -- buffer; another window with other number or sign columns misaligns them until placed again.
  local textoff = win ~= -1 and vim.fn.getwininfo(win)[1].textoff or 0
  local indent = textoff > 0 and (" "):rep(textoff) or nil
  local prefix = textoff > 0 and { { "▎", "TelarReviewRemovedSign" }, { (" "):rep(textoff - 1), "TelarReviewRemoved" } } or {}
  local moved_prefix = textoff > 0 and { { "▎", "TelarReviewMovedSign" }, { (" "):rep(textoff - 1), "TelarReviewMoved" } } or {}
  local old = parse_base(base_of(buf, hunks), buf)

  local threads, by_id = {}, {}
  for _, comment in ipairs(data.comments or {}) do
    by_id[comment.id] = comment
    comment.replies = {}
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

  -- A hunk's mark takes its index as its id, so it is placed before the marks Neovim numbers.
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

      local placed = { virt_lines = #rows > 0 and rows or nil, virt_lines_above = above, virt_lines_leftcol = indent ~= nil }
      if number == 1 then
        -- The hunk's first line says in the sign column whether it was viewed; a click on it
        -- toggles it.
        placed.id = hunk.index
        placed.sign_text = hunk.viewed and "✓" or "○"
        placed.sign_hl_group = hunk.viewed and "TelarReviewViewed" or "TelarReviewUnseen"
        placed.priority = 20
        api.nvim_buf_set_extmark(buf, ns, line - 1, 0, placed)
      elseif #rows > 0 then
        marks[#marks + 1] = { line - 1, 0, placed }
      end

      for index = run.first + run.removed, run.first + run.removed + run.added - 1 do
        local row = new_at[index] - 1
        if row < count then
          marks[#marks + 1] = { row, 0, { line_hl_group = "TelarReviewAdded", sign_text = "▎", sign_hl_group = "TelarReviewAddedSign", priority = 10 } }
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

  mark_threads(buf, state)
  state.symbols = symbols_of(buf, hunks)
  state.whitespace = {}
  state.folds = folds_of(hunks, count, state.whitespace)
  -- The hunk under each fold, which the fold's text tells of.
  state.after = {}
  for _, fold in ipairs(state.folds) do
    for _, hunk in ipairs(hunks) do
      if not hunk.whitespace and hunk.top > fold[2] then
        state.after[fold[1]] = hunk
        break
      end
    end
  end

  review.summary = data.summary or review.summary

  local line = waiting[buf]
  waiting[buf] = nil
  if type(line) == "string" then
    line = target_of(buf, state, line)
  elseif first and not line then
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

  refresh(buf)
  draw_panel()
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

local function review_buffer(review, path)
  local buf = vim.fn.bufadd(buffer_name(review, path))

  if review.readonly and not vim.b[buf].telar_review_path then
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].swapfile = false
    vim.bo[buf].modifiable = false
    vim.b[buf].telar_review_path = vim.fs.joinpath(review.root, path)
  end

  vim.b[buf].telar_review_file = { key = review.key, path = path }
  vim.bo[buf].buflisted = true
  return buf
end

-- Only the file on screen needs its hunks and cards. Entering a buffer again also tells the
-- runtime which file is on screen now.
local function ask_file(buf)
  if opening then
    return
  end

  local file = vim.b[buf].telar_review_file
  local review = reviews[file and file.key or latest]
  local path
  if review and review.readonly then
    path = file and file.path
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

-- Shows file `path` of the review in the window, with the cursor on its `where` hunk (`first`,
-- `last` or `unseen`): at once when it was placed, else once its `file` places it.
local function go_file(review, path, where)
  local buf = review_buffer(review, path)
  latest = review.key
  vim.cmd("hide buffer " .. buf)
  local placed = buffers[buf]
  local line = placed and target_of(buf, placed, where)
  if line then
    jump(line)
  elseif not placed then
    waiting[buf] = where
  end

  ask_file(buf)
end

-- The next or previous file of the review with hunks, past the folded ones, from the one shown;
-- with `unseen`, the next one with a hunk not viewed, round to the first.
local function file_after(review, path, forward, unseen)
  local files, at = review.files or {}, nil
  for index, file in ipairs(files) do
    at = file.path == path and index or at
  end

  local start = at or (forward and 0 or #files + 1)
  for step = 1, #files do
    local index = start + (forward and step or -step)
    if unseen then
      index = (index - 1) % #files + 1
    end

    local file = files[index]
    if file == nil then
      return nil
    end

    -- A file a partial review has not read yet counts no hunk: it may have some.
    local hunks = file.hunks or 1
    local left = (file.viewed or 0) < hunks
    if file.path ~= path and not file.folded and hunks > 0 and (left or not unseen) then
      return file
    end
  end
end

-- Past this file's last hunk, `]c` goes on to the next file's first; before its first, `[c` to
-- the previous file's last.
local function next_hunk(forward)
  local state, review, buf = current()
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

  local file = file_after(review, state.path, forward, false)
  if not file then
    notify(forward and "Last hunk of the review." or "First hunk of the review.")
    return
  end

  go_file(review, file.path, forward and "first" or "last")
  notify(file.path)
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
  local file = file_after(review, state.path, forward, false)
  if file == nil then
    notify(forward and "Last file of the review." or "First file of the review.")
    return
  end

  go_file(review, file.path, "unseen")
end

-- After a hunk or a file is viewed: the next hunk not viewed, in this file or the next that has one.
local function next_unseen(state, review, buf, top)
  for _, other in ipairs(state.hunks) do
    local other_top = span(buf, other)
    if other_top > top and not other.viewed then
      jump(other_top)
      return
    end
  end

  local file = file_after(review, state.path, true, true)
  if not file then
    notify("Every hunk of the review is viewed.")
    return
  end

  go_file(review, file.path, "unseen")
  notify(file.path)
end

local function toggle_viewed(hunk)
  local state, review, buf = current()
  hunk = hunk or hunk_under(state, buf)
  if not hunk then
    return
  end

  hunk.viewed = not hunk.viewed
  send({ op = "viewed", key = review.key, path = state.path, id = hunk.id, viewed = hunk.viewed })
  local file = file_of(review, state.path)
  if file then
    file.viewed = math.max(0, (file.viewed or 0) + (hunk.viewed and 1 or -1))
  end

  if hunk.viewed then
    next_unseen(state, review, buf, (span(buf, hunk)))
  end

  draw_panel()
end

-- Every hunk of the file viewed, then on to the next file with one that is not.
local function file_viewed()
  local state, review, buf = current()
  for _, hunk in ipairs(state.hunks) do
    if not hunk.viewed then
      hunk.viewed = true
      send({ op = "viewed", key = review.key, path = state.path, id = hunk.id, viewed = true })
    end
  end

  local file = file_of(review, state.path)
  if file then
    file.viewed = file.hunks
  end

  next_unseen(state, review, buf, math.huge)
  draw_panel()
end

-- The review's files beside the code --------------------------------------------------------

local panel_buf = nil
-- Whether the person last showed the list: a review then opens with it.
local panel_wanted = false
local panel_width = 40
local panel_ns = api.nvim_create_namespace("telar_review_files")
-- The path on each line of the list, and the review it lists.
local panel_rows, panel_key = {}, nil

local function panel_window()
  return panel_buf and api.nvim_buf_is_valid(panel_buf) and vim.fn.bufwinid(panel_buf) or -1
end

-- The window of the tab that shows the review's code, else any other but the list.
local function code_window()
  local other
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    local buf = api.nvim_win_get_buf(win)
    if buf ~= panel_buf and api.nvim_win_get_config(win).relative == "" then
      if vim.b[buf].telar_review_file then
        return win
      end

      other = other or win
    end
  end

  return other
end

-- The end of `path` that fits in `room` columns: a file's name says more than its directories.
local function fit(path, room)
  local width = vim.fn.strdisplaywidth(path)
  if width <= room then
    return path
  end

  return "…" .. vim.fn.strcharpart(path, vim.fn.strchars(path) - math.max(room - 1, 0))
end

function draw_panel()
  local win = panel_window()
  local code = code_window()
  local shown = code and vim.b[api.nvim_win_get_buf(code)].telar_review_file
  local review = reviews[shown and shown.key or latest]
  if win == -1 or not review then
    return
  end

  local summary = review.summary or {}
  local blockers = summary.blockers or {}
  local width = api.nvim_win_get_width(win)
  local lines, marks, rows = {}, {}, {}
  local function add(text, hl)
    lines[#lines + 1] = text
    if hl then
      marks[#marks + 1] = { #lines - 1, 0, { end_col = #text, hl_group = hl } }
    end
  end

  add(" REVIEW " .. (review.label or ""), "Title")
  add((" %d of %d hunks viewed"):format(summary.viewed or 0, summary.hunks or 0), "TelarReviewFold")
  local last
  for _, file in ipairs(review.files or {}) do
    local group = file.flags and "flagged" or file.group or "code"
    if group ~= last then
      last = group
      add("")
      add(" " .. group, "TelarReviewFold")
    end

    local hunks = file.hunks
    local done = hunks and hunks > 0 and (file.viewed or 0) >= hunks
    local current = shown and shown.key == review.key and shown.path == file.path
    local mark = (file.folded or file.binary) and "·" or done and "✓" or "○"
    local count = file.folded and "folded" or file.binary and "binary" or hunks and ("%d/%d"):format(file.viewed or 0, hunks) or "…"
    local flags = file.flags and (file.flags .. " ") or ""
    local blocker = (blockers[file.path] or 0) > 0 and ("◆" .. blockers[file.path] .. " ") or ""
    local suffix = flags .. blocker .. count .. " "
    local prefix = (current and "▸" or " ") .. mark .. " "
    local name = fit(file.path, width - vim.fn.strdisplaywidth(prefix) - vim.fn.strdisplaywidth(suffix) - 1)
    local gap = math.max(1, width - vim.fn.strdisplaywidth(prefix .. name .. suffix))
    local text = prefix .. name .. (" "):rep(gap) .. suffix
    add(text)
    rows[#lines] = file.path

    local row, at = #lines - 1, #prefix
    if current then
      marks[#marks + 1] = { row, 0, { line_hl_group = "TelarReviewOpen" } }
    end

    marks[#marks + 1] = { row, #(current and "▸" or " "), { end_col = at - 1, hl_group = done and "TelarReviewViewed" or "TelarReviewUnseen" } }
    if done and not current then
      marks[#marks + 1] = { row, at, { end_col = at + #name, hl_group = "TelarReviewFold" } }
    end

    local tail = #text - #suffix
    if #flags > 0 then
      marks[#marks + 1] = { row, tail, { end_col = tail + #flags - 1, hl_group = "TelarReviewChip" } }
    end

    if #blocker > 0 then
      marks[#marks + 1] = { row, tail + #flags, { end_col = tail + #flags + #blocker - 1, hl_group = "TelarReviewChipBlocker" } }
    end
  end

  panel_rows, panel_key = rows, review.key
  vim.bo[panel_buf].modifiable = true
  api.nvim_buf_set_lines(panel_buf, 0, -1, false, lines)
  vim.bo[panel_buf].modifiable = false
  api.nvim_buf_clear_namespace(panel_buf, panel_ns, 0, -1)
  for _, mark in ipairs(marks) do
    api.nvim_buf_set_extmark(panel_buf, panel_ns, mark[1], mark[2], mark[3])
  end
end

-- The file on the list's line, in the review's window, at its first hunk not viewed.
local function open_row()
  local path = panel_rows[api.nvim_win_get_cursor(0)[1]]
  local review = reviews[panel_key]
  if not path or not review then
    return
  end

  local code = code_window()
  if not code then
    vim.cmd("rightbelow vsplit")
    vim.wo.winfixbuf = false
    code = api.nvim_get_current_win()
    api.nvim_win_set_width(panel_window(), panel_width)
  end

  api.nvim_set_current_win(code)
  go_file(review, path, "unseen")
  draw_panel()
end

local toggle_panel

local function open_panel()
  if panel_window() ~= -1 then
    return
  end

  if not (panel_buf and api.nvim_buf_is_valid(panel_buf)) then
    panel_buf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_name(panel_buf, "telar-review://files")
    vim.bo[panel_buf].filetype = "telar-review-files"
    vim.bo[panel_buf].bufhidden = "hide"
    vim.bo[panel_buf].modifiable = false
    local function map(lhs, fn, desc)
      vim.keymap.set("n", lhs, fn, { buffer = panel_buf, desc = desc, silent = true })
    end

    map("<CR>", open_row, "Review: open the file")
    map("<LeftRelease>", open_row, "Review: open the file")
    map("q", function() toggle_panel() end, "Review: hide the list of files")
    map("<leader>rl", function() toggle_panel() end, "Review: hide the list of files")
  end

  local win = api.nvim_open_win(panel_buf, false, { split = "left", win = -1, width = panel_width })
  for name, value in pairs({ number = false, relativenumber = false, signcolumn = "no", foldcolumn = "0", wrap = false, cursorline = true, winfixwidth = true, winfixbuf = true, list = false, spell = false }) do
    api.nvim_set_option_value(name, value, { scope = "local", win = win })
  end

  draw_panel()
end

-- `<leader>rl`: the list of the review's files beside the code, shown or hidden.
function toggle_panel()
  local win = panel_window()
  panel_wanted = win == -1
  if win == -1 then
    open_panel()
  elseif not pcall(api.nvim_win_close, win, false) then
    notify("The list is the last window.")
  end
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

-- The window draws the open thread whole beside the code, the others in brief.
local function open_thread(state, review, thread, stay)
  if not stay then
    jump(thread.to)
  end

  if state.open ~= thread.id then
    state.open = thread.id
    mark_threads(api.nvim_get_current_buf(), state)
    send({ op = "open_thread", key = review.key, id = thread.id })
  end
end

-- The cursor on a thread's lines opens it.
local function follow_thread(buf)
  local state = buffers[buf]
  local review = state and reviews[state.key]
  if not review or api.nvim_get_current_buf() ~= buf then
    return
  end

  local line = api.nvim_win_get_cursor(0)[1]
  for _, thread in ipairs(state.threads or {}) do
    if line >= thread.from and line <= thread.to then
      open_thread(state, review, thread, true)
      return
    end
  end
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

-- Closes the open thread, whose request is done, or opens a resolved one again as pending; the
-- runtime refuses a draft, which is accepted or dismissed.
local function resolve(op)
  local state, review = current()
  local thread = state and state.open and thread_of(state, state.open)
  if not thread then
    return notify("No open thread. ]t opens the next one.")
  end

  send({ op = op or (thread.state == "resolved" and "reopen" or "resolve"), key = review.key, id = thread.id })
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

-- A click in the sign column: on a hunk's first line it toggles the hunk viewed, on a thread's
-- lines it opens the thread; anywhere else it is a click. An expr mapping cannot move the cursor,
-- so what it does is scheduled.
local function click()
  local mouse = vim.fn.getmousepos()
  local win = mouse.winid
  local state = win ~= 0 and buffers[api.nvim_win_get_buf(win)]
  local info = state and vim.fn.getwininfo(win)[1]
  if not state or mouse.line == 0 or mouse.wincol > info.textoff then
    return "<LeftMouse>"
  end

  local buf = api.nvim_win_get_buf(win)
  for _, hunk in ipairs(state.hunks) do
    if span(buf, hunk) == mouse.line then
      vim.schedule(function()
        api.nvim_set_current_win(win)
        jump(mouse.line)
        toggle_viewed(hunk)
      end)
      return ""
    end
  end

  for _, thread in ipairs(state.threads or {}) do
    if mouse.line >= thread.from and mouse.line <= thread.to then
      vim.schedule(function()
        api.nvim_set_current_win(win)
        open_thread(state, reviews[state.key], thread)
      end)
      return ""
    end
  end

  return "<LeftMouse>"
end

-- Goes to the pane of the open thread's agent, else of the request the status line shows.
local function go_to_agent()
  local state = current()
  local thread = state and state.open and thread_of(state, state.open)
  local work = state and state.status and state.status.work
  local pane = thread and thread.agent and thread.agent.pane or work and work.pane
  if not pane then
    return notify("No agent holds the open thread or a request of this review.")
  end

  vim.rpcnotify(vim.g.telar_channel, "telar_focus", pane)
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
  map("n", "<leader>rV", file_viewed, "Review: mark the whole file viewed")
  map("n", "<leader>rl", function() toggle_panel() end, "Review: show or hide the list of files")
  map("n", "<leader>rs", stage, "Review: stage or unstage the hunk")
  map("n", "<leader>rx", revert, "Review: revert the hunk in the buffer")
  map("n", "<leader>rc", function() comment(false) end, "Review: comment on the line, or reply to the open thread")
  map("x", "<leader>rc", function() comment(true) end, "Review: comment on the selected lines")
  map("n", "<leader>rf", ask_agents("fix"), "Review: fix pending comments with an agent")
  map("n", "<leader>re", edit, "Review: edit your pending comment")
  map("n", "<leader>rd", delete, "Review: delete your pending comment")
  map("n", "<leader>ry", on_draft("accept"), "Review: accept the open draft")
  map("n", "<leader>rn", on_draft("dismiss"), "Review: dismiss the open draft")
  map("n", "<leader>ro", function() resolve() end, "Review: resolve the open thread, or reopen it")
  map("n", "<leader>rg", go_to_agent, "Review: go to the agent of the open thread")
  map("n", "<leader>rp", function() apply() end, "Review: apply the open thread's suggestion to the buffer")
  map("n", "<leader>rr", ask_agents("review_agent"), "Review: review with an agent")
  map("n", "<leader>ra", function() ask(false) end, "Review: ask an agent about the line")
  map("x", "<leader>ra", function() ask(true) end, "Review: ask an agent about the selected lines")
  -- A click in the sign column of a hunk's first line toggles it viewed; on a thread's, opens it.
  vim.keymap.set("n", "<LeftMouse>", click, { buffer = buf, expr = true, desc = "Review: toggle viewed or open a thread from the sign column" })

  -- A review of commits cannot be written: its keys need no leader.
  local review = reviews[buffers[buf].key]
  if review and review.readonly then
    map("n", "m", function() toggle_viewed() end, "Review: viewed, then the next hunk not viewed")
    map("n", "M", file_viewed, "Review: the whole file viewed, then the next file")
    map("n", "J", function() next_hunk(true) end, "Review: next hunk, into the next file")
    map("n", "K", function() next_hunk(false) end, "Review: previous hunk, into the previous file")
    map("n", "t", function() next_thread(true) end, "Review: open the next thread")
    map("n", "T", function() next_thread(false) end, "Review: open the previous thread")
    map("n", "c", function() comment(false) end, "Review: comment on the line, or reply to the open thread")
    map("x", "c", function() comment(true) end, "Review: comment on the selected lines")
  end

  api.nvim_create_autocmd("CursorMoved", {
    group = group,
    buffer = buf,
    callback = function()
      refresh(buf)
      follow_thread(buf)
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

api.nvim_create_autocmd("BufWinLeave", {
  group = group,
  callback = function(event)
    if api.nvim_get_current_buf() == event.buf then
      restore_window(api.nvim_get_current_win())
    end
  end,
})

api.nvim_create_autocmd("BufWipeout", {
  group = group,
  callback = function(event)
    buffers[event.buf] = nil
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
  local state, review = current()
  if not state then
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
    accept = on_draft("accept"),
    dismiss = on_draft("dismiss"),
    resolve = function()
      resolve("resolve")
    end,
    reopen = function()
      resolve("reopen")
    end,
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
    draw_panel()
  end,
})

-- The runtime tells every editor of every agent when one changes: a thread sent to one shows
-- what it does, and the status line the request the person waits on most.
api.nvim_create_autocmd("User", {
  group = group,
  pattern = "TelarAgents",
  callback = function(event)
    local now, told = vim.uv.now(), {}
    for _, agent in ipairs(type(event.data) == "table" and event.data or {}) do
      local before = live[agent.pane]
      local same = before and before.generation == agent.generation and before.status == agent.status
      -- An agent of no known provider has no name: it is called `agent`.
      told[agent.pane] = { generation = agent.generation, provider = agent.provider ~= "" and agent.provider or nil, status = agent.status, blocked = agent.blocked, event = agent.event, since = same and before.since or now }
    end

    live = told
    for buf, state in pairs(buffers) do
      local review = reviews[state.key]
      if api.nvim_buf_is_valid(buf) and review and review.summary and #(review.summary.requests or {}) > 0 then
        mark_threads(buf, state)
        refresh(buf)
      end
    end
  end,
})

local handlers = {
  open = function(data)
    local summary = data.summary or {}
    data.summary = { hunks = data.hunks or 0, viewed = data.viewed or 0, pending = data.pending or 0, blockers = summary.blockers, requests = summary.requests, evidence = summary.evidence, partial = summary.partial }
    reviews[data.key] = data
    latest = data.key
    if not data.path then
      return
    end

    opening = true
    local opened, buf = pcall(function()
      -- The list of files keeps its buffer: the review opens in the code's window.
      if api.nvim_get_current_win() == panel_window() and code_window() then
        api.nvim_set_current_win(code_window())
      end

      local previous = api.nvim_get_current_buf()
      local empty = api.nvim_buf_get_name(previous) == "" and vim.bo[previous].buftype == "" and not vim.bo[previous].modified
        and vim.fn.undotree().seq_last == 0 and api.nvim_buf_line_count(previous) == 1
        and api.nvim_buf_get_lines(previous, 0, 1, false)[1] == "" and #vim.fn.win_findbuf(previous) == 1

      for _, file in ipairs(data.files or {}) do
        review_buffer(data, file.path)
      end

      local selected = review_buffer(data, data.path)
      vim.cmd("hide buffer " .. selected)
      if empty and previous ~= selected and api.nvim_buf_is_valid(previous) then
        vim.bo[previous].buflisted = false
      end

      return selected
    end)
    opening = false
    if not opened then
      notify(buf, error)
      return
    end

    active_buf, active_key = buf, data.key
    -- A file of the review open here, asked for again: its line, else its first hunk not viewed.
    local state = buffers[buf]
    local line = state and state.key == data.key and (data.line or target_of(buf, state, "unseen"))
    if line then
      jump(line)
    elseif not state or state.key ~= data.key then
      waiting[buf] = data.line
    end

    if panel_wanted then
      open_panel()
    end

    draw_panel()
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

    draw_panel()
  end,
  notify = function(data)
    notify(data.message, levels[data.level] or info)
  end,
  agents = agents,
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

-- The open pull requests `gh pr list --json` gave, as the choices of a picker: those that wait
-- for a review first, drafts last, each with its number, title, author, checks and review.
local failed_checks = { FAILURE = true, ERROR = true, CANCELLED = true, TIMED_OUT = true, ACTION_REQUIRED = true, STARTUP_FAILURE = true }

function M.pull_requests(list)
  local function rank(pull)
    return pull.isDraft and 2 or (pull.reviewDecision == "REVIEW_REQUIRED" or pull.reviewDecision == "") and 0 or 1
  end

  local function checks(pull)
    local rollup = pull.statusCheckRollup or {}
    if #rollup == 0 then
      return nil
    end

    local pending = false
    for _, check in ipairs(rollup) do
      local result = check.conclusion or check.state
      if failed_checks[result] then
        return "✗ checks"
      end

      pending = pending or (check.status ~= nil and check.status ~= "COMPLETED") or result == "PENDING" or result == "EXPECTED"
    end

    return pending and "… checks" or "✓ checks"
  end

  local decisions = { REVIEW_REQUIRED = "review required", APPROVED = "approved", CHANGES_REQUESTED = "changes requested" }
  local items = {}
  for _, pull in ipairs(list) do
    local parts = { ("#%d %s"):format(pull.number, pull.title or ""), pull.author and pull.author.login, checks(pull), pull.isDraft and "draft" or decisions[pull.reviewDecision or ""] }
    items[#items + 1] = { number = pull.number, rank = rank(pull), label = table.concat(vim.tbl_filter(function(part)
      return part ~= nil and part ~= ""
    end, parts), " · ") }
  end

  table.sort(items, function(one, other)
    return one.rank ~= other.rank and one.rank < other.rank or (one.rank == other.rank and one.number > other.number)
  end)
  return items
end

-- `:Telar review pr`: the repository's open pull requests, from gh, one of which is reviewed.
local function pick_pull_request()
  local fields = "number,title,author,isDraft,reviewDecision,statusCheckRollup"
  local started, error = pcall(vim.system, { "gh", "pr", "list", "--state", "open", "--limit", "100", "--json", fields }, { cwd = vim.fn.getcwd(), text = true }, vim.schedule_wrap(function(listed)
    local decoded, list = pcall(vim.json.decode, listed.stdout or "", { luanil = { object = true, array = true } })
    if listed.code ~= 0 or not decoded or type(list) ~= "table" then
      return notify("gh could not list the pull requests: " .. (vim.split(vim.trim(listed.stderr or ""), "\n")[1] or ""), vim.log.levels.ERROR)
    end

    local items = M.pull_requests(list)
    if #items == 0 then
      return notify("No open pull request in this repository.", info)
    end

    vim.ui.select(items, {
      prompt = "Review a pull request",
      format_item = function(item)
        return item.label
      end,
    }, function(item)
      if item then
        send({ op = "open", source = "pr:" .. item.number, cwd = vim.fn.getcwd() })
      end
    end)
  end))
  if not started then
    notify("gh could not start: " .. tostring(error), vim.log.levels.ERROR)
  end
end

-- `:Telar review [SOURCE]`; `pr` alone picks one of the open pull requests.
function M.open(source)
  if source == "pr" then
    return pick_pull_request()
  end

  send({ op = "open", source = source or "", cwd = vim.fn.getcwd() })
end

return M
