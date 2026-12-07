-- telar's own Neovim configuration, the base every editor pane starts on: the runtime names it
-- with `-u`, so the configuration of the user's own Neovim is never read. It installs nothing
-- and fetches nothing: no plugins and no language servers. Text is highlighted by the parsers
-- Neovim ships and the ones telar brings, and, for the other languages, by Neovim's syntax files.
--
-- The user's layer goes over it: ~/.config/telar/editor/init.lua, the directory Neovim runs
-- under (NVIM_APPNAME=telar/editor), so its lua/ and plugin/ load as a configuration's do.
-- What it installs, with vim.pack or lazy.nvim, is its own; its lockfile stays beside it.

vim.g.mapleader = " "
vim.g.maplocalleader = "\\"

local options = {
  number = true,
  relativenumber = false,
  signcolumn = "yes",
  cursorline = true,
  termguicolors = true,
  undofile = true,
  ignorecase = true,
  smartcase = true,
  splitright = true,
  splitbelow = true,
  expandtab = true,
  shiftwidth = 2,
  tabstop = 2,
  scrolloff = 4,
  updatetime = 250,
  timeoutlen = 400,
  wrap = false,
  showmode = false,
  laststatus = 3,
  completeopt = "menu,menuone,noselect",
}

for name, value in pairs(options) do
  vim.o[name] = value
end

-- The status line opens with the mode, where an editor's users look for it: the window writes
-- it in the theme's color for the mode. A line the user's layer sets takes the place of it all.
local modes = {
  n = "NORMAL",
  i = "INSERT",
  v = "VISUAL",
  V = "V-LINE",
  ["\22"] = "V-BLOCK",
  s = "SELECT",
  S = "S-LINE",
  ["\19"] = "S-BLOCK",
  R = "REPLACE",
  c = "COMMAND",
  t = "TERMINAL",
}

function _G.TelarMode()
  local mode = vim.fn.mode(1)
  if mode:sub(1, 2) == "no" then
    return "O-PENDING"
  end

  return modes[mode:sub(1, 1)] or ""
end

