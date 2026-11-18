package app.leaf

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.webkit.MimeTypeMap
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import java.io.ByteArrayInputStream
import java.io.File

/**
 * 렌더러 계약(leaf://app, leaf://vault, leaf://wikilink)을 https://appassets.androidplatform.net 로 옮긴 구현.
 * - /app/<경로>      assets/leaf-renderer (빌드 시 shared/renderer/web 복사본)
 * - /vault/<경로>    볼트 파일. .md/텍스트는 HTML 껍데기, ?raw는 원본
 * - /wikilink/<이름> 이름으로 파일 검색
 * leaf.js가 만든 leaf:// 하위 리소스(이미지, mermaid)도 같은 규칙으로 처리한다.
 * (WebViewAssetLoader는 /app 용으로 쓸 수 있지만 vault 래핑이 필요해 직접 가로챈다.)
 */
class LeafWebClient(private val ctx: Context, private val vault: () -> File?) : WebViewClient() {
    /** window.LEAF.pages 로 넘길 볼트 상대경로 목록(없는 위키링크 표시용). */
    fun refreshPages() {
        val v = vault() ?: return
        RenderPage.pages = v.walkTopDown().onEnter { it.name != ".git" }.filter { it.isFile }.map { it.relativeTo(v).path }.toList()
        aliasIndex = buildMap {
            v.walkTopDown().onEnter { it.name != ".git" }.filter { it.isFile && it.extension.lowercase() == "md" }.forEach { f ->
                for (a in Aliases.extract(f.readText())) putIfAbsent(key(a), f)
            }
        }
        RenderPage.aliases = aliasIndex.keys.toList()
    }

    /** 별칭 → 문서. 접미사·확장자 변형 없이 NFC+소문자 그대로가 키(core 규칙). */
    private var aliasIndex: Map<String, File> = emptyMap()
    private fun key(s: String) = java.text.Normalizer.normalize(s.trim(), java.text.Normalizer.Form.NFC).lowercase()

    private val textExt = setOf("md", "markdown", "txt", "json", "yaml", "yml", "csv", "log")

    override fun shouldInterceptRequest(view: WebView, req: WebResourceRequest): WebResourceResponse? {
        val u = req.url
        val ours = (u.scheme == "https" && u.host == "appassets.androidplatform.net") || u.scheme == "leaf"
        if (!ours) return null
        // https: /app/x  |  leaf: leaf://app/x (host=app)
        val segs = if (u.scheme == "leaf") listOf(u.host ?: "") + u.pathSegments else u.pathSegments
        if (segs.isEmpty()) return notFound()
        val rest = segs.drop(1).joinToString("/")
        return when (segs[0]) {
            "app" -> runCatching { ctx.assets.open("leaf-renderer/$rest") }.getOrNull()
                ?.let { WebResourceResponse(mime(rest), "utf-8", it) } ?: notFound()
            "vault" -> vault()?.let { serve(File(it, rest), it, u) } ?: notFound()
            "wikilink" -> vault()?.let { v -> find(v, rest)?.let { serve(it, v, u) } } ?: notFound()
            else -> notFound()
        }
    }

    private fun serve(f: File, root: File, u: Uri): WebResourceResponse {
        // 경로 탈출 방지
        if (!f.canonicalPath.startsWith(root.canonicalPath) || !f.isFile) return notFound()
        val ext = f.extension.lowercase()
        if (ext in textExt && u.getQueryParameter("raw") == null) {
            val mode = if (ext == "md" || ext == "markdown") "markdown" else "code"
            val html = RenderPage.html(f.readText(), mode, ext.takeIf { mode == "code" }, f.name)
            return WebResourceResponse("text/html", "utf-8", ByteArrayInputStream(html.toByteArray()))
        }
        return WebResourceResponse(mime(f.name), null, f.inputStream())
    }

    /** 이름(확장자 유무 무관)으로 파일을 찾는다. 실제 해석은 core의 위키링크 규칙을 따라야 한다. */
    private fun find(root: File, name: String): File? =
        root.walkTopDown().firstOrNull { it.isFile && (it.name == name || it.nameWithoutExtension == name) }
            ?: aliasIndex[key(name)]

    private fun mime(path: String) = when (path.substringAfterLast('.').lowercase()) {
        "js", "mjs" -> "text/javascript"
        "css" -> "text/css"
        "woff2" -> "font/woff2"
        else -> MimeTypeMap.getSingleton().getMimeTypeFromExtension(path.substringAfterLast('.').lowercase()) ?: "application/octet-stream"
    }

    private fun notFound() = WebResourceResponse("text/plain", "utf-8", 404, "Not Found", emptyMap(), ByteArrayInputStream(ByteArray(0)))

    /** 링크 클릭 가로채기: leaf://와 앱 내 https는 앱 내 탐색, 그 외 http(s)는 외부 브라우저. */
    override fun shouldOverrideUrlLoading(view: WebView, req: WebResourceRequest): Boolean {
        val u = req.url
        if (u.scheme == "leaf") {
            // leaf://wikilink/<이름>#앵커 → https 로 변환해 앱 내 탐색
            view.loadUrl(Uri.Builder().scheme("https").authority("appassets.androidplatform.net")
                .path("/" + u.host + u.encodedPath).encodedFragment(u.encodedFragment).build().toString())
            return true
        }
        if (u.host == "appassets.androidplatform.net") return false
        ctx.startActivity(Intent(Intent.ACTION_VIEW, u).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        return true
    }
}
