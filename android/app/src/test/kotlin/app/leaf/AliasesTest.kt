package app.leaf

import org.junit.Assert.assertEquals
import org.junit.Test

class AliasesTest {
    @Test fun inlineAndBlock() {
        assertEquals(listOf("트랜스포머", "TF"), Aliases.extract("---\ntitle: T\naliases: [트랜스포머, \"TF\"]\n---\n본문"))
        assertEquals(listOf("a", "b"), Aliases.extract("---\naliases:\n  - a\n  - 'b'\n---\n"))
        assertEquals(emptyList<String>(), Aliases.extract("본문만"))
    }
}
