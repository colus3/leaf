package app.leaf

import android.content.Context
import android.net.Uri
import androidx.documentfile.provider.DocumentFile
import java.io.File

/**
 * SAF 트리 <-> 앱 내부 폴더 복사. JGit은 java.io.File 이 필요하고 SAF Uri는 File이 아니므로
 * 볼트(.git 포함)는 앱 내부 저장소(filesDir)에 두고, SAF 폴더는 가져오기/내보내기 용도로만 쓴다.
 */
object Saf {
    fun importTree(ctx: Context, tree: Uri, dest: File) {
        copyIn(ctx, DocumentFile.fromTreeUri(ctx, tree) ?: return, dest)
    }

    private fun copyIn(ctx: Context, src: DocumentFile, dest: File) {
        dest.mkdirs()
        for (c in src.listFiles()) {
            val name = c.name ?: continue
            if (c.isDirectory) copyIn(ctx, c, File(dest, name))
            else ctx.contentResolver.openInputStream(c.uri)?.use { i -> File(dest, name).outputStream().use { i.copyTo(it) } }
        }
    }
}
