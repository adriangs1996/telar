#!/bin/sh
# The repository every review test uses, built in DIR so its numbers are exact: 5 files, 5 hunks,
# +20 -14 once the fake agent applied its patch.
#
#   review-fixture.sh DIR             DIR/repo on main, and fix-scrollback made by `telar worktree
#                                     create`, whose pane runs the fake agent
#   review-fixture.sh DIR --git-only  the same worktree made by git, the patch applied, no telar
#   review-fixture.sh DIR --hostile   settings that write a marker in DIR/markers when they run:
#                                     core.fsmonitor, a filter driver on *.md, a post-index-change hook
#   review-fixture.sh DIR --noise     DIR/noise, uncommitted: a hunk that changes only spaces, a
#                                     function moved to another file, and a file for each flag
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

if [ "$mode" = "--noise" ]; then
  mkdir -p "$dir/noise/src" "$dir/noise/tests"
  cd "$dir/noise"
  printf 'int add(int a, int b) {\n    return a + b;\n}\n\nint sub(int a, int b) {\n    int d = a - b;\n    return d;\n}\n\n/* one */\n/* two */\n/* three */\n/* four */\n/* five */\n/* six */\n/* seven */\n/* eight */\n\nint mul(int a, int b) {\n    return a * b;\n}\n' > src/format.c
  printf '#include "a.h"\n\nint clamp(int value, int low, int high) {\n    if (value < low) return low;\n    if (value > high) return high;\n    return value;\n}\n\nint twice(int value) {\n    return value * 2;\n}\n' > src/a.c
  printf '#include "b.h"\n\nint half(int value) {\n    return value / 2;\n}\n' > src/b.c
  printf '{ "name": "noise", "dependencies": {} }\n' > package.json
  printf '#!/bin/sh\necho run\n' > run.sh
  printf 'def test_add():\n    assert 1 + 1 == 2\n' > tests/test_add.py
  printf 'const char* region = "eu";\n' > src/keys.c
  git_quiet init -q -b main
  git_quiet add -A
  git_quiet commit -q -m "Start the noise"
  # sub's body only indented by two spaces, and mul's changed.
  perl -pi -e 's/^    (int d|return d)/  $1/; s/a \* b/b * a/' src/format.c
  # clamp moved from a.c to the end of b.c.
  perl -0pi -e 's/int clamp.*?\n}\n\n//s' src/a.c
  printf '\nint clamp(int value, int low, int high) {\n    if (value < low) return low;\n    if (value > high) return high;\n    return value;\n}\n' >> src/b.c
  printf '{ "name": "noise", "dependencies": { "left-pad": "1.3.0" } }\n' > package.json
  chmod +x run.sh
  printf 'import pytest\n\n@pytest.mark.skip\ndef test_add():\n    assert 1 + 1 == 2\n' > tests/test_add.py
  printf 'const char* region = "eu";\nconst char* key = "AKIAIOSFODNN7EXAMPLE";\n' > src/keys.c
  mkdir -p .github/workflows
  printf 'on: push\n' > .github/workflows/ci.yml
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
