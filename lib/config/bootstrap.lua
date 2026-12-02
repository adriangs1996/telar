local telar = {}
telar.action = {}
telar.bar = {}
telar.input = {}

function telar.config(value)
	return value
end

function telar.theme(value)
	return value
end

function telar.plugin(value)
	return value
end

function telar.bar.tabs()
	return { bar_kind = "tabs" }
end

function telar.bar.metrics()
	return { bar_kind = "metrics" }
end

function telar.bar.machines()
	return { bar_kind = "machines" }
end

function telar.bar.static(value)
	return { bar_kind = "static", value = value }
end

function telar.bar.dynamic(options)
	return {
		bar_kind = "dynamic",
		every_ms = options.every_ms,
		render = options.render,
	}
end

function telar.bar.command(options)
	return {
		bar_kind = "command",
		command = options.command,
		every_ms = options.every_ms,
		timeout_ms = options.timeout_ms,
		render = options.render,
	}
end

-- Components. Each constructor returns a plain table tagged with `ui`; Telar
-- validates the fields when the bar or panel is rendered.
telar.ui = {}

local function component(kind, options, key)
	if type(options) ~= "table" then
		options = key and { [key] = options } or {}
	end
	local value = { ui = kind }
	for name, field in pairs(options) do
		value[name] = field
	end
	return value
end

for kind, key in pairs({
	label = "text",
	icon = "name",
	mark = "name",
	meter = false,
	sparkline = false,
	badge = "text",
	clock = "format",
	metric = "name",
	group = false,
	heading = "text",
	text = "text",
	meter_row = false,
	kv = false,
	callout = false,
	actions = false,
	button = false,
	divider = false,
	-- Elements a component slot may return, besides the ones above.
	row = false,
	column = false,
	stack = false,
	spacer = false,
	tile = "program",
	canvas = false,
	builtin = "name",
	elapsed = "since",
}) do
	local component_kind = kind
	local shorthand = key or nil
	telar.ui[kind] = function(options)
		return component(component_kind, options, shorthand)
	end
end

-- The built-in host metrics as one summary: a ring with an arc per metric,
-- named by the worst one when any crosses its threshold. Append meters to the
-- returned group to add arcs of your own. `summary = false` lists the metrics
-- one by one instead; a string renames the summary.
function telar.ui.metrics(names, options)
	options = options or {}
	local group = { ui = "group" }
	if options.summary ~= false then
		group.summary = options.summary or "system"
	end
	for index, name in ipairs(names or { "battery", "cpu", "memory" }) do
		group[index] = telar.ui.metric(name)
	end
	return group
end

-- A panel opened above the bottom bar. `render` builds its components from
-- `ctx`; with `command`, `ctx.output` holds the command's output. Without
-- `every_ms` it renders once per opening and on refresh_panel.
function telar.panel(options)
	local source
	if options.command then
		source = telar.bar.command({
			command = options.command,
			every_ms = options.every_ms,
			timeout_ms = options.timeout_ms,
			render = options.render,
		})
	else
		source = telar.bar.dynamic({ every_ms = options.every_ms, render = options.render })
	end
	return {
		panel_kind = "panel",
		title = options.title,
		mark = options.mark,
		icon = options.icon,
		width = options.width,
		refresh = options.every_ms ~= nil,
		source = source,
	}
end

-- A list of options a bar component or a binding opens in the palette.
-- `items` is a list, or with `command` a function that turns `ctx.output`
-- into one; `on_select` runs with the chosen value in place of "{}".
function telar.pick(options)
	return {
		pick_kind = "pick",
		title = options.title,
		command = options.command,
		items = options.items,
		on_select = options.on_select,
		timeout_ms = options.timeout_ms,
		refresh = options.refresh,
	}
end

function telar.action.pick(options)
	if type(options) == "string" then
		options = { pick = options }
	end
	return { kind = "pick", pick = options.pick }
end

function telar.action.open_panel(options)
	if type(options) == "string" then
		options = { panel = options }
	end
	return { kind = "open-panel", panel = options.panel }
end

function telar.bind(keys, action)
	return { keys = keys, action = action, expression = false, prefixed = true }
end

function telar.bind_expr(keys, callback)
	return { keys = keys, action = callback, expression = true, prefixed = true }
end

function telar.bind_global(keys, action)
	return { keys = keys, action = action, expression = false, prefixed = false }
end

