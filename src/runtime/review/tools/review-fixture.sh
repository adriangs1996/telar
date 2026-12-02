#!/bin/sh
# The repository every review test uses, built in DIR so its numbers are exact: 5 files, 5 hunks,
# +20 -14 once the fake agent applied its patch.
#
#   review-fixture.sh DIR             DIR/repo on main, and fix-scrollback made by `telar worktree
#                                     create`, whose pane runs the fake agent
#   review-fixture.sh DIR --git-only  the same worktree made by git, the patch applied, no telar
#   review-fixture.sh DIR --hostile   settings that write a marker in DIR/markers when they run:
#                                     core.fsmonitor, a filter driver on *.md, a post-index-change hook
#   review-fixture.sh --agent PATCH   the fake agent: reports working, applies PATCH, reports ready
set -eu

fixture=$(cd "$(dirname "$0")/../tests/fixtures/scrollback" && pwd)

git_quiet() {
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -c user.name=telar -c user.email=telar@localhost "$@"
}

if [ "${1:-}" = "--agent" ]; then
  telar agent report-state --current working --event "Applying the scrollback fix"
  git_quiet apply "$2"
  telar agent report-state --current ready --event "Fixed the scrollback trim"
  exec "${SHELL:-/bin/sh}" -i
fi

dir=$1
mode=${2:-}

if [ "$mode" = "--hostile" ]; then
  mkdir -p "$dir/markers"
  marker="$dir/marker.sh"
  printf '#!/bin/sh\ntouch "%s/markers/$1"\ncat\n' "$dir" > "$marker"
  chmod +x "$marker"
  cd "$dir/repo"
  git_quiet config core.fsmonitor "$marker fsmonitor"
  git_quiet config filter.evil.clean "$marker clean"
  git_quiet config filter.evil.smudge "$marker smudge"
  git_quiet config filter.evil.required true
  echo '*.md filter=evil' >> "$(git_quiet rev-parse --git-common-dir)/info/attributes"
  printf '#!/bin/sh\n"%s" post-index-change < /dev/null\n' "$marker" > "$(git_quiet rev-parse --git-common-dir)/hooks/post-index-change"
  chmod +x "$(git_quiet rev-parse --git-common-dir)/hooks/post-index-change"
  exit 0
fi

mkdir -p "$dir/repo"
cp -R "$fixture/base/." "$dir/repo/"
cd "$dir/repo"
git_quiet init -q -b main
git_quiet add -A
git_quiet commit -q -m "Keep whole lines in the scrollback"

if [ "$mode" = "--git-only" ]; then
  git_quiet worktree add -q -b fix-scrollback ../fix-scrollback main
  cd ../fix-scrollback
  git_quiet apply "$fixture/agent.patch"
  exit 0
fi

telar worktree create fix-scrollback --title "Fix scrollback" -- sh "$0" --agent "$fixture/agent.patch"
