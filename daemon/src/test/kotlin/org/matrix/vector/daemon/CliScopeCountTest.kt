package org.matrix.vector.daemon

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.matrix.vector.daemon.ipc.scopeAppend
import org.matrix.vector.daemon.ipc.scopeOverwrite

/** `scope add` and `scope set` count the apps the scope gains or holds, not the arguments. */
class CliScopeCountTest {
  private val module = "com.example.module"

  @Test
  fun appendCountsOnlyTargetsNotAlreadyInTheScope() {
    var written: List<Pair<String, Int>>? = null
    val text =
        scopeAppend(
            module,
            listOf("com.example.a" to 0, "com.example.b" to 10, "com.example.c" to 0),
            listOf("com.example.a" to 0),
        ) {
          written = it
          true
        }
    assertEquals("Successfully appended 2 apps to $module scope.", text)
    assertEquals(
        listOf("com.example.a" to 0, "com.example.b" to 10, "com.example.c" to 0),
        written,
    )
  }

  @Test
  fun appendCountsARepeatedTargetOnce() {
    var written: List<Pair<String, Int>>? = null
    val text =
        scopeAppend(
            module,
            listOf("com.example.a" to 0, "com.example.a" to 0, "system" to 0, "system" to 10),
            emptyList(),
        ) {
          written = it
          true
        }
    assertEquals("Successfully appended 2 apps to $module scope.", text)
    assertEquals(listOf("com.example.a" to 0, "system" to 0), written)
  }

  @Test
  fun appendOfHeldTargetsCountsNoneAndStillWrites() {
    var writes = 0
    val text =
        scopeAppend(
            module,
            listOf("com.example.a" to 0, "system" to 10),
            listOf(
                "com.example.a" to 0,
                "system" to 0,
            ),
        ) {
          writes++
          true
        }
    assertEquals("Successfully appended 0 apps to $module scope.", text)
    assertEquals(1, writes)
  }

  @Test
  fun appendThatWasNotWrittenFails() {
    val error = runCatching {
      scopeAppend(module, listOf("com.example.a" to 0), emptyList()) { false }
    }
        .exceptionOrNull()
    assertTrue("no failure: $error", error is IllegalStateException)
    assertEquals("The scope of $module was not written.", error!!.message)
  }

  @Test
  fun overwriteCountsEachStoredTargetOnce() {
    var written: List<Pair<String, Int>>? = null
    val text =
        scopeOverwrite(
            module,
            listOf(
                "com.example.a" to 0,
                "com.example.a" to 0,
                "com.example.a" to 10,
                "system" to 0,
                "system" to 10,
            ),
        ) {
          written = it
          true
        }
    assertEquals("Successfully overwrote scope for $module (3 apps).", text)
    assertEquals(listOf("com.example.a" to 0, "com.example.a" to 10, "system" to 0), written)
  }

  @Test
  fun overwriteThatWasNotWrittenFails() {
    val error = runCatching {
      scopeOverwrite(module, listOf("com.example.a" to 0)) { false }
    }
        .exceptionOrNull()
    assertTrue("no failure: $error", error is IllegalStateException)
    assertEquals("The scope of $module was not written.", error!!.message)
  }
}
