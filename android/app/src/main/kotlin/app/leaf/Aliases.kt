package app.leaf

/** frontmatter 의 aliases(또는 alias): `[a, b]`, `a, b` 한 줄 형태와 `- a` 줄 목록을 읽는다. (core title.rs 와 같은 규칙) */
object Aliases {
    fun extract(text: String): List<String> {
        val t = text.removePrefix("﻿")
        if (!t.startsWith("---")) return emptyList()
        val lines = t.lines()
        val end = lines.drop(1).indexOfFirst { it.trim() == "---" }
        if (end < 0) return emptyList()
        val fm = lines.subList(1, end + 1)
        val out = mutableListOf<String>()
        var i = 0
        while (i < fm.size) {
            val line = fm[i++]
            val idx = line.indexOf(':')
            if (idx < 0 || line.firstOrNull()?.isWhitespace() == true) continue
            if (line.substring(0, idx).trim().lowercase() !in setOf("aliases", "alias")) continue
            val value = line.substring(idx + 1).trim()
            if (value.isEmpty()) {
                while (i < fm.size && fm[i].trimStart().startsWith("-")) out += unquote(fm[i++].trimStart().removePrefix("-"))
            } else {
                value.removePrefix("[").removeSuffix("]").split(',').forEach { out += unquote(it) }
            }
        }
        return out.filter { it.isNotEmpty() }
    }

    private fun unquote(s: String) = s.trim().removeSurrounding("\"").removeSurrounding("'").trim()
}
