#!/bin/sh
# Builds the Linux desktop release for the host architecture and archives it:
#
#   telar-linux-ARCH.tar.gz   the headless tools plus the native client and its Qt
#
#   packaging/release/linux.sh build STAGE                              # after install-linux-deps.sh
#   packaging/release/linux.sh package STAGE HEADLESS_ARCHIVE OUT_DIR
#
# `build` stages the client in STAGE without the headless tools, so it runs
# while linux-headless.sh builds them. `package` adds them from
# HEADLESS_ARCHIVE, linux-headless.sh's telar-linux-ARCH-headless.tar.gz, so
# both archives ship the same static runtime, CLI and helpers.
#
# The client builds against the managed Qt (TELAR_QT_CACHE, default
# .qt-cache), and package_linux.py copies the Qt libraries, plugins and QML
# modules it loads beside it. The rest comes from the desktop session:
# check-linkage fails the build when a library outside that set, or a glibc or
# libstdc++ newer than the floors below, sneaks in. Ubuntu 24.04's headers turn
# strtol into __isoc23_strtol, a glibc 2.38 symbol, and Qt needs GLIBCXX_3.4.32
# (GCC 13). The shared bootstrap prepares the pinned Zig and libghostty-vt, or
# GHOSTTY_VT_ROOT can name an existing verified build.
set -eu

glibc_max=2.38
glibcxx_max=3.4.32
root=$(cd "$(dirname "$0")/../.." && pwd)
arch=$(uname -m)
case $arch in
    x86_64 | aarch64) ;;
    *)
        printf 'linux.sh: unsupported architecture %s\n' "$arch" >&2
        exit 1
        ;;
esac
name=telar-linux-$arch

build() {
    mkdir -p "$1"
    stage=$(cd "$1" && pwd)
    ghostty=${GHOSTTY_VT_ROOT:-}
    if [ -z "${GHOSTTY_VT_ROOT:-}" ]; then
        ghostty=$("$root/tools/cpp" vt | tail -n 1)
    fi

    # The release preset with only the GUI; the headless archive brings the rest.
    "$root/tools/cpp" configure release -B "$stage/gui" -- -DTELAR_BUILD_RUNTIME=OFF -DTELAR_BUILD_CLI=OFF -DTELAR_BUILD_GATEWAY=OFF \
        -DGHOSTTY_VT_ROOT="$ghostty" -DTELAR_GUI_QT_BUILD_DIR="${TELAR_QT_CACHE:-$root/.qt-cache}" -DTELAR_GUI_QT_JOBS="$(nproc)"
    "$root/tools/cpp" build release -B "$stage/gui" -- --target telar-gui telar-gui-command
    python3 "$root/src/gui/tools/package_linux.py" --build "$stage/gui" --output "$stage/$name"

    find "$stage/$name/bin" "$stage/$name/lib" "$stage/$name/plugins" "$stage/$name/qml" -type f -name 'telar-gui*' -o -type f -name '*.so*' >"$stage/elf"
    TELAR_GLIBC_MAX=$glibc_max TELAR_GLIBCXX_MAX=$glibcxx_max TELAR_BUNDLED_LIBRARIES="$stage/$name/lib" \
        xargs "$root/packaging/release/check-linkage.sh" linux-gui <"$stage/elf"
}

package() {
    stage=$(cd "$1" && pwd)
    headless=$2
    mkdir -p "$3"
    out=$(cd "$3" && pwd)
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT

    tar -xzf "$headless" -C "$work"
    if [ ! -d "$work/$name-headless/bin" ]; then
        printf 'linux.sh: %s has no %s-headless/bin\n' "$headless" "$name" >&2
        exit 1
    fi

    python3 "$root/src/gui/tools/package_linux.py" --headless "$work/$name-headless" --output "$stage/$name"
    "$stage/$name/bin/telar" --version
    QT_QPA_PLATFORM=offscreen LD_BIND_NOW=1 "$stage/$name/bin/telar-gui" --help >/dev/null
    tar -czf "$out/$name.tar.gz" -C "$stage" "$name"
}

case ${1:-} in
    build)
        [ $# -eq 2 ] || { printf 'usage: linux.sh build STAGE\n' >&2; exit 2; }
        build "$2"
        ;;
    package)
        [ $# -eq 4 ] || { printf 'usage: linux.sh package STAGE HEADLESS_ARCHIVE OUT_DIR\n' >&2; exit 2; }
        package "$2" "$3" "$4"
        ;;
    *)
        printf 'usage: linux.sh build STAGE | linux.sh package STAGE HEADLESS_ARCHIVE OUT_DIR\n' >&2
        exit 2
        ;;
esac
