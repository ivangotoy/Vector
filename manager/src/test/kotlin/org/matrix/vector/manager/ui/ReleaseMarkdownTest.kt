package org.matrix.vector.manager.ui

import java.io.File
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.matrix.vector.manager.data.github.GitHubRepository
import org.matrix.vector.ui.store.releaseMarkdownToHtml

/** Release notes become HTML with link and image targets inside quoted attributes. */
class ReleaseMarkdownTest {
    private val repo = "https://example.com/owner/repo"

    @Test
    fun quoteInALinkTargetStaysInsideTheAttribute() {
        val html = releaseMarkdownToHtml("[x](https://example.com/a\"style=\"position:fixed)", repo)
        assertFalse(html, html.contains("\"style=\""))
        assertTrue(html, html.contains("&quot;style=&quot;"))
    }

    @Test
    fun quoteInAnImageTargetStaysInsideTheAttribute() {
        val html = releaseMarkdownToHtml("![a](https://example.com/i.png\"onerror=\"x)", repo)
        assertFalse(html, html.contains("\"onerror=\""))
        // The image rule itself emitted it, with the quote inside the src attribute.
        assertTrue(
            html,
            html.contains("<img src=\"https://example.com/i.png&quot;onerror=&quot;x\""),
        )
    }

    @Test
    fun quotesInTextAreEscapedOnce() {
        val html = releaseMarkdownToHtml("say \"hi\" & 'bye'", repo)
        assertEquals(1, Regex("&quot;hi&quot;").findAll(html).count())
        assertFalse(html, html.contains("&amp;quot;"))
    }

    @Test
    fun quotedBareUrlLinksWithoutTheQuote() {
        val html = releaseMarkdownToHtml("see \"https://example.com/x\" here", repo)
        assertTrue(html, html.contains("href=\"https://example.com/x\""))
    }

    @Test
    fun angleBracketedUrlLinksWithoutTheBracket() {
        val html = releaseMarkdownToHtml("see <https://example.com/a> here", repo)
        assertTrue(html, html.contains("href=\"https://example.com/a\""))
        assertFalse(html, html.contains("&gt;\""))
    }

    @Test
    fun aDigitBetweenTwoCodeSpansKeepsBothSpans() {
        assertEquals(
            "<p><code>a</code>1<code>b</code></p>",
            releaseMarkdownToHtml("`a`1`b`", repo),
        )
    }

    @Test
    fun aNulInTheTextCannotStandInForASpan() {
        assertEquals(
            "<p><code>a</code> 0</p>",
            releaseMarkdownToHtml("`a` \u00000\u0000", repo),
        )
    }

    @Test
    fun aBareUrlStopsAtALinkThatFollowsIt() {
        val html = releaseMarkdownToHtml("https://example.com/[t](https://example.com/x)", repo)
        assertFalse(html, Regex("=\"[^\"]*<").containsMatchIn(html))
        assertTrue(html, html.contains("<a href=\"https://example.com/x\">t</a>"))
    }

    @Test
    fun anImageIsNotALinkTarget() {
        val html = releaseMarkdownToHtml("[t](![i](https://example.com/i.png))", repo)
        assertFalse(html, Regex("=\"[^\"]*<").containsMatchIn(html))
        assertTrue(html, html.contains("<img src=\"https://example.com/i.png\" alt=\"i\">"))
    }

    @Test
    fun aCodeSpanAfterALinkTargetIsKept() {
        val html = releaseMarkdownToHtml("[t](https://example.com/`c`)", repo)
        assertFalse(html, Regex("=\"[^\"]*<").containsMatchIn(html))
        assertTrue(html, html.contains("<code>c</code>"))
    }

    @Test
    fun aLinkWithACodeSpanInItsTitleIsStillALink() {
        val html = releaseMarkdownToHtml("[t](https://example.com/x \"see `c`\")", repo)
        assertTrue(html, html.contains("<a href=\"https://example.com/x\">t</a>"))
    }

    /**
     * The body .forgejo/module-ci.sh writes for this fork's releases, rendered the way the update
     * page renders it: against the upstream repository, which knows none of this fork's commits.
     * The BODY assignment is cut from the script and run by bash with made-up values.
     */
    @Test
    fun forkReleaseBodyLinksItsCommitToTheForkNotToUpstream() {
        val script =
            generateSequence(File("").absoluteFile) { it.parentFile }
                .map { File(it, ".forgejo/module-ci.sh") }
                .first { it.isFile }
        val forkSha = "0123456789abcdef0123456789abcdef01234567"
        val process =
            ProcessBuilder(
                    "bash",
                    "-c",
                    "set -eu; eval \"$(sed -n '/^BODY=\"\\\$(printf /,/\"\\\$UPDATE_URL\")\"$/p' \"$1\")\"; " +
                        "printf %s \"\$BODY\"",
                    "_",
                    script.path,
                )
                .apply {
                    environment()
                        .putAll(
                            mapOf(
                                "RUN_NUMBER" to "7",
                                "SRC_SHA" to forkSha,
                                "DESC" to "JingMatrix/Vector@master 7afa2b83a37c",
                                "VC" to "3440",
                                "ZIP_SHA" to "0123456789abcdef".repeat(4),
                                "ZIP_NAME" to "Vector-v2.2-3440-0123abcd-example-mod-ci7.zip",
                                "UPDATE_URL" to
                                    "https://forge.example/example/mod/raw/branch/main/.forgejo/update.json",
                                "SERVER_URL" to "https://forge.example",
                                "REPOSITORY" to "example/mod",
                            ),
                        )
                }
                .redirectErrorStream(true)
                .start()
        val body = process.inputStream.bufferedReader().readText()
        assertTrue(process.waitFor(30, TimeUnit.SECONDS))
        assertEquals(body, 0, process.exitValue())

        val html = releaseMarkdownToHtml(body, GitHubRepository.REPO_URL)
        val upstreamCommit = "${GitHubRepository.REPO_URL}/commit/"
        assertFalse(html, html.contains("${GitHubRepository.REPO_URL}/issues/7\""))
        assertFalse(html, html.contains("${upstreamCommit}0123456789ab\""))
        assertFalse(html, html.contains("${upstreamCommit}0123abcd\""))
        assertTrue(
            html,
            html.contains("<a href=\"https://forge.example/example/mod/commit/$forkSha\">"),
        )
        assertTrue(
            html,
            html.contains("<a href=\"https://forge.example/example/mod/actions/runs/7\">"),
        )
        assertTrue(
            html,
            html.contains("<code>Vector-v2.2-3440-0123abcd-example-mod-ci7.zip</code>"),
        )
        // The upstream commit the fork was built on still links upstream.
        assertTrue(html, html.contains("${upstreamCommit}7afa2b83a37c\""))
    }
}
