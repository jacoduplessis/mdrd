#!/bin/bash
# Builds Markdown Reader with swiftc. No Xcode project, no dependencies.
#
#   ./build.sh            build build/Markdown Reader.app (with its Quick Look extension)
#   ./build.sh test       run the renderer, security, reader, Quick Look and
#                         Sublime Text plugin tests
#   ./build.sh install    test, build, copy to ~/Applications, make it the default
#                         app for .md files, enable its Quick Look preview and,
#                         if Sublime Text is installed, install its plugin
#   ./build.sh sublime    install only the Sublime Text plugin
#   ./build.sh clean      remove build/
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Markdown Reader"
EXECUTABLE="MarkdownReader"
BUNDLE_ID="local.mdrd.MarkdownReader"
QL_NAME="MarkdownQuickLook"
MIN_MACOS="26.4"
BUILD="build"
APP="$BUILD/$APP_NAME.app"
INSTALL_DIR="$HOME/Applications"
SUBLIME_PACKAGES="$HOME/Library/Application Support/Sublime Text/Packages"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
SWIFTC=(xcrun swiftc -target "$(uname -m)-apple-macos$MIN_MACOS" -swift-version 6 -O)
# Sources shared by the app and the Quick Look extension (Foundation/AppKit only).
SHARED_SOURCES=(Sources/AttributedRenderer.swift Sources/ContentPolicy.swift Sources/DocumentText.swift
    Sources/Preferences.swift Sources/Theme.swift)
QL_SOURCES=(QuickLook/*.swift "${SHARED_SOURCES[@]}")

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
    if ! "${SWIFTC[@]}" -parse-as-library -o "$APP/Contents/MacOS/$EXECUTABLE" Sources/*.swift; then
        if [[ "$(xcode-select -p 2>/dev/null)" == *CommandLineTools* ]]; then
            echo "The app needs Xcode to build: the Command Line Tools lack SwiftUI's macros." >&2
            echo "Install Xcode, or copy a built Markdown Reader.app from another Mac (see README)." >&2
        fi
        exit 1
    fi
    cp Info.plist "$APP/Contents/Info.plist"
    cp "$BUILD/AppIcon.icns" "$APP/Contents/Resources/"
    build_quicklook
    step "Signing (ad hoc, hardened runtime)"
    codesign --force --options runtime --sign - "$APP"
    echo "Built $APP"
}

# The Quick Look extension: a sandboxed .appex inside the app, signed first
# with its own entitlements (App Sandbox, no network).
build_quicklook() {
    local appex="$APP/Contents/PlugIns/$QL_NAME.appex"
    step "Compiling Quick Look extension"
    mkdir -p "$appex/Contents/MacOS"
    "${SWIFTC[@]}" -parse-as-library -module-name "$QL_NAME" -application-extension \
        -Xlinker -e -Xlinker _NSExtensionMain \
        -o "$appex/Contents/MacOS/$QL_NAME" "${QL_SOURCES[@]}"
    cp QuickLook/Info.plist "$appex/Contents/Info.plist"
    codesign --force --options runtime --entitlements QuickLook/QuickLook.entitlements --sign - "$appex"
}

run_tests() {
    mkdir -p "$BUILD"
    step "Running renderer and security tests"
    "${SWIFTC[@]}" -parse-as-library -o "$BUILD/renderer-tests" "${SHARED_SOURCES[@]}" Tests/RendererTests.swift
    "$BUILD/renderer-tests" Tests/fixtures
    step "Running reader tests (headless)"
    "${SWIFTC[@]}" -parse-as-library -o "$BUILD/reader-tests" \
        $(ls Sources/*.swift | grep -vE '/(App|ReaderView|AppearancePanel)\.swift$') Tests/ReaderTests.swift
    "$BUILD/reader-tests" Tests/fixtures
    step "Running Quick Look preview tests"
    "${SWIFTC[@]}" -parse-as-library -o "$BUILD/quicklook-tests" "${QL_SOURCES[@]}" Tests/QuickLookTests.swift
    "$BUILD/quicklook-tests" Tests/fixtures
    step "Running Sublime Text plugin tests"
    python3 -I Tests/SublimePluginTests.py Sublime/markdown_reader.py
}

# The Sublime Text plugin (Sublime/), as the package "Markdown Reader".
# Sublime Text picks up the change without a restart.
install_sublime() {
    if [[ ! -d "$SUBLIME_PACKAGES" ]]; then
        echo "Sublime Text not found; skipping its plugin"
        return
    fi
    local target="$SUBLIME_PACKAGES/Markdown Reader"
    step "Installing the Sublime Text plugin"
    rm -rf "$target"
    ditto Sublime "$target"
    echo "Installed $target"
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
    # Register the installed copy (and its Quick Look extension); forget the
    # build copy so Launch Services never prefers it.
    "$LSREGISTER" -f "$target"
    "$LSREGISTER" -u "$APP" 2>/dev/null || true
    pluginkit -r "$APP/Contents/PlugIns/$QL_NAME.appex" 2>/dev/null || true
    pluginkit -a "$target/Contents/PlugIns/$QL_NAME.appex"
    qlmanage -r >/dev/null 2>&1 || true
    qlmanage -r cache >/dev/null 2>&1 || true
    step "Making $APP_NAME the default app for .md files"
    # Needs the user to confirm a prompt; the rest of the install does not.
    "$(tool set-default)" "$target" || true
}

case "${1:-build}" in
    build) build_app ;;
    test) run_tests ;;
    # One step after another (not &&): `set -e` is off inside a && chain, so
    # a failed compile would otherwise go on to install an incomplete app.
    install) run_tests; build_app; install_app; install_sublime ;;
    sublime) install_sublime ;;
    clean) rm -rf "$BUILD" ;;
    *) echo "usage: $0 [build|test|install|sublime|clean]" >&2; exit 2 ;;
esac
