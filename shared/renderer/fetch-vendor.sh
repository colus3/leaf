#!/usr/bin/env bash
# 렌더러가 쓰는 JS/CSS 라이브러리를 npm에서 받아 shared/renderer/web/vendor 로 복사한다.
# 앱은 완전 오프라인으로 렌더링하므로 모든 라이브러리를 번들에 포함한다.
set -euo pipefail
DEST="$(cd "$(dirname "$0")" && pwd)/web/vendor"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cd "$WORK"
npm init -y >/dev/null
npm install --silent --ignore-scripts \
  markdown-it@14.1.0 markdown-it-footnote@4.0.0 markdown-it-task-lists@2.1.1 \
  markdown-it-texmath@1.0.0 katex@0.16.22 @highlightjs/cdn-assets@11.11.1 mermaid@11.12.0

N="$WORK/node_modules"
rm -rf "$DEST" && mkdir -p "$DEST/katex/fonts" "$DEST/hljs"
cp "$N/markdown-it/dist/markdown-it.min.js"                 "$DEST/"
cp "$N/markdown-it-footnote/dist/markdown-it-footnote.min.js" "$DEST/"
cp "$N/markdown-it-task-lists/dist/markdown-it-task-lists.min.js" "$DEST/"
cp "$N/markdown-it-texmath/texmath.js"                      "$DEST/"
cp "$N/mermaid/dist/mermaid.min.js"                         "$DEST/"
cp "$N/katex/dist/katex.min.js" "$N/katex/dist/katex.min.css" "$DEST/katex/"
cp "$N/katex/dist/fonts/"*.woff2                            "$DEST/katex/fonts/"
cp "$N/@highlightjs/cdn-assets/highlight.min.js"            "$DEST/hljs/"
cp "$N/@highlightjs/cdn-assets/styles/github.min.css"       "$DEST/hljs/github.css"
cp "$N/@highlightjs/cdn-assets/styles/github-dark.min.css"  "$DEST/hljs/github-dark.css"
echo "vendor → $DEST"
