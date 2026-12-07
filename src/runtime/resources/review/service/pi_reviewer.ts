// telar-review: pi
//
// What a new Pi reviewer files its findings with. It has no shell, so these two tools stand in for
// the two commands the Claude Code reviewer is allowed: `telar review --json SOURCE` and
// `telar review comment`. The runtime writes this file owner-only and starts Pi with
// `-e <this file> --telar-review SOURCE`; nothing installs it.
import { realpathSync } from "node:fs";
import { basename, dirname, isAbsolute, join, relative, resolve } from "node:path";
import { DEFAULT_MAX_BYTES, DEFAULT_MAX_LINES, truncateHead, type ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { Type } from "typebox";

const TELAR = process.env.TELAR_BIN_PATH || "telar";
// What a telar command may print before it is stopped; the model is shown DEFAULT_MAX_BYTES of it.
const MAX_OUTPUT_BYTES = 4 * 1024 * 1024;
const FILE_TOOLS = new Set(["read", "grep", "find", "ls"]);

// The path with every link resolved, for as much of it as exists.
const real = (path: string): string => {
  try {
    return realpathSync(path);
  } catch {
    const parent = dirname(path);
    return parent === path ? path : join(real(parent), basename(path));
  }
};

// `--hunk FILE:LINE`, `--reply ID`, `--global` or `FILE:LINE[-END]`, as `telar review comment` takes them.
const targetArguments = (target: string) => {
  const trimmed = target.trim();
  const flagged = /^--(hunk|reply)\s+(\S.*)$/.exec(trimmed);
  if (trimmed === "--global") return ["--global"];
  if (flagged) return [`--${flagged[1]}`, flagged[2]];
  if (trimmed && !trimmed.startsWith("-")) return [trimmed];
  throw new Error("target is FILE:LINE[-END], --hunk FILE:LINE, --global or --reply ID");
};

export default function (pi: ExtensionAPI) {
  pi.registerFlag("telar-review", { description: "The review telar_review reads and telar_review_comment comments on", type: "string" });

  const source = () => {
    const named = pi.getFlag("telar-review");
    if (typeof named !== "string" || !named) throw new Error("Pi was not started as telar's reviewer: --telar-review is missing");
    return named;
  };

  // telar, from argv and never a shell, its output cut to what the model can take.
  const run = async (args: string[], signal: AbortSignal | undefined, cwd: string) => {
    const result = await pi.exec(TELAR, args, { signal, cwd, timeout: 30_000, maxBuffer: MAX_OUTPUT_BYTES });
    const output = truncateHead(`${result.stdout}${result.stderr}`, { maxBytes: DEFAULT_MAX_BYTES, maxLines: DEFAULT_MAX_LINES });
    const text = output.truncated ? `${output.content}\n[cut at ${output.outputBytes} of ${output.totalBytes} bytes]` : output.content;
    return { content: [{ type: "text" as const, text }], details: undefined, isError: result.code !== 0 };
  };

  // Pi's file tools reach any path the user can read; a reviewer's stay in the review's worktree,
  // as Claude Code's --restricted keeps its own.
  pi.on("tool_call", async (event, ctx) => {
    if (!FILE_TOOLS.has(event.toolName)) return;
    const named = String((event.input as { path?: unknown }).path ?? ".").replace(/^@/, "");
    const path = relative(real(ctx.cwd), real(resolve(ctx.cwd, named)));
    if (named.startsWith("~") || path === ".." || path.startsWith("../") || isAbsolute(path)) {
      return { block: true, reason: "A reviewer reads only the review's worktree." };
    }
  });

  pi.registerTool({
    name: "telar_review",
    label: "Read the review",
    description: "Runs `telar review --json` on the review you were asked for: its files, hunks with their lines on the new side, and the comments already filed.",
    promptSnippet: "Read the review's files, hunks and comments",
    parameters: Type.Object({}),
    execute: async (_id, _params, signal, _update, ctx) => run(["review", "--json", source()], signal, ctx.cwd),
  });

  pi.registerTool({
    name: "telar_review_comment",
    label: "Comment on the review",
    description: "Runs `telar review comment TARGET TEXT`: files a comment as a draft the person accepts or dismisses.",
    promptSnippet: "File a review comment on lines, a hunk or the whole change",
    parameters: Type.Object({
      target: Type.String({ description: "FILE:LINE or FILE:LINE-END (lines of the new side, from 1), --hunk FILE:LINE (the hunk that holds the line), --global (the whole change), or --reply ID" }),
      text: Type.String({ description: "The comment, Markdown, at most 16 KiB" }),
    }),
    execute: async (_id, params, signal, _update, ctx) => run(["review", "comment", ...targetArguments(params.target), params.text, "--source", source()], signal, ctx.cwd),
  });
}
