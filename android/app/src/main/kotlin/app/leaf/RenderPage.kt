package app.leaf

import org.json.JSONObject

/** markdown/코드 문서를 감싸는 HTML 껍데기. iOS의 RenderPage.swift와 같은 구조. */
object RenderPage {
    @Volatile var pages: List<String> = emptyList()
    @Volatile var aliases: List<String> = emptyList()
    const val BASE = "https://appassets.androidplatform.net"

    fun html(source: String, mode: String, language: String?, title: String): String {
        val json = JSONObject().put("mode", mode).put("source", source).put("language", language ?: JSONObject.NULL)
            .put("pages", org.json.JSONArray(pages)).put("aliases", org.json.JSONArray(aliases)).put("wikilinkBase", "$BASE/wikilink/").put("appBase", "$BASE/app/") // design 확장: leaf:// 대신 https 접두어
            .toString().replace("</", "<\\/") // 문서 안의 </script> 방지
        val app = "$BASE/app"
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta name="color-scheme" content="light dark">
        <title>${title.replace("&", "&amp;").replace("<", "&lt;")}</title>
        <link rel="stylesheet" href="$app/vendor/katex/katex.min.css">
        <link rel="stylesheet" href="$app/vendor/hljs/github.css" media="(prefers-color-scheme: light)">
        <link rel="stylesheet" href="$app/vendor/hljs/github-dark.css" media="(prefers-color-scheme: dark)">
        <link rel="stylesheet" href="$app/leaf.css"></head>
        <body><article id="leaf-doc" class="leaf-doc"></article>
        <script>window.LEAF = $json;</script>
        <script src="$app/vendor/markdown-it.min.js"></script>
        <script src="$app/vendor/markdown-it-footnote.min.js"></script>
        <script src="$app/vendor/markdown-it-task-lists.min.js"></script>
        <script src="$app/vendor/katex/katex.min.js"></script>
        <script src="$app/vendor/texmath.js"></script>
        <script src="$app/vendor/hljs/highlight.min.js"></script>
        <script src="$app/leaf.js"></script></body></html>
        """.trimIndent()
    }
}