-- After the mode, where the file is: its worktree and branch, which the editor's bootstrap reads
-- into vim.b.telar_worktree and vim.b.telar_branch (gitsigns' branch when it runs), and its
-- name, which the window marks with its type's icon, in the color of a warning while it has
-- changes. Then where a review of it is. On the other side, the agent of the worktree that
-- needs the person most, from vim.b.telar_agents; the file's errors and warnings; and where the
-- cursor is. Neovim combines each group named here with StatusLine, so only the dimmed one is
-- telar's, set again with each theme.
local status_group = vim.api.nvim_create_augroup("TelarStatus", { clear = true })

-- The first muted color of the theme that differs from the line's own.
local function dim()
  local function fg(name)
    return vim.api.nvim_get_hl(0, { name = name, link = false }).fg
  end

  local line = fg("StatusLine")
  local muted = vim.iter({ "LineNr", "Comment", "NonText" }):map(fg):find(function(color)
    return color ~= line
  end)
  vim.api.nvim_set_hl(0, "TelarStatusDim", { fg = muted })
end

dim()
vim.api.nvim_create_autocmd("ColorScheme", { group = status_group, callback = dim })
vim.api.nvim_create_autocmd("User", { group = status_group, pattern = "TelarTheme", callback = dim })

-- Counted when they change, not each time the line is drawn: the cursor draws it on every move.
local counts = {}
vim.api.nvim_create_autocmd("DiagnosticChanged", {
  group = status_group,
  callback = function(event)
    local count = vim.diagnostic.count(event.buf)
    counts[event.buf] = { count[vim.diagnostic.severity.ERROR] or 0, count[vim.diagnostic.severity.WARN] or 0 }
    vim.cmd.redrawstatus()
  end,
})
vim.api.nvim_create_autocmd("BufWipeout", {
  group = status_group,
  callback = function(event)
    counts[event.buf] = nil
  end,
})

-- `%` starts an item: a name or a branch shows it doubled.
local function literal(text)
  return (text:gsub("%%", "%%%%"))
end

-- How an agent that asks something of the person shows: its icon, its group and what it says.
local agent_looks = {
  blocked = { "\u{f27a}", "DiagnosticWarn", "needs input" },
  failed = { "\u{f06a}", "DiagnosticError", "failed" },
  done = { "\u{f00c}", "DiagnosticOk", "done" },
  working = { "\u{f1ce}", "DiagnosticInfo", "working" },
}

-- A narrow editor shows less, step by step: first a review's evidence and folds go, then the
-- branch, then the worktree and the agent keep only their icons and a review only its hunk,
-- and last the mode keeps only its letter. Each word says the step it goes at, `drop`, and the
-- one it shortens at, `short`, to `brief`.
local narrowest = 4

local function word(text, group, options)
  options = options or {}
  return { text = text, group = group, drop = options.drop, short = options.short, brief = options.brief }
end

local function review_words(review)
  -- Until the runtime has read every file, the totals are not known.
  local of = review.partial and "…" or review.hunks
  local words = {
    word(("\u{f06e} hunk %d of %s"):format(review.hunk, of), "Directory"),
    word(not review.partial and review.hunks > 0 and review.viewed >= review.hunks and "all viewed" or ("%d of %s viewed"):format(review.viewed, of), "TelarStatusDim", { drop = 3 }),
    word(("%d pending"):format(review.pending), "TelarStatusDim", { drop = 3 }),
  }
  -- The function, class or method the hunk is in, which no header names any more.
  if type(review.symbol) == "string" then
    table.insert(words, 2, word(review.symbol, "TelarStatusDim", { drop = 3 }))
  end

  -- The request the person waits on most: an agent waiting for them, one at work and for how
  -- long, or one done with hunks to review; then how many more.
  local work = review.work
  if type(work) == "table" then
    local more = work.others > 0 and (" +%d"):format(work.others) or ""
    local waits = { permission = " waits for your permission", question = " has a question" }
    local look = nil
    if work.kind == "waiting" then
      look = { "▲ " .. work.provider .. (waits[work.blocked] or " waits for you"), "DiagnosticWarn", "▲" }
    elseif work.kind == "working" then
      local seconds = math.max(0, math.floor((vim.uv.now() - (work.since or vim.uv.now())) / 1000))
      look = { ("● %s · %s · %d:%02d"):format(work.provider, work.purpose, math.floor(seconds / 60), seconds % 60), "DiagnosticInfo", "●" }
    elseif work.kind == "changed" then
      look = { ("✓ %s finished · %d hunk%s to review"):format(work.provider, work.changed, work.changed == 1 and "" or "s"), "DiagnosticOk", "✓" }
    end

    if look then
      -- What the person waits on is the last word cut short.
      table.insert(words, 1, word(look[1] .. more, look[2], { short = narrowest, brief = look[3] .. more }))
    end
  end

  -- The last build or test run in the worktree, and the files changed since it.
  local evidence = review.evidence
  if type(evidence) == "table" then
    words[#words + 1] = word(
      (evidence.exit_code == 0 and "✓ " or "✗ ")
        .. vim.fn.strcharpart(evidence.command, 0, 24)
        .. (evidence.exit_code == 0 and "" or (" exit %d"):format(evidence.exit_code))
        .. (evidence.changed > 0 and ("  %d changed since"):format(evidence.changed) or ""),
      evidence.exit_code == 0 and "DiagnosticOk" or "DiagnosticError",
      { drop = 1 }
    )
  else
    words[#words + 1] = word("no build or test run", "TelarStatusDim", { drop = 1 })
  end
  if review.folds > 0 then
    words[#words + 1] = word(review.folds_closed == 0 and "whole file  zM folds back" or ("%d of %d folds closed  zR whole file"):format(review.folds_closed, review.folds), "TelarStatusDim", { drop = 1 })
  end

  return words
end

-- Where the review of the buffer is, for a user's line: the words telar's line shows of it.
function _G.TelarReview()
  local review = vim.b.telar_review
  if type(review) ~= "table" then
    return ""
  end

  return table.concat(vim.tbl_map(function(item)
    return item.text
  end, review_words(review)), "  ")
end

-- The line's two sides at a step: groups of words, a space between words and two between
-- groups; and its width in cells.
local function draw(sides, step)
  local width, drawn = 0, {}
  for side, groups in ipairs(sides) do
    local texts = {}
    for _, group in ipairs(groups) do
      local words = {}
      for _, item in ipairs(group) do
        if not (item.drop and step >= item.drop) then
          local text = item.short and step >= item.short and item.brief or item.text
          width = width + vim.fn.strdisplaywidth(text) + 1
          words[#words + 1] = item.group and ("%#" .. item.group .. "#" .. literal(text) .. "%*") or literal(text)
        end
      end
      if #words > 0 then
        width = width + 1
        texts[#texts + 1] = (group.before or "") .. table.concat(words, " ") .. (group.after or "")
      end
    end
    drawn[side] = table.concat(texts, "  ")
  end

  return " " .. drawn[1] .. "%<%=" .. drawn[2] .. " ", width
end

function _G.TelarStatus()
  local buffer = vim.api.nvim_get_current_buf()
  local bo = vim.bo[buffer]
  local b = vim.b[buffer]
  local name = vim.api.nvim_buf_get_name(buffer)
  local mode = TelarMode()
  local left, right = {}, {}

  left[#left + 1] = { word(mode, nil, { short = narrowest, brief = mode:sub(1, 1) }) }
  if type(b.telar_worktree) == "string" then
    left[#left + 1] = { word("\u{f0645} " .. b.telar_worktree, nil, { short = 3, brief = "\u{f0645}" }) }
  end
  local branch = b.gitsigns_head or b.telar_branch
  if type(branch) == "string" and branch ~= "" then
    left[#left + 1] = { word("\u{e0a0} " .. branch, "TelarStatusDim", { drop = 2 }) }
  end
  local file = { word(name == "" and "[No Name]" or vim.fn.fnamemodify(name, ":t"), bo.modified and "DiagnosticWarn" or nil) }
  if bo.readonly or not bo.modifiable then
    file[#file + 1] = word("\u{f023}", "TelarStatusDim")
  end
  left[#left + 1] = file
  if type(b.telar_review) == "table" then
    for _, item in ipairs(review_words(b.telar_review)) do
      left[#left + 1] = { item }
    end
  end

  local agents = b.telar_agents
  local look = type(agents) == "table" and agents[1] and agent_looks[agents[1].status]
  if look then
    local others = #agents > 1 and word("+" .. (#agents - 1), "TelarStatusDim") or nil
    right[#right + 1] = {
      before = "%@v:lua.__telar_agent_click@",
      after = "%X",
      -- A provider telar does not know has no name: it is an agent.
      word(look[1] .. " " .. (agents[1].provider ~= "" and agents[1].provider or "agent") .. " " .. look[3], look[2], { short = 3, brief = look[1] }),
      others,
    }
  end
  local count = counts[buffer]
  local problems = {}
  if count and count[1] > 0 then
    problems[#problems + 1] = word("\u{f057} " .. count[1], "DiagnosticError")
  end
  if count and count[2] > 0 then
    problems[#problems + 1] = word("\u{f071} " .. count[2], "DiagnosticWarn")
  end
  right[#right + 1] = problems
  right[#right + 1] = { word(("%d:%d"):format(vim.fn.line("."), vim.fn.virtcol("."))) }

  -- The fullest line that fits the editor's columns: Neovim cuts a longer one before the window
  -- draws it.
  local sides, line, width = { left, right }, nil, nil
  for step = 0, narrowest do
    line, width = draw(sides, step)
    if width <= vim.o.columns - 2 then
      break
    end
  end

  return line
end

vim.o.statusline = "%!v:lua.TelarStatus()"

-- Neovim draws the line again for some changes of mode and not for others, as an operator
-- that waits for its motion.
vim.api.nvim_create_autocmd("ModeChanged", {
  group = status_group,
  command = "redrawstatus",
})

-- The window draws the completion menu: "match 1 of 3" would only come as one more notice.
vim.opt.shortmess:append("c")

-- The window's picker, which the runtime searches for: files, text and buffers; and the notices
-- the editor gave, which the window keeps.
vim.keymap.set("n", "<leader>f", "<Cmd>Telar files<CR>", { desc = "Find files" })
vim.keymap.set("n", "<leader>fe", "<Cmd>Telar explore<CR>", { desc = "Explore files" })
vim.keymap.set("n", "<leader>/", "<Cmd>Telar grep<CR>", { desc = "Search text" })
vim.keymap.set("n", "<leader>b", "<Cmd>Telar buffers<CR>", { desc = "Buffers" })
vim.keymap.set("n", "<leader>n", "<Cmd>Telar messages<CR>", { desc = "Notices" })
vim.keymap.set("n", "<Esc>", "<Cmd>nohlsearch<CR>")

-- The parsers and queries telar brings for the languages Neovim ships none of, after everything
-- else on the runtimepath: a parser the user's layer installs takes their place.
if vim.env.TELAR_EDITOR_RUNTIME and vim.env.TELAR_EDITOR_RUNTIME ~= "" then
  vim.opt.rtp:append(vim.env.TELAR_EDITOR_RUNTIME)
end

-- A language with a parser is highlighted by it; any other keeps its syntax file.
vim.api.nvim_create_autocmd("FileType", {
  group = vim.api.nvim_create_augroup("TelarTreesitter", { clear = true }),
  callback = function(event)
    pcall(vim.treesitter.start, event.buf)
  end,
})

-- Indent guides: a line at each level of a line's indentation, and across the blank lines of a
-- block. They are marks for one redraw, made only for the lines Neovim draws. A blank line takes
-- the shallower indentation of the lines around it, one level deeper when those differ. A line
-- aligned past its block, as an argument under its parenthesis, gets one guide more than the
-- line above it, not one for each column. A layer that draws its own sets
-- vim.g.telar_indent_guides = false.
local guides = vim.api.nvim_create_namespace("TelarIndentGuides")

-- By window: the indentation of its buffer's lines, kept until the buffer changes.
local measured = {}

-- By indentation, shiftwidth, first column shown and whether a wrapped line repeats them.
local guide_marks = {}

local function marks_for(indent, step, left, repeated)
  local key = indent .. ":" .. step .. ":" .. left .. (repeated and ":r" or "")
  local marks = guide_marks[key]
  if marks then
    return marks
  end

  marks = {}
  for level = 1, math.floor(indent / step) do
    local column = (level - 1) * step - left
    if column >= 0 then
      marks[#marks + 1] = {
        virt_text = { { "│", "Whitespace" } },
        virt_text_pos = "overlay",
        virt_text_win_col = column,
        virt_text_repeat_linebreak = repeated or nil,
        hl_mode = "combine",
        priority = 1,
        ephemeral = true,
      }
    end
  end

  guide_marks[key] = marks
  return marks
end

local function draw_guides(window, buffer, top, bottom)
  local tick = vim.b[buffer].changedtick
  local known = measured[window]
  if not known or known.buffer ~= buffer or known.tick ~= tick then
    known = { buffer = buffer, tick = tick, indents = { [0] = 0 } }
    measured[window] = known
  end

  local indents = known.indents
  local function indent_of(line)
    local indent = indents[line]
    if not indent then
      indent = vim.fn.indent(line)
      indents[line] = indent
    end

    return indent
  end

  local step = vim.fn.shiftwidth()
  local left = vim.fn.winsaveview().leftcol
  -- Without breakindent the rest of a wrapped line starts at its first column, under a guide.
  local repeated = vim.wo[window].wrap and vim.wo[window].breakindent
  local parent, current

  local last = math.min(bottom, vim.api.nvim_buf_line_count(buffer))
  local line = top
  while line <= last do
    -- A closed fold is one row of its text: a guide would cover it.
    local folded = vim.fn.foldclosedend(line)
    if folded ~= -1 then
      line = folded + 1
      goto next
    end

    local indent = indents[line]
    if not indent then
      local following = vim.fn.nextnonblank(line)
      if following == line then
        indent = indent_of(line)
      else
        local before, after = indent_of(vim.fn.prevnonblank(line)), indent_of(following)
        indent = math.min(before, after)
        if before ~= after and indent > 0 then
          indent = indent + step
        end

        indents[line] = indent
      end
    end

    if indent ~= current then
      parent = current or indent
      current = indent
    end

    indent = math.min(indent, parent + step)
    if indent >= step then
      for _, mark in ipairs(marks_for(indent, step, left, repeated)) do
        vim.api.nvim_buf_set_extmark(buffer, guides, line - 1, 0, mark)
      end
    end

    line = line + 1
    ::next::
  end
end

vim.api.nvim_set_decoration_provider(guides, {
  on_win = function(_, window, buffer, top, bottom)
    if vim.g.telar_indent_guides == false or vim.bo[buffer].buftype ~= "" then
      return false
    end

    vim.api.nvim_win_call(window, function()
      draw_guides(window, buffer, top + 1, bottom + 1)
    end)

    return false
  end,
})

vim.api.nvim_create_autocmd("WinClosed", {
  group = vim.api.nvim_create_augroup("TelarIndentGuides", { clear = true }),
  callback = function(event)
    measured[tonumber(event.match)] = nil
  end,
})

-- The user's layer overrides the base. One that fails leaves the base working and says why.
local user = vim.fn.stdpath("config") .. "/init.lua"
if vim.uv.fs_stat(user) then
  vim.env.MYVIMRC = user
  local ok, failure = pcall(dofile, user)
  if not ok then
    vim.schedule(function()
      vim.notify("telar: " .. user .. " failed: " .. tostring(failure), vim.log.levels.ERROR)
    end)
  end
end

local api = vim.api
local leader = vim.fn.keytrans(api.nvim_replace_termcodes("<Leader>", true, true, true))

local function keymap_tree(mode)
  local root = { children = {} }
  local function add(mappings)
    for _, mapping in ipairs(mappings) do
      local lhs = vim.fn.keytrans(mapping.lhsraw)
      if lhs:sub(1, #leader) == leader and #lhs > #leader then
        local node, rest = root, lhs:sub(#leader + 1)
        while rest ~= "" do
          local key = rest:match("^<[^>]+>") or vim.fn.strcharpart(rest, 0, 1)
          node.children[key] = node.children[key] or { children = {} }
          node, rest = node.children[key], rest:sub(#key + 1)
        end
        node.mapping = mapping
      end
    end
  end

  add(api.nvim_get_keymap(mode))
  add(api.nvim_buf_get_keymap(0, mode))
  return root
end

local function read_guide_key(node, prefix)
  local lines = {}
  if node.mapping and not node.children["<CR>"] then
    lines[1] = "<Enter>  " .. vim.fn.strtrans(node.mapping.desc or node.mapping.rhs or "")
  end
  for _, key in ipairs(vim.fn.sort(vim.tbl_keys(node.children))) do
    local child = node.children[key]
    local label = child.mapping and (child.mapping.desc or child.mapping.rhs or "") or ""
    if next(child.children) then
      label = label ~= "" and (label .. " …") or "…"
    end
    lines[#lines + 1] = key .. "  " .. vim.fn.strtrans(label)
  end

  local height = vim.o.lines - vim.o.cmdheight - 3
  if height < 1 or vim.o.columns < 4 then
    return pcall(vim.fn.getcharstr, -1, { cursor = "keep" })
  end

  -- shortcut: mapped page keys take precedence, add another paging gesture if they hide entries.
  local page = #lines > height and not (node.children["<PageUp>"] or node.children["<PageDown>"])
  local footer = page and " PgUp/PgDn · Esc " or " Esc to close "
  local width = math.max(vim.fn.strdisplaywidth(prefix) + 2, vim.fn.strdisplaywidth(footer))
  for _, line in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(line))
  end
  local buffer = api.nvim_create_buf(false, true)
  vim.bo[buffer].bufhidden = "wipe"
  local window = api.nvim_open_win(buffer, false, {
    relative = "editor",
    anchor = "SE",
    row = vim.o.lines - vim.o.cmdheight - 1,
    col = vim.o.columns,
    width = math.min(width, vim.o.columns - 2),
    height = math.min(#lines, height),
    border = "rounded",
    title = " " .. prefix .. " ",
    title_pos = "center",
    footer = footer,
    footer_pos = "right",
    style = "minimal",
    focusable = false,
    mouse = false,
    noautocmd = true,
  })
  vim.wo[window].wrap = false

  local first, ok, key = 1
  repeat
    api.nvim_buf_set_lines(buffer, 0, -1, false, vim.list_slice(lines, first, first + height - 1))
    vim.cmd.redraw()
    ok, key = pcall(vim.fn.getcharstr, -1, { cursor = "keep" })
    local direction = ok and page and ({ ["<PageUp>"] = -1, ["<PageDown>"] = 1 })[vim.fn.keytrans(key)]
    if not direction then
      break
    end
    first = math.max(1, math.min(first + direction * height, #lines - height + 1))
  until not api.nvim_win_is_valid(window)

  if api.nvim_win_is_valid(window) then
    api.nvim_win_close(window, true)
  end
  return ok, key
end

local function guide_keys(mode)
  local count, register = vim.v.count, vim.v.register
  local command = (register ~= '"' and ('"' .. register) or "") .. (count > 0 and tostring(count) or "")
  local node = keymap_tree(mode)
  if not next(node.children) then
    api.nvim_feedkeys(api.nvim_replace_termcodes(command .. leader, true, true, true), "ni", false)
    return
  end

  local prefix, title = leader, leader == "<Space>" and "Space" or leader
  while true do
    local key = vim.fn.getcharstr(0)
    if key == "" then
      local ok
      ok, key = read_guide_key(node, title)
      if not ok then
        return
      end
    end

    key = vim.fn.keytrans(key)
    if key == "<Esc>" or key == "<C-C>" then
      return
    end
    if key == "<CR>" and node.mapping and not node.children[key] then
      break
    end
    node = node.children[key]
    if not node then
      return
    end
    prefix, title = prefix .. key, title .. " " .. key
    if node.mapping and (node.mapping.nowait == 1 or not next(node.children)) then
      break
    end
  end

  -- Replay the whole mapping so Neovim still handles local precedence and remapping.
  api.nvim_feedkeys(api.nvim_replace_termcodes(command .. prefix, true, true, true), "mit", false)
end

if vim.g.telar_key_guide ~= false then
  for _, mode in ipairs({ "n", "x" }) do
    if vim.fn.maparg(leader, mode) == "" then
      -- A native mapping can complete before the leader fallback opens the guide.
      vim.keymap.set(mode, leader, function()
        guide_keys(mode)
      end, { silent = true, desc = "Show leader keys" })
    end
  end
end
