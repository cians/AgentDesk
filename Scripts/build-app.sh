#!/bin/bash
# Builds dist/AgentDesk.app.
#   --release   optimised build (default: debug, which includes the automation channel)
#   --run       open the app afterwards
#   --install   copy it to /Applications afterwards
set -euo pipefail
cd "$(dirname "$0")/.."

configuration=debug run=false install=false
for argument in "$@"; do
    case "$argument" in
        --release) configuration=release ;;
        --run) run=true ;;
        --install) install=true ;;
        *) echo "unknown option: $argument" >&2; exit 64 ;;
    esac
done

swift build --configuration "$configuration" --product AgentDesk
products=$(swift build --configuration "$configuration" --show-bin-path)

app=dist/AgentDesk.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/zh-Hans.lproj"
cp "$products/AgentDesk" "$app/Contents/MacOS/"
cp Resources/Info.plist "$app/Contents/"
cp -R "$products/AgentDesk_TranscriptUI.bundle" "$app/Contents/Resources/"
# Makes AppKit pick Chinese for the menus and panels it provides.
printf 'CFBundleDisplayName = "AgentDesk";\n' > "$app/Contents/Resources/zh-Hans.lproj/InfoPlist.strings"

xcrun actool Resources/AppIcon.icon --compile "$app/Contents/Resources" --app-icon AppIcon \
    --platform macosx --minimum-deployment-target 26.0 --output-partial-info-plist /dev/null \
    --output-format human-readable-text > /dev/null

# A stable identity keeps privacy permissions and keychain access across rebuilds.
identity=$(security find-identity -v -p codesigning | awk '/Apple Development|Developer ID Application/ { print $2; exit }')
codesign --force --sign "${identity:--}" --timestamp=none "$app"

echo "Built $PWD/$app ($configuration)"
if $install; then
    osascript -e 'quit app id "dev.agentdesk.AgentDesk"' > /dev/null 2>&1 || true
    rm -rf /Applications/AgentDesk.app
    cp -R "$app" /Applications/
    app=/Applications/AgentDesk.app
    echo "Installed $app"
fi
if $run; then open "$app"; fi
