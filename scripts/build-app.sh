#!/bin/bash
set -euo pipefail
if [[ $# -gt 2 || ($# -ge 1 && "$1" != "--preview") ]]; then
    echo "Usage: scripts/build-app.sh [--preview [source-directory]]" >&2
    exit 2
fi
# A workflow can package an existing source tag without moving the tag.
cd "${2:-$(dirname "$0")/..}"

identity="${CODESIGN_IDENTITY:-}"
if [[ "${1:-}" == "--preview" ]]; then
    [[ "$(uname -m)" == arm64 ]] || { echo "请使用原生 Apple 芯片 Mac 构建预览版。" >&2; exit 1; }
    identity="-"
elif [[ -z "$identity" ]]; then
    identity="$(security find-identity -v -p codesigning | awk '/"Apple Development:/ { print $2 }')"
    if [[ ! "$identity" =~ ^[0-9a-fA-F]{40}$ ]]; then
        echo "未找到唯一有效的 Apple Development 身份。请用 CODESIGN_IDENTITY 指定本机签名证书。" >&2
        exit 1
    fi
elif [[ "$identity" == "-" ]]; then
    echo "临时签名无法稳定继承系统权限。请使用代码签名证书。" >&2
    exit 1
fi

swift build -c release --product DeepDarkDive
bin="$(swift build -c release --show-bin-path)"
mkdir -p dist
stage="$(mktemp -d "$PWD/dist/.package.XXXXXXXX")"
mounted=""
cleanup() {
    if [[ -n "$mounted" ]]; then
        hdiutil detach "$mounted" -quiet || return 1
    fi
    rm -rf -- "$stage"
}
trap cleanup EXIT
app="$stage/Deep Dark Dive.app"
installed="$PWD/dist/Deep Dark Dive.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" .build/AppIcon.iconset
plutil -lint Resources/Info.plist
cp Resources/Info.plist "$app/Contents/Info.plist"
if [[ -f Resources/Freefall-LICENSE.txt ]]; then
    cp Resources/Freefall-LICENSE.txt "$app/Contents/Resources/"
fi
if grep -q 'swift-ai-sdk.git' Package.swift; then
    cp .build/checkouts/swift-ai-sdk/LICENSE "$app/Contents/Resources/Swift-AI-SDK-LICENSE.txt"
fi
install -m 755 "$bin/DeepDarkDive" "$app/Contents/MacOS/DeepDarkDive"
xcrun swift scripts/icon.swift .build/AppIcon.iconset
iconutil --convert icns .build/AppIcon.iconset --output "$app/Contents/Resources/AppIcon.icns"
# A downloadable preview must never contain a developer's personal certificate
# or replace the stable, locally signed application.
if [[ "$identity" == "-" ]]; then
    executable="$app/Contents/MacOS/DeepDarkDive"
    arch="$(xcrun lipo -archs "$executable")"
    [[ "$arch" == arm64 ]] || { echo "预览包需要 Apple 芯片构建环境。" >&2; exit 1; }
    version="$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")"
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 1
    name="Deep-Dark-Dive-v$version-macos-$arch.dmg"
    destination="$PWD/dist/v$version-preview"
    xcrun strip -S -x "$executable"
    codesign --force --sign - --options runtime --timestamp=none "$app"
    codesign --verify --deep --strict --verbose "$app"
    if LC_ALL=C grep -aE '(/Users/|/Volumes/|--verify-input|--fixture-windows)' "$executable" >/dev/null; then
        echo "预览包包含构建路径或测试入口，未生成归档。" >&2
        exit 1
    fi
    mkdir "$stage/image" "$stage/check"
    mv "$app" "$stage/image/"
    ln -s /Applications "$stage/image/Applications"
    hdiutil create -quiet -volname "Deep Dark Dive" -srcfolder "$stage/image" \
        -fs HFS+ -format UDZO "$stage/$name"
    hdiutil verify -quiet "$stage/$name"
    hdiutil attach -quiet -readonly -nobrowse -mountpoint "$stage/check" "$stage/$name"
    mounted="$stage/check"
    packaged="$mounted/Deep Dark Dive.app"
    [[ "$(readlink "$mounted/Applications")" == /Applications ]]
    codesign --verify --deep --strict --verbose "$packaged"
    diff -qr "$stage/image/Deep Dark Dive.app" "$packaged"
    hdiutil detach -quiet "$mounted"
    mounted=""
    (cd "$stage" && shasum -a 256 "$name" > SHA256SUMS.txt)
    mkdir -p "$destination"
    mv "$stage/$name" "$stage/SHA256SUMS.txt" "$destination/"
    (cd "$destination" && shasum -a 256 -c SHA256SUMS.txt)
    printf '%s\n' "$destination/$name" "$destination/SHA256SUMS.txt"
    exit 0
fi

codesign --force --sign "$identity" --timestamp=none "$app"
codesign --verify --strict --verbose "$app"

if [[ -d "$installed" ]]; then
    codesign --verify --strict "$installed"
    requirement="$(codesign -d -r- "$installed" 2>&1 | sed -n 's/.*designated => //p')"
    [[ -n "$requirement" ]] || exit 1
    if [[ "$requirement" != "cdhash "* ]]; then
        codesign --verify --strict -R="$requirement" "$app" || {
            echo "签名身份已改变，保留现用应用包。" >&2
            exit 1
        }
    fi
    # Swap entire bundles on the same volume. Never overwrite the running executable in place.
    xcrun swift -e 'import Darwin
        if renamex_np(CommandLine.arguments[1], CommandLine.arguments[2], UInt32(RENAME_SWAP)) != 0 {
            perror("renamex_np"); exit(1)
        }' "$app" "$installed"
else
    mv "$app" "$installed"
fi
printf '%s\n' "$installed"
