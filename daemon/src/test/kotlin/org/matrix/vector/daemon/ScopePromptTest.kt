package org.matrix.vector.daemon

import org.junit.Assert.assertEquals
import org.junit.Test
import org.matrix.vector.daemon.system.NOTIFICATION_TEXT_LIMIT
import org.matrix.vector.daemon.system.scopePromptList

/** Approve grants the whole list, so the prompt must carry all of it, the framework first. */
class ScopePromptTest {
  @Test
  fun theLimitIsTheLowestOfAllAndroidVersions() {
    assertEquals(1024, NOTIFICATION_TEXT_LIMIT)
  }

  @Test
  fun theFrameworkIsListedFirstAndTheOthersKeepTheirOrder() {
    assertEquals(
        "system, com.example.a, com.example.z",
        scopePromptList(listOf("com.example.a", "com.example.z", "system").sorted()))
    assertEquals(
        "system, com.example.a, z.example",
        scopePromptList(listOf("com.example.a", "system", "z.example")))
  }

  @Test
  fun aListWithoutTheFrameworkIsUnchanged() {
    assertEquals("a.b, c.d", scopePromptList(listOf("a.b", "c.d")))
  }
}
