package com.bpb

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class CoreLogTest {
    @get:Rule
    val folder = TemporaryFolder()

    private fun log(text: String): File = folder.newFile().also { it.writeText(text) }

    private fun readAll(file: File, limit: Int): String {
        val text = StringBuilder()
        var offset = 0L
        var head = ""
        while (true) {
            val chunk = CoreLog.read(file, offset, head, limit)
            if (chunk.text.isEmpty()) return text.toString()
            text.append(chunk.text)
            offset = chunk.offset
            head = chunk.head
        }
    }

    @Test
    fun `a log far over 64 KB is read whole in several reads`() {
        val lines = (0 until 6000).joinToString("\n", postfix = "\n") { "line $it ${"x".repeat(40)}" }
        assertEquals(lines, readAll(log(lines), 4096))
    }

    @Test
    fun `a read after the last one returns only what was appended`() {
        val file = log("first\nsecond\n")
        val first = CoreLog.read(file, 0, "")
        assertEquals("first\nsecond\n", first.text)
        assertFalse(first.reset)
        file.appendText("third\n")
        val next = CoreLog.read(file, first.offset, first.head)
        assertEquals("third\n", next.text)
        assertFalse(next.reset)
        val none = CoreLog.read(file, next.offset, next.head)
        assertEquals("", none.text)
        assertEquals(next.offset, none.offset)
    }

    @Test
    fun `a line that is not finished waits for its line break`() {
        val file = log("one\npart")
        val first = CoreLog.read(file, 0, "")
        assertEquals("one\n", first.text)
        file.appendText("ial\n")
        assertEquals("partial\n", CoreLog.read(file, first.offset, first.head).text)
    }

    @Test
    fun `a line longer than the window is returned whole`() {
        val long = "y".repeat(5000)
        assertEquals("$long\nshort\n", readAll(log("$long\nshort\n"), 100))
    }

    @Test
    fun `multi-byte characters are never split between reads`() {
        val text = (0 until 300).joinToString("\n", postfix = "\n") { "\u00fcn\u00efc\u00f6d\u00e9 \u65e5\u672c\u8a9e $it" }
        assertEquals(text, readAll(log(text), 37))
    }

    @Test
    fun `a file that was emptied and is shorter starts over`() {
        val file = log("old one\nold two\nold three\n")
        val first = CoreLog.read(file, 0, "")
        file.writeText("new\n")
        val next = CoreLog.read(file, first.offset, first.head)
        assertTrue(next.reset)
        assertEquals("new\n", next.text)
    }

    @Test
    fun `a new connection that already wrote more than before starts over too`() {
        val file = log("old first line\nold second\n")
        val first = CoreLog.read(file, 0, "")
        file.writeText("new first line\nnew second line, longer than the old ones\nthird\n")
        val next = CoreLog.read(file, first.offset, first.head)
        assertTrue(next.reset)
        assertTrue(next.text.startsWith("new first line\n"))
        assertTrue(next.text.endsWith("third\n"))
    }

    @Test
    fun `a missing file is empty, and a reset when something was shown`() {
        val missing = File(folder.root, "none.log")
        assertFalse(CoreLog.read(missing, 0, "").reset)
        assertTrue(CoreLog.read(missing, 10, "61").reset)
    }

    @Test
    fun `a blank first line still identifies the file`() {
        val file = log("\nafter\n")
        val first = CoreLog.read(file, 0, "")
        assertTrue(first.head.isNotEmpty())
        file.appendText("more\n")
        val next = CoreLog.read(file, first.offset, first.head)
        assertFalse(next.reset)
        assertEquals("more\n", next.text)
    }
}
