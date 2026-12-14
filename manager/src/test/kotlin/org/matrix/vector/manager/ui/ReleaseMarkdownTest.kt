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

    /**
     * The change list module-ci.sh appends to that body, cut from the script and run in a made-up
     * repository: each commit links to the fork, and a subject that names a fork commit by its
     * short sha does not become a link to an upstream commit.
     */
    @Test
    fun forkReleaseNotesLinkTheirCommitsToTheFork() {
        val script =
            generateSequence(File("").absoluteFile) { it.parentFile }
                .map { File(it, ".forgejo/module-ci.sh") }
                .first { it.isFile }
        val repo = kotlin.io.path.createTempDirectory("release-notes").toFile()
        try {
            val process =
                ProcessBuilder(
                        "bash",
                        "-c",
                        """
                        set -eu
                        g() { git -c user.name=t -c user.email=t@example.invalid "${'$'}@"; }
                        g init -q
                        echo 1 > a; g add a; g commit -qm "first released"
                        prev=${'$'}(g rev-parse HEAD)
                        echo 2 > a; g add a; g commit -qm "release: fix the floor left by a0224a9e"
                        echo 3 > a; g add a; g commit -qm "docs: describe the update channel"
                        printf 'v2.2-3431-b6a18b01-example-mod-ci16\t%s\n' "${'$'}{prev:0:12}" > prev
                        SRC_SHA=${'$'}(g rev-parse HEAD) REL=${'$'}PWD
                        eval "${'$'}(sed -n '/^BODY="\${'$'}(printf /,/"\${'$'}UPDATE_URL")"${'$'}/p; /^CHANGES="\${'$'}(python3 /,/^\${'$'}CHANGES"${'$'}/p' "${'$'}1")"
                        printf %s "${'$'}BODY"
                        """
                            .trimIndent(),
                        "_",
                        script.path,
                    )
                    .directory(repo)
                    .apply {
                        environment()
                            .putAll(
                                mapOf(
                                    "RUN_NUMBER" to "7",
                                    "DESC" to "JingMatrix/Vector@master 7afa2b83a37c",
                                    "VC" to "3440",
                                    "ZIP_SHA" to "0123456789abcdef".repeat(4),
                                    "ZIP_NAME" to "Vector-v2.2-3440-0123abcd-example-mod-ci7.zip",
                                    "UPDATE_URL" to
                                        "https://forge.example/example/mod/raw/branch/main/.forgejo/update.json",
                                    "UPDATE_JSON_PATH" to ".forgejo/update.json",
                                    "SERVER_URL" to "https://forge.example",
                                    "REPOSITORY" to "example/mod",
                                ),
                            )
                    }
                    .redirectErrorStream(true)
                    .start()
            val body = process.inputStream.bufferedReader().readText()
            assertTrue(process.waitFor(60, TimeUnit.SECONDS))
            assertEquals(body, 0, process.exitValue())
            assertTrue(body, body.contains("Changes since `v2.2-3431-b6a18b01-example-mod-ci16`:"))

            val html = releaseMarkdownToHtml(body, GitHubRepository.REPO_URL)
            val upstreamCommit = "${GitHubRepository.REPO_URL}/commit/"
            assertFalse(html, html.contains("${upstreamCommit}b6a18b01"))
            assertFalse(html, html.contains("${upstreamCommit}a0224a9e"))
            assertTrue(html, html.contains("<code>release: fix the floor left by a0224a9e</code>"))
            assertEquals(
                html,
                2,
                Regex("href=\"https://forge.example/example/mod/commit/[0-9a-f]{40}\">[0-9a-f]{8}<")
                    .findAll(html)
                    .count(),
            )
        } finally {
            repo.deleteRecursively()
        }
    }
}
