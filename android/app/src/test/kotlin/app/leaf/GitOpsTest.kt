package app.leaf

import org.eclipse.jgit.api.Git
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/** 로컬 bare repo로 clone/commit/push/pull 병합 규칙을 확인한다. file:// 이라 PAT은 쓰이지 않는다. */
class GitOpsTest {
    @get:Rule val tmp = TemporaryFolder()

    private fun setup(): Triple<String, File, File> {
        val bare = tmp.newFolder("bare.git"); Git.init().setBare(true).setInitialBranch("main").setDirectory(bare).call().close()
        val seed = tmp.newFolder("seed")
        Git.init().setDirectory(seed).setInitialBranch("main").call().use { g ->
            File(seed, "a.md").writeText("a\n"); File(seed, "b.md").writeText("b\n")
            g.add().addFilepattern(".").call(); g.commit().setMessage("init").setAuthor("t", "t@t").call()
            g.push().setRemote(bare.toURI().toString()).add("main").call()
        }
        val url = bare.toURI().toString()
        val c1 = File(tmp.root, "c1"); val c2 = File(tmp.root, "c2")
        GitOps.clone(url, c1, ""); GitOps.clone(url, c2, "")
        return Triple(url, c1, c2)
    }

    @Test fun cloneCommitPushPull() {
        val (_, c1, c2) = setup()
        File(c1, "a.md").writeText("a2\n")
        GitOps.commitAll(c1, "edit a", "t", "t@t"); GitOps.push(c1, "")
        assertEquals("fast_forwarded", GitOps.pull(c2, ""))
        assertEquals("a2\n", File(c2, "a.md").readText())
        assertEquals("up_to_date", GitOps.pull(c2, ""))
    }

    @Test fun divergedMergeAndConflict() {
        val (_, c1, c2) = setup()
        File(c1, "a.md").writeText("A1\n"); GitOps.commitAll(c1, "a", "t", "t@t"); GitOps.push(c1, "")
        File(c2, "b.md").writeText("B2\n"); GitOps.commitAll(c2, "b", "t", "t@t")
        assertEquals("merged", GitOps.pull(c2, ""))
        assertEquals("A1\n", File(c2, "a.md").readText()); assertEquals("B2\n", File(c2, "b.md").readText())
        GitOps.push(c2, "")
        // 충돌
        GitOps.pull(c1, "")
        File(c1, "a.md").writeText("A-c1\n"); GitOps.commitAll(c1, "x", "t", "t@t"); GitOps.push(c1, "")
        File(c2, "a.md").writeText("A-c2\n"); GitOps.commitAll(c2, "y", "t", "t@t")
        val e = runCatching { GitOps.pull(c2, "") }.exceptionOrNull() as GitError
        assertEquals("conflict", e.kind); assertEquals(listOf("a.md"), e.files)
        assertEquals("A-c2\n", File(c2, "a.md").readText()) // 작업 트리 불변
    }

    @Test fun localChangesOverlap() {
        val (_, c1, c2) = setup()
        File(c1, "a.md").writeText("remote\n"); GitOps.commitAll(c1, "a", "t", "t@t"); GitOps.push(c1, "")
        File(c2, "a.md").writeText("dirty\n")
        val e = runCatching { GitOps.pull(c2, "") }.exceptionOrNull() as GitError
        assertEquals("local_changes", e.kind); assertEquals(listOf("a.md"), e.files)
        assertEquals("dirty\n", File(c2, "a.md").readText())
    }
}
