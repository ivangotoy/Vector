package org.matrix.vector.manager.data.github

import java.util.concurrent.CopyOnWriteArrayList
import kotlinx.coroutines.runBlocking
import okhttp3.Interceptor
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class GitHubRepositoryTest {
    @get:Rule val dir = TemporaryFolder()

    /** Every request the repository made. Nothing here reaches a network. */
    private val asked = CopyOnWriteArrayList<Request>()

    private var head = commits(0 until 100)

    /** The branch's commit count, as the `Link: rel="last"` page number reports it. */
    private var total = 250

    /** What a history page returns; null answers it with a 404. */
    private var history: String? = null

    /** Answers the three feed requests from fixtures, and 404 to anything else. */
    private val client =
        OkHttpClient.Builder()
            .addInterceptor(
                Interceptor { chain ->
                    val request = chain.request()
                    asked += request
                    val url = request.url.toString()
                    val (code, body, link) =
                        when {
                            "/commits?since=" in url -> Triple(200, head, null)
                            "/commits?until=" in url && history != null ->
                                Triple(200, history!!, null)
                            url.endsWith("/commits?per_page=1") ->
                                Triple(200, "[]", "<$url&page=$total>; rel=\"last\"")
                            else -> Triple(404, "", null)
                        }
                    Response.Builder()
                        .request(request)
                        .protocol(Protocol.HTTP_1_1)
                        .code(code)
                        .message("fixture")
                        .apply { if (link != null) header("Link", link) }
                        .body(body.toByteArray().toResponseBody())
                        .build()
                },
            )
            .build()

    private fun repository(months: Int = 6) = GitHubRepository(client, dir.root) { months }

    private fun commits(range: IntRange): String =
        range.joinToString(",", "[", "]") { i ->
            val date = "2026-03-%02dT12:00:00Z".format(1 + i % 28)
            """{"sha":"%040x","commit":{"message":"change $i","author":{"name":"Example","""
                .format(i) +
                """"email":"dev@example.com","date":"$date"}},"author":{"login":"example-dev"}}"""
        }

    @Test
    fun aFailedHistoryPageIsAskedOncePerCall() {
        val repository = repository()
        runBlocking { repository.load(GitHubRepository.Freshness.Revalidate) }
        asked.clear()

        // The fixture answers every history page with a 404.
        runBlocking { repository.backfill(maxPages = 3) }

        assertEquals(1, asked.count { "/commits?until=" in it.url.toString() })
    }

    @Test
    fun anAmendedHeadDoesNotCountTowardsTheHistory() {
        // A branch of 101 commits whose newest 100 are the head window, then amended at the tip.
        total = 101
        val repository = repository(months = 0)
        runBlocking { repository.load(GitHubRepository.Freshness.Revalidate) }
        head = head.replace("%040x".format(99), "%040x".format(1000))
        runBlocking { repository.load(GitHubRepository.Freshness.Revalidate) }
        asked.clear()

        // 101 SHAs are held, one of them gone from the branch, and the oldest commit was never
        // fetched: the walk must still ask for it.
        runBlocking { repository.backfill(maxPages = 1) }

        assertEquals(1, asked.count { "/commits?until=" in it.url.toString() })
        val feed = runBlocking { repository.load(GitHubRepository.Freshness.Cached) }
        assertTrue(feed.hasMoreHistory)
        assertFalse(feed.wholeProject)
    }

    @Test
    fun aHistoryWalkedToItsEmptyPageIsTheWholeProject() {
        total = 100
        val repository = repository(months = 0)
        runBlocking { repository.load(GitHubRepository.Freshness.Revalidate) }
        history = "[]"
        runBlocking { repository.backfill(maxPages = 1) }

        val feed = runBlocking { repository.load(GitHubRepository.Freshness.Cached) }
        assertFalse(feed.hasMoreHistory)
        assertTrue(feed.wholeProject)
    }

    @Test
    fun aCachedLoadOnlyAsksTheCache() {
        runBlocking { repository().load(GitHubRepository.Freshness.Cached) }

        assertTrue(asked.isNotEmpty())
        asked.forEach { assertTrue("${it.url} may use the network", it.cacheControl.onlyIfCached) }
    }

    @Test
    fun repeatedLoadsDoNotGrowTheArchiveWithoutBound() {
        val repository = repository()
        repeat(6) { runBlocking { repository.load(GitHubRepository.Freshness.Revalidate) } }

        val lines = dir.root.resolve("github_history.ndjson").readLines().count { it.isNotBlank() }
        assertTrue("$lines archive lines for 100 commits", lines <= 200)
    }

    @Test
    fun theFeedWindowIsTheSameAllDaySoItsUrlCanBeCached() {
        // 2026-03-14T00:00:00Z, then the same day at 23:59:59.
        val midnight = 1_773_446_400L
        val morning = GitHubRepository.windowStart(midnight + 1, 6)
        val night = GitHubRepository.windowStart(midnight + 86_399, 6)

        assertEquals(morning, night)
        assertEquals(0L, morning % 86_400)
        assertEquals(midnight - 180 * 86_400L, morning)
        assertNotEquals(morning, GitHubRepository.windowStart(midnight + 86_400, 6))
    }

    @Test
    fun noWindowMeansFromTheStart() {
        assertEquals(0L, GitHubRepository.windowStart(1_773_446_400L, 0))
    }
}
