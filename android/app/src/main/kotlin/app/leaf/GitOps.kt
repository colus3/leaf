package app.leaf

import org.eclipse.jgit.api.Git
import org.eclipse.jgit.dircache.DirCacheCheckout
import org.eclipse.jgit.lib.CommitBuilder
import org.eclipse.jgit.lib.Constants
import org.eclipse.jgit.lib.PersonIdent
import org.eclipse.jgit.lib.RefUpdate
import org.eclipse.jgit.merge.MergeStrategy
import org.eclipse.jgit.merge.ResolveMerger
import org.eclipse.jgit.revwalk.RevWalk
import org.eclipse.jgit.transport.RemoteRefUpdate
import org.eclipse.jgit.transport.UsernamePasswordCredentialsProvider
import org.eclipse.jgit.treewalk.CanonicalTreeParser
import java.io.File

/** core README "git pull 병합 규칙"의 오류 종류. files는 충돌/겹침 파일 상대경로. */
class GitError(val kind: String, message: String, val files: List<String> = emptyList()) : Exception(message)

/** JGit 래퍼. HTTPS + PAT 전용. 볼트는 반드시 java.io.File 경로(앱 내부 저장소)여야 한다. */
object GitOps {
    private fun cred(pat: String) = UsernamePasswordCredentialsProvider("x-access-token", pat)

    fun clone(url: String, dir: File, pat: String) {
        Git.cloneRepository().setURI(url).setDirectory(dir).setCredentialsProvider(cred(pat)).call().close()
    }

    /** 결과: up_to_date | fast_forwarded | merged. 충돌·로컬 변경 겹침은 GitError(conflict/local_changes). */
    fun pull(dir: File, pat: String): String = Git.open(dir).use { git ->
        val repo = git.repository
        val branch = repo.branch
        val head = repo.resolve("HEAD") ?: throw GitError("error", "HEAD 없음")
        if (repo.fullBranch?.startsWith("refs/heads/") != true) throw GitError("error", "detached HEAD")
        git.fetch().setRemote("origin").setCredentialsProvider(cred(pat)).call()
        val theirs = repo.resolve("refs/remotes/origin/$branch") ?: return "up_to_date"
        RevWalk(repo).use { rw ->
            val ours = rw.parseCommit(head); val their = rw.parseCommit(theirs)
            if (rw.isMergedInto(their, ours)) return "up_to_date"
            val ff = rw.isMergedInto(ours, their)
            // 1) 메모리에서 병합: 작업 트리·인덱스·HEAD는 건드리지 않는다.
            val targetTree = if (ff) their.tree.id else {
                val m = MergeStrategy.RECURSIVE.newMerger(repo, true)
                if (!m.merge(ours, their)) {
                    val files = ((m as? ResolveMerger)?.unmergedPaths ?: emptyList<String>()).distinct().sorted()
                    throw GitError("conflict", "충돌이 있어 병합하지 않았다", files)
                }
                m.resultTreeId
            }
            // 3) 로컬 변경 검사: (HEAD→목표) diff 경로 ∩ status(untracked 포함)
            val changed = repo.newObjectReader().use { r ->
                val a = CanonicalTreeParser().apply { reset(r, ours.tree.id) }
                val b = CanonicalTreeParser().apply { reset(r, targetTree) }
                git.diff().setOldTree(a).setNewTree(b).call().flatMap { listOf(it.oldPath, it.newPath) }.toSet()
            }
            val st = git.status().call()
            val dirty = (st.modified + st.added + st.changed + st.removed + st.missing + st.untracked + st.conflicting).toSet()
            val overlap = (changed intersect dirty).sorted()
            if (overlap.isNotEmpty()) throw GitError("local_changes", "로컬 변경과 겹친다", overlap)
            // 4) SAFE checkout 후 ref 이동 / 병합 커밋
            DirCacheCheckout(repo, ours.tree.id, repo.lockDirCache(), targetTree).apply { setFailOnConflict(true) }.checkout()
            val newId = if (ff) their.id else {
                val who = PersonIdent(repo.config.getString("user", null, "name") ?: "Leaf", repo.config.getString("user", null, "email") ?: "leaf@localhost")
                val cb = CommitBuilder().apply {
                    setTreeId(targetTree); setParentIds(ours.id, their.id); author = who; committer = who
                    message = "Merge remote-tracking branch 'origin/$branch'"
                }
                repo.newObjectInserter().use { ins -> ins.insert(cb).also { ins.flush() } }
            }
            val ru = repo.updateRef("HEAD").apply { setNewObjectId(newId); setRefLogMessage("pull", false) }
            if (ru.update() == RefUpdate.Result.REJECTED) throw GitError("error", "ref 갱신 거부")
            return if (ff) "fast_forwarded" else "merged"
        }
    }

    fun commitAll(dir: File, message: String, name: String, email: String) = Git.open(dir).use {
        it.add().addFilepattern(".").call()
        it.add().setUpdate(true).addFilepattern(".").call() // 삭제 반영
        it.commit().setMessage(message).setAuthor(name, email).call().name
    }

    /** 원격이 앞서 거부되면 GitError(conflict): 먼저 pull 하게 안내한다. */
    fun push(dir: File, pat: String) = Git.open(dir).use { g ->
        val res = g.push().setCredentialsProvider(cred(pat)).call().toList()
        val bad = res.flatMap { it.remoteUpdates }.firstOrNull { it.status != RemoteRefUpdate.Status.OK && it.status != RemoteRefUpdate.Status.UP_TO_DATE }
        if (bad != null) throw GitError("conflict", "push 거부(${bad.status}): 먼저 pull 하세요")
        res
    }
}