function telar.bind_expr_global(keys, callback)
	return { keys = keys, action = callback, expression = true, prefixed = false }
end

function telar.input.consume()
	return { input_kind = "consume" }
end

function telar.input.forward()
	return { input_kind = "forward" }
end

function telar.input.key(value)
	return { input_kind = "keys", keys = { value } }
end

function telar.input.keys(values)
	return { input_kind = "keys", keys = values }
end

function telar.input.paste(value)
	return { input_kind = "paste", text = value }
end

function telar.action.scroll_pane(options)
	return { kind = "scroll-pane", direction = options.direction }
end

function telar.action.split_pane(options)
	return { kind = "split-pane", direction = options.direction }
end

function telar.action.focus_pane(options)
	return { kind = "focus-pane", direction = options.direction }
end

function telar.action.navigate_pane(options)
	return { kind = "navigate-pane", direction = options.direction }
end

function telar.action.resize_pane(options)
	return { kind = "resize-pane", direction = options.direction }
end

function telar.action.resize_sidebar(options)
	return { kind = "resize-sidebar", direction = options.direction }
end

function telar.action.select_tab(options)
	return { kind = "select-tab", index = options.index }
end

function telar.action.select_workspace(options)
	return { kind = "select-workspace", index = options.index }
end

function telar.action.select_tab_offset(options)
	return { kind = "select-tab-offset", offset = options.offset }
end

function telar.action.move_tab(options)
	return { kind = "move-tab", direction = options.direction }
end

function telar.action.plugin(options)
	return { kind = "plugin", plugin = options.plugin, action = options.action }
end

-- Opens a file in the editor pane of the focused tab: `telar edit FILE`, which the window
-- runs itself where it has editor panes, and in a tab of its own where it has none.
function telar.action.edit(options)
	if type(options) == "string" then
		options = { file = options }
	end
	local place = options.file
	if type(place) ~= "string" or place == "" then
		error("telar.action.edit needs the file to open", 2)
	end
	if options.line ~= nil then
		place = place .. ":" .. tostring(options.line)
	end
	return { kind = "command-tab", command = { "telar", "edit", place }, label = "edit" }
end

-- Reviews changes in the editor pane of the focused tab: `telar review SOURCE`, which the window
-- runs itself. Without a source, the palette lists them: the worktree's changes, each worktree
-- ahead of its base, or a range typed as `A..B` or a pull request as `pr:N`.
function telar.action.review(options)
	if type(options) == "string" then
		options = { source = options }
	end
	local source = options and options.source
	if source == nil or source == "" then
		return { kind = "review-changes" }
	end
	if type(source) ~= "string" then
		error("telar.action.review takes its source as a string", 2)
	end
	return { kind = "command-tab", command = { "telar", "review", source }, label = "review" }
end

function telar.action.command_tab(options)
	return { kind = "command-tab", command = options.command, label = options.label }
end

function telar.action.notification(options)
	return {
		kind = "notification",
		title = options.title,
		body = options.body,
		level = options.level,
		duration_ms = options.duration_ms,
		pane_id = options.pane_id,
		tab_id = options.tab_id,
		workspace_id = options.workspace_id,
	}
end

for _, name in ipairs({
	"toggle-pane-fullscreen",
	"toggle-sidebar",
	"toggle-workspace-list",
	"leave-worktree",
	"new-workspace",
	"rename-workspace",
	"close-pane",
	"new-tab",
	"new-editor",
	"new-editor-tab",
	"editor-files",
	"editor-grep",
	"editor-buffers",
	"rename-tab",
	"close-tab",
	"detach",
	"copy-mode",
	"palette",
	"history-palette",
	"path-picker",
	"suggest-command",
	"close-panel",
	"refresh-panel",
	"next-machine",
	"previous-machine",
	"machine-picker",
	"add-machine",
	"explorer",
	"monitor",
	"process-picker",
	"process-terminate",
	"process-kill",
	"process-stop",
	"process-continue",
	"process-lower-priority",
	"process-copy-command",
	"process-focus-pane",
	"process-review-stack",
	"process-review-files",
	"process-review-logs",
	"theme-picker",
	"review-changes",
}) do
	local stable_name = name
	telar.action[name:gsub("-", "_")] = function()
		return { kind = stable_name }
	end
end

_G.telar = telar

_G.require = function(name)
	if name == "telar" then
		return telar
	end
	error("module '" .. tostring(name) .. "' is not available", 2)
end
