package org.matrix.vector.daemon.ipc

import android.os.SharedMemory
import android.system.OsConstants
import org.matrix.vector.ipc.LoadedModule
import org.matrix.vector.ipc.ModuleCode

/**
 * A read-only copy of [source] for one receiver. The caller closes it.
 *
 * On ashmem the protection belongs to the region, not to the descriptor, and can only be narrowed:
 * a receiver that takes PROT_READ away takes it from everybody who holds the same region.
 */
internal fun copyDex(source: SharedMemory): SharedMemory {
  val copy = SharedMemory.create(null, source.size)
  try {
    val from = source.mapReadOnly()
    try {
      val to = copy.mapReadWrite()
      try {
        to.put(from)
      } finally {
        SharedMemory.unmap(to)
      }
    } finally {
      SharedMemory.unmap(from)
    }
    copy.setProtect(OsConstants.PROT_READ)
    return copy
  } catch (t: Throwable) {
    copy.close()
    throw t
  }
}

/**
 * [module] for one receiver, with its own copy of every dex.
 *
 * Each copy is added to [copies] as it is made, so the caller can close all of them even when a
 * later one fails. The module itself is left as it is.
 */
internal fun withOwnDexes(module: LoadedModule, copies: MutableList<SharedMemory>): LoadedModule =
    LoadedModule().apply {
      packageName = module.packageName
      appId = module.appId
      versionCode = module.versionCode
      apkPath = module.apkPath
      applicationInfo = module.applicationInfo
      service = module.service
      code =
          ModuleCode().apply {
            preLoadedDexes = module.code.preLoadedDexes.map { copyDex(it).also(copies::add) }
            moduleClassNames = module.code.moduleClassNames
            moduleLibraryNames = module.code.moduleLibraryNames
            legacy = module.code.legacy
            targetApiVersion = module.code.targetApiVersion
            autoHotReload = module.code.autoHotReload
            exceptionPassthrough = module.code.exceptionPassthrough
            nativeLibraryDir = module.code.nativeLibraryDir
          }
    }
