package app.leaf

import org.eclipse.jgit.api.Git
import org.eclipse.jgit.transport.UsernamePasswordCredentialsProvider
import java.io.File

/** JGit 래퍼. HTTPS + PAT 전용. 볼트는 반드시 java.io.File 경로(앱 내부 저장소)여야 한다. */
object GitOps {
    private fun cred(pat: String) = UsernamePasswordCredentialsProvider("x-access-token", pat)

    fun clone(url: String, dir: File, pat: String) {
        Git.cloneRepository().setURI(url).setDirectory(dir).setCredentialsProvider(cred(pat)).call().close()
    }

    fun pull(dir: File, pat: String) = Git.open(dir).use { it.pull().setCredentialsProvider(cred(pat)).call().isSuccessful }

    fun commitAll(dir: File, message: String, name: String, email: String) = Git.open(dir).use {
        it.add().addFilepattern(".").call()
        it.add().setUpdate(true).addFilepattern(".").call() // 삭제 반영
        it.commit().setMessage(message).setAuthor(name, email).call().name
    }

    fun push(dir: File, pat: String) = Git.open(dir).use { it.push().setCredentialsProvider(cred(pat)).call().toList() }
}
