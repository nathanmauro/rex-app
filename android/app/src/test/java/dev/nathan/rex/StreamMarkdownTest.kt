package dev.nathan.rex

import dev.nathan.rex.state.MdBlock
import dev.nathan.rex.state.MdListItem
import dev.nathan.rex.state.MdSpan
import dev.nathan.rex.state.StreamMarkdown
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class StreamMarkdownTest {
    @Test
    fun `a reply with bullets, a paragraph and a fence becomes those blocks in order`() {
        val reply =
            """
            - **Controls:** every plain key goes to vim. `⌥R` restarts.
            - **One rough edge:** long snippets don't fit
              on a laptop screen.

            I haven't opened the vim page in your browser.

            To open the vim drills:

            ```
            open -na "Google Chrome" --args --profile-directory=Default
            ```
            """
                .trimIndent()

        val blocks = StreamMarkdown.parseBlocks(reply)

        assertEquals(4, blocks.size)

        val list = blocks[0] as MdBlock.ItemList

        assertEquals(2, list.items.size)
        assertEquals(
            "**Controls:** every plain key goes to vim. `⌥R` restarts.",
            list.items[0].text,
        )
        assertEquals(
            "**One rough edge:** long snippets don't fit\non a laptop screen.",
            list.items[1].text,
        )

        assertEquals(
            MdBlock.Paragraph("I haven't opened the vim page in your browser."),
            blocks[1],
        )
        assertEquals(MdBlock.Paragraph("To open the vim drills:"), blocks[2])
        assertEquals(
            MdBlock.CodeFence("", "open -na \"Google Chrome\" --args --profile-directory=Default"),
            blocks[3],
        )
    }

    @Test
    fun `a list keeps going across a blank line and ends at plain text`() {
        val blocks = StreamMarkdown.parseBlocks("1. one\n\n2. two\n\nafter")

        assertEquals(
            listOf(
                MdBlock.ItemList(listOf(MdListItem(0, "1.", "one"), MdListItem(0, "2.", "two"))),
                MdBlock.Paragraph("after"),
            ),
            blocks,
        )
    }

    @Test
    fun `nested items carry their depth, and task boxes become marks`() {
        val blocks =
            StreamMarkdown.parseBlocks("- top\n  - inner\n    - deepest\n- [x] done\n- [ ] todo")
        val items = (blocks.single() as MdBlock.ItemList).items

        assertEquals(listOf(0, 1, 2, 0, 0), items.map { it.depth })
        assertEquals("☑ done", items[3].text)
        assertEquals("☐ todo", items[4].text)
    }

    @Test
    fun `headings, rules and quotes are their own blocks`() {
        val blocks = StreamMarkdown.parseBlocks("## Plan\n\n---\n\n> quoted\n> again\n\n#hashtag")

        assertEquals(
            listOf(
                MdBlock.Heading(2, "Plan"),
                MdBlock.Rule,
                MdBlock.Quote("quoted\nagain"),
                MdBlock.Paragraph("#hashtag"),
            ),
            blocks,
        )
    }

    @Test
    fun `a fence cut off mid-stream still shows its code`() {
        val blocks = StreamMarkdown.parseBlocks("Run this:\n\n```kotlin\nval x = 1\nval y")

        assertEquals(MdBlock.CodeFence("kotlin", "val x = 1\nval y"), blocks.last())
    }

    @Test
    fun `a fence indented under a list item loses the indent`() {
        val blocks = StreamMarkdown.parseBlocks("- step\n\n  ```sh\n  ls -la\n    nested\n  ```")

        assertEquals(MdBlock.CodeFence("sh", "ls -la\n  nested"), blocks.last())
    }

    @Test
    fun `a pipe table becomes a header and rows`() {
        val blocks =
            StreamMarkdown.parseBlocks(
                "| Key | What |\n|---|:--|\n| `a\\|b` | either |\n| c | d |\n\nend",
            )

        assertEquals(
            MdBlock.Table(
                listOf("Key", "What"),
                listOf(listOf("`a|b`", "either"), listOf("c", "d")),
            ),
            blocks[0],
        )
        assertEquals(MdBlock.Paragraph("end"), blocks[1])
    }

    @Test
    fun `inline styles nest and code stays as written`() {
        val spans = StreamMarkdown.parseInline("**Controls:** use `a*b*c` and *this **too***.")

        assertEquals(
            listOf(
                MdSpan("Controls:", bold = true),
                MdSpan(" use "),
                MdSpan("a*b*c", code = true),
                MdSpan(" and "),
                MdSpan("this ", italic = true),
                MdSpan("too", bold = true, italic = true),
                MdSpan("."),
            ),
            spans,
        )
    }

    @Test
    fun `three stars close a bold and an italic at once`() {
        assertEquals(
            listOf(MdSpan("both", bold = true, italic = true)),
            StreamMarkdown.parseInline("***both***"),
        )
        assertEquals(
            listOf(MdSpan("bold ", bold = true), MdSpan("too", bold = true, italic = true)),
            StreamMarkdown.parseInline("**bold *too***"),
        )
    }

    @Test
    fun `a star that never closes inside emphasis is text`() {
        assertEquals(
            listOf(MdSpan("pass *args here", bold = true)),
            StreamMarkdown.parseInline("**pass *args here**"),
        )
        assertEquals(
            listOf(MdSpan("2**10 is 1024", italic = true)),
            StreamMarkdown.parseInline("*2**10 is 1024*"),
        )
    }

    @Test
    fun `a star inside code does not close the emphasis around it`() {
        assertEquals(
            listOf(
                MdSpan("run ", italic = true),
                MdSpan("ls *.kt", italic = true, code = true),
                MdSpan(" first", italic = true),
            ),
            StreamMarkdown.parseInline("*run `ls *.kt` first*"),
        )
    }

    @Test
    fun `half of an unclosed bold does not open an italic`() {
        assertEquals(
            listOf(MdSpan("**still streaming and "), MdSpan("done", italic = true)),
            StreamMarkdown.parseInline("**still streaming and *done*"),
        )
    }

    @Test
    fun `names and arithmetic are not emphasis`() {
        val text = "set snake_case_name to 2 * 3 * 4 and a_b"

        assertEquals(listOf(MdSpan(text)), StreamMarkdown.parseInline(text))
    }

    @Test
    fun `links keep their label, and a bare address links to itself`() {
        val spans =
            StreamMarkdown.parseInline(
                "See [the docs](https://example.com/a) or https://example.com/b.",
            )

        assertEquals(
            listOf(
                MdSpan("See "),
                MdSpan("the docs", link = "https://example.com/a"),
                MdSpan(" or "),
                MdSpan("https://example.com/b", link = "https://example.com/b"),
                MdSpan("."),
            ),
            spans,
        )
    }

    @Test
    fun `unclosed markers are just text`() {
        assertEquals(listOf(MdSpan("a `b and **c")), StreamMarkdown.parseInline("a `b and **c"))
        assertEquals(listOf(MdSpan("[not a link]")), StreamMarkdown.parseInline("[not a link]"))
    }

    @Test
    fun `double backticks hold a single one`() {
        val spans = StreamMarkdown.parseInline("type `` a`b `` now")

        assertTrue(spans.contains(MdSpan("a`b", code = true)))
    }
}
