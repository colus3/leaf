package app.leaf

import android.annotation.SuppressLint
import android.os.Bundle
import android.webkit.WebView
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.*
import androidx.compose.ui.graphics.Color
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import java.io.File
import kotlin.concurrent.thread

class MainActivity : ComponentActivity() {
    private val vaultDir by lazy { File(filesDir, "vault") }

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        seedSample()
        setContent {
            MaterialTheme(colorScheme = if (isSystemInDarkTheme()) darkColorScheme(primary = Color(0xFF6CC68B), onPrimary = Color(0xFF10170F), background = Color(0xFF1A1C19), surface = Color(0xFF23261F))
                else lightColorScheme(primary = Color(0xFF2F7D4A), onPrimary = Color.White, background = Color(0xFFFBFAF6), surface = Color(0xFFF1EFE7))) { // design/tokens/tokens.json
                var status by remember { mutableStateOf("") }
                var url by remember { mutableStateOf("") }
                var pat by remember { mutableStateOf("") }
                Column(Modifier.fillMaxSize().systemBarsPadding()) {
                    // 가능성 확인용 최소 git 컨트롤. clone은 앱 내부 저장소로 한다.
                    Row(Modifier.padding(8.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedTextField(url, { url = it }, label = { Text("https repo URL") }, modifier = Modifier.weight(1f), singleLine = true)
                        OutlinedTextField(pat, { pat = it }, label = { Text("PAT") }, modifier = Modifier.weight(1f), singleLine = true)
                    }
                    Row(Modifier.padding(horizontal = 8.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        fun run(label: String, block: () -> Any?) = thread {
                            status = "$label..."
                            status = runCatching { block(); "$label 완료" }.getOrElse { "$label 실패: ${it.message}" }
                        }
                        Button({ run("clone") { vaultDir.deleteRecursively(); GitOps.clone(url, vaultDir, pat) } }) { Text("clone") }
                        Button({ run("pull") { GitOps.pull(vaultDir, pat).let { r -> if (r != "up_to_date") status = "pull: $r" } } }) { Text("pull") }
                        Button({ run("commit+push") { GitOps.commitAll(vaultDir, "Leaf android", "Leaf", "leaf@example.com"); GitOps.push(vaultDir, pat) } }) { Text("push") }
                    }
                    Text(status, Modifier.padding(8.dp))
                    AndroidView(modifier = Modifier.fillMaxSize(), factory = { c ->
                        WebView(c).apply {
                            settings.javaScriptEnabled = true // HTML 스크립트 완벽 지원 요구
                            settings.allowFileAccess = false
                            webViewClient = LeafWebClient(c) { vaultDir }.also { it.refreshPages() }
                            loadUrl("${RenderPage.BASE}/vault/wiki/index.md")
                        }
                    })
                }
            }
        }
    }

    /** 첫 실행 때 샘플 볼트를 내부 저장소로 복사해 렌더링을 확인한다. (빌드 시 shared/samples 를 assets/leaf-sample 로 넣어야 함) */
    private fun seedSample() {
        if (vaultDir.exists()) return
        fun copy(path: String, dest: File) {
            val list = assets.list(path) ?: return
            if (list.isEmpty()) { dest.parentFile?.mkdirs(); assets.open(path).use { i -> dest.outputStream().use { i.copyTo(it) } } }
            else list.forEach { copy("$path/$it", File(dest, it)) }
        }
        copy("leaf-sample", vaultDir)
    }
}
