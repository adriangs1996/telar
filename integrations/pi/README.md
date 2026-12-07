# Telar + Pi

Telar knows Pi without configuration: a Pi process in a pane is identified by
its executable and entry point, and `pi --session <id>` restores it after a
runtime restart. Two optional pieces make the integration complete.

## Lifecycle reports

Pi has no hook files; its lifecycle reaches extensions as events. Install
Telar's extension once:

```sh
telar integration install pi
telar integration status pi
```

This writes `~/.pi/agent/extensions/telar.ts` from
[`src/cli/commands/integration/assets/pi.ts`](../../src/cli/commands/integration/assets/pi.ts) with the
Telar executable path filled in. Inside a Telar pane the extension runs
`telar hook pi` on `session_start`, `agent_start`, `agent_settled`,
`ui_prompt_start`, `ui_prompt_end` and `session_shutdown`; outside a pane it
does nothing. The runtime ranks these reports above proxy and screen
evidence, so the sidebar shows working, blocked and ready from Pi's own
events, and the session id lets Telar resume the session on restart.

`telar integration uninstall pi` removes the file only if it still starts
with the `// telar-integration: pi` marker.

## Pi as a reviewer

With `pi` on the runtime's `PATH`, **Review with Agent** (`<leader>rr`) offers
`New reviewer · Pi (read-only)`, in a pull request's review too. Telar starts
it with no shell, no extension, MCP server, skill or project file of its own,
and two tools from
[`src/runtime/resources/review/sessions/pi_reviewer.ts`](../../src/runtime/resources/review/sessions/pi_reviewer.ts):
`telar_review` reads the review and `telar_review_comment` files a draft. The
runtime writes that extension, owner-only, under telar's data directory each
time it starts a reviewer, and loads the lifecycle extension above beside it
when it is installed. The flags and what they keep out are in
[Review with Agent](../../docs/editor.md).

## Pi as Telar's engine

`runtime.engine` in `config.lua` keeps one headless Pi alive in RPC mode for
features that need a model without a pane, starting with session titles:

```lua
runtime = {
  engine = {
    command = {
      "pi", "--mode", "rpc", "--no-session", "--no-tools",
      "--no-extensions", "--no-skills", "--no-context-files",
    },
    timeout_ms = 20000,
    idle_timeout_ms = 300000,
  },
}
```
