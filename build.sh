#!/bin/bash
# Builds Markdown Reader with swiftc. No Xcode project, no dependencies.
#
#   ./build.sh            build build/Markdown Reader.app
#   ./build.sh test       run the renderer and security tests
#   ./build.sh install    test, build, copy to ~/Applications and make it the
#                         default app for .md files
#   ./build.sh clean      remove build/
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Markdown Reader"
EXECUTABLE="MarkdownReader"
BUNDLE_ID="local.mdrd.MarkdownReader"
MIN_MACOS="26.4"
BUILD="build"
APP="$BUILD/$APP_NAME.app"
INSTALL_DIR="$HOME/Applications"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
SWIFTC=(xcrun swiftc -target "$(uname -m)-apple-macos$MIN_MACOS" -swift-version 6 -O)

step() { printf '\033[1m==> %s\033[0m\n' "$*"; }

# Compiles a single-file tool into build/tools/ when its source is newer.
tool() {
    local name="$1" out="$BUILD/tools/$1"
    if [[ ! -x "$out" || "Tools/$name.swift" -nt "$out" ]]; then
        mkdir -p "$BUILD/tools"
        "${SWIFTC[@]}" -o "$out" "Tools/$name.swift"
    fi
    echo "$out"
}

build_icon() {
    local icns="$BUILD/AppIcon.icns"
    if [[ ! -f "$icns" || "Tools/make-icon.swift" -nt "$icns" ]]; then
        step "Drawing app icon"
        rm -rf "$BUILD/AppIcon.iconset"
        "$(tool make-icon)" "$BUILD/AppIcon.iconset"
        iconutil -c icns -o "$icns" "$BUILD/AppIcon.iconset"
    fi
}

build_app() {
    build_icon
    step "Compiling $APP_NAME"
    rm -rf "$APP"
    mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
    "${SWIFTC[@]}" -parse-as-library -o "$APP/Contents/MacOS/$EXECUTABLE" Sources/*.swift
    cp Info.plist "$APP/Contents/Info.plist"
    cp Resources/* "$APP/Contents/Resources/"
    cp "$BUILD/AppIcon.icns" "$APP/Contents/Resources/"
    step "Signing (ad hoc, hardened runtime)"
    codesign --force --options runtime --sign - "$APP"
    echo "Built $APP"
}

run_tests() {
    mkdir -p "$BUILD"
    step "Running renderer and security tests"
    "${SWIFTC[@]}" -parse-as-library -o "$BUILD/renderer-tests" \
        Sources/MarkdownRenderer.swift Sources/ContentPolicy.swift Sources/Preferences.swift Tests/RendererTests.swift
    "$BUILD/renderer-tests" Tests/fixtures
    step "Running WebKit tests (headless)"
    "${SWIFTC[@]}" -parse-as-library -o "$BUILD/webkit-tests" \
        $(ls Sources/*.swift | grep -vE '/(App|ReaderView|AppearancePanel)\.swift$') Tests/WebKitTests.swift
    "$BUILD/webkit-tests"
}

install_app() {
    local target="$INSTALL_DIR/$APP_NAME.app"
    if pgrep -xq "$EXECUTABLE"; then
        step "Quitting running $APP_NAME"
        osascript -e "tell application id \"$BUNDLE_ID\" to quit" || true
        sleep 1
    fi
    step "Installing to $target"
    mkdir -p "$INSTALL_DIR"
    rm -rf "$target"
    ditto "$APP" "$target"
    # Register the installed copy; forget the build copy so Launch Services
    # never prefers it.
    "$LSREGISTER" -f "$target"
    "$LSREGISTER" -u "$APP" 2>/dev/null || true
    step "Making $APP_NAME the default app for .md files"
    "$(tool set-default)" "$target"
}

case "${1:-build}" in
    build) build_app ;;
    test) run_tests ;;
    install) run_tests && build_app && install_app ;;
    clean) rm -rf "$BUILD" ;;
    *) echo "usage: $0 [build|test|install|clean]" >&2; exit 2 ;;
esac
