package org.matrix.vector.daemon

import org.junit.Assert.assertEquals
import org.junit.Test
import org.matrix.vector.daemon.system.notificationTextLimit
import org.matrix.vector.daemon.system.scopePromptList

/** Approve grants the whole list, so the prompt must show all of it, the framework first. */
class ScopePromptTest {
  @Test
  fun theLimitFollowsTheAndroidVersion() {
    assertEquals(
        listOf(5120, 5120, 1024, 1024), listOf(27, 29, 30, 36).map { notificationTextLimit(it) })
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
