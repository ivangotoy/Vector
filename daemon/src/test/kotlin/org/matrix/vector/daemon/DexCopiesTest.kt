package org.matrix.vector.daemon

import java.lang.reflect.Modifier
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertSame
import org.junit.Test
import org.matrix.vector.daemon.ipc.withOwnDexes
import org.matrix.vector.ipc.LoadedModule
import org.matrix.vector.ipc.ModuleCode

/** Each receiver gets its own module object; only the dexes may differ from the cached one. */
class DexCopiesTest {
  private fun fields(o: Any) =
      o.javaClass.fields
          .filterNot { Modifier.isStatic(it.modifiers) }
          .associate { it.name to it.get(o) }

  private val module =
      LoadedModule().apply {
        packageName = "com.example.mod"
        appId = 10101
        versionCode = 7
        apkPath = "/data/app/mod.apk"
        code =
            ModuleCode().apply {
              preLoadedDexes = emptyList()
              moduleClassNames = listOf("a.B")
              moduleLibraryNames = listOf("libmod.so")
              legacy = true
              targetApiVersion = 102
              autoHotReload = true
              exceptionPassthrough = true
              nativeLibraryDir = "/data/misc/x/mod"
            }
      }

  @Test
  fun everyFieldIsCarriedOver() {
    val copy = withOwnDexes(module, mutableListOf())
    assertEquals(fields(module) - "code", fields(copy) - "code")
    assertEquals(fields(module.code), fields(copy.code))
  }

  @Test
  fun theCachedObjectsAreNotHandedOut() {
    val code = module.code
    val copy = withOwnDexes(module, mutableListOf())
    assertNotSame(module, copy)
    assertNotSame(code, copy.code)
    assertSame(code, module.code)
  }
}
