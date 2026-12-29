#!/bin/bash
set -euo pipefail

# Only the publish job receives write permission. Never take a local distribution path.
[[ "${GITHUB_ACTIONS:-}" == true && "${RUNNER_ENVIRONMENT:-}" == github-hosted ]] || {
    echo "预览包仅由 GitHub 托管的发布任务上传。" >&2
    exit 2
}
[[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ && "$EXPECTED_SUM" =~ ^[0-9a-f]{64}$ ]]
export GH_REPO="$GITHUB_REPOSITORY"
[[ "$(gh api "repos/$GH_REPO/commits/$TAG" --jq .sha)" == "$SOURCE_COMMIT" ]]

base="Deep-Dark-Dive-$TAG-macos-arm64"
image="$base.dmg"
url="$GITHUB_SERVER_URL/$GH_REPO"
docs="$url/blob/$GITHUB_SHA/docs"
cd package
printf '%s  %s\n' "$EXPECTED_SUM" "$image" | cmp - SHA256SUMS.txt
shasum -a 256 -c SHA256SUMS.txt
cat > notes.md <<EOF
**Apple 芯片 · macOS 14 及以上 · 需要本机 OpenAI 兼容模型服务**

## 下载与安装

下载 [$image]($url/releases/download/$TAG/$image) 和 [SHA256SUMS.txt]($url/releases/download/$TAG/SHA256SUMS.txt)。校验通过后打开 DMG，把 Deep Dark Dive 拖到 Applications，推出磁盘映像，再从「应用程序」启动。

**预览包使用临时签名，未经 Apple 公证。** macOS 可能阻止首次打开，请先阅读[安装与安全提示]($docs/installation.md)。只读观察无需输入监控。实验性操作默认关闭，退出后重置。

[使用指南]($docs/guide.md) · [从源码构建]($docs/development.md) · [GitHub Actions 构建记录]($url/actions/runs/$GITHUB_RUN_ID) · [应用源码]($url/tree/$SOURCE_COMMIT)

SHA-256

    $EXPECTED_SUM  $image

## 本版变化

EOF
awk -v tag="$TAG" '
    /^## \[/ { selected = index($0, "## [" tag "]") == 1; next }
    selected { print }
' ../CHANGELOG.md | sed "s|(docs/|($docs/|g" > changes.md
grep -q '[^[:space:]]' changes.md
cat changes.md >> notes.md

if gh release view "$TAG" --json isPrerelease,isImmutable,assets > metadata.json; then
    jq -e '.isPrerelease and (.isImmutable | not)' metadata.json > /dev/null
else
    gh release create "$TAG" --verify-tag --target "$SOURCE_COMMIT" --draft --prerelease \
        --title "Deep Dark Dive $TAG 预览版" --notes-file notes.md
fi

# Read the image back before replacing the checksum or retiring the previous ZIP.
gh release upload "$TAG" "$image" --clobber
gh release download "$TAG" --pattern "$image" --dir check
cmp "$image" "check/$image"
gh release upload "$TAG" SHA256SUMS.txt --clobber
gh release download "$TAG" --pattern SHA256SUMS.txt --dir check
cmp SHA256SUMS.txt check/SHA256SUMS.txt
(cd check && shasum -a 256 -c SHA256SUMS.txt)
gh release edit "$TAG" --verify-tag --prerelease --latest=false --draft=false --notes-file notes.md
if jq -e --arg name "$base.zip" 'any(.assets[]?; .name == $name)' metadata.json > /dev/null; then
    gh release delete-asset "$TAG" "$base.zip" --yes
fi
echo "[$TAG]($url/releases/tag/$TAG) · $SOURCE_COMMIT · SHA-256 $EXPECTED_SUM" >> "$GITHUB_STEP_SUMMARY"
