package org.matrix.vector.daemon.ipc

import java.io.File
import java.io.FileNotFoundException
import java.io.IOException
import io.github.libxposed.service.IXposedService
import org.matrix.vector.ipc.ScopeEntry
import org.matrix.vector.daemon.BuildConfig
import org.matrix.vector.daemon.CliRequest
import org.matrix.vector.daemon.CliResponse
import org.matrix.vector.daemon.data.ConfigCache
import org.matrix.vector.daemon.data.ModuleDatabase
import org.matrix.vector.daemon.data.PreferenceStore
import org.matrix.vector.daemon.data.restoreRefusal

/**
 * One `pkg/user_id` argument of `scope add|set|rm`; without a '/' it names user 0.
 *
 * A user part that is not a number is refused rather than read as 0: `app/abc` or `app/` used to
 * act on the owner's scope, and every argument is parsed before anything is written, so a bad one
 * late in the list no longer leaves the earlier ones applied.
 */
internal fun scopeTargetOf(arg: String): Pair<String, Int> {
  if ('/' !in arg) return arg to 0
  val user =
      arg.substringAfter('/').toIntOrNull()
          ?: throw IllegalArgumentException("Invalid user id in $arg (format: pkg/user_id)")
  return arg.substringBefore('/') to user
}

/** The row a scope keeps for [target]: the framework always under user 0. */
private fun storedScopeTarget(target: Pair<String, Int>): Pair<String, Int> =
    if (target.first == "system") "system" to 0 else target

private fun scopeEntryOf(target: Pair<String, Int>): ScopeEntry =
    ScopeEntry().apply {
      packageName = target.first
      userId = target.second
    }

/**
 * `scope add`: hands [write] the [current] scope plus each target it does not hold yet, once and
 * keyed as the scope stores it, and answers how many that added. A target already in the scope or
 * repeated in the arguments is not counted, because the scope keeps one row for it.
 */
internal fun scopeAppend(
    modulePkg: String,
    targets: List<Pair<String, Int>>,
    current: List<Pair<String, Int>>,
    write: (scope: List<Pair<String, Int>>) -> Boolean,
): String {
  val held = current.map(::storedScopeTarget).toSet()
  val added = targets.map(::storedScopeTarget).distinct().filterNot { it in held }
  if (!write(current + added))
      throw IllegalStateException("The scope of $modulePkg was not written.")
  return "Successfully appended ${added.size} apps to $modulePkg scope."
}

/**
 * `scope set`: hands [write] the targets, once each and keyed as the scope stores them, and answers
 * how many the scope now holds.
 */
internal fun scopeOverwrite(
    modulePkg: String,
    targets: List<Pair<String, Int>>,
    write: (scope: List<Pair<String, Int>>) -> Boolean,
): String {
  val scope = targets.map(::storedScopeTarget).distinct()
  if (!write(scope)) throw IllegalStateException("The scope of $modulePkg was not written.")
  return "Successfully overwrote scope for $modulePkg (${scope.size} apps)."
}

/**
 * `scope rm`: removes each distinct target once through [remove] and answers the success text only
 * when every one of them went. Targets are keyed as the scope stores them, the framework always
 * under user 0, so a repeated argument is not reported as a failure. Any target that was not
 * removed fails the command, naming the arguments, so the CLI exits 1 instead of reporting success.
 */
internal fun scopeRemoval(
    modulePkg: String,
    apps: List<String>,
    remove: (pkg: String, user: Int) -> Boolean,
): String {
  val targets =
      apps
          .map { arg -> arg to scopeTargetOf(arg) }
          .distinctBy { (_, target) -> if (target.first == "system") "system" to 0 else target }
  val notRemoved = targets.filterNot { (_, target) -> remove(target.first, target.second) }
  if (notRemoved.isEmpty())
      return "Successfully removed ${targets.size} apps from $modulePkg scope."
  throw IllegalStateException(
      "Removed ${targets.size - notRemoved.size} of ${targets.size} apps from $modulePkg scope; " +
          "not removed: ${notRemoved.joinToString { it.first }}"
  )
}

/**
 * `db backup`: [write] fills a staged file beside [target] that does not exist yet (VACUUM INTO
 * refuses an existing one), which then replaces [target] in one rename. On any failure the staged
 * file is deleted and [target] is left as it was, so a failed backup no longer costs the earlier
 * one.
 */
internal fun writeBackupAtomically(target: File, write: (staged: File) -> Unit) {
  val dir = target.absoluteFile.parentFile
  val staged = File.createTempFile(".${target.name}.", ".partial", dir)
  try {
    staged.delete()
    write(staged)
    java.nio.file.Files.move(
        staged.toPath(),
        target.toPath(),
        java.nio.file.StandardCopyOption.ATOMIC_MOVE,
    )
  } catch (e: Throwable) {
    staged.delete()
    throw e
  }
}

object CliHandler {

  /**
   * Executes the requested CLI command within the daemon's memory space. Returns a structured
   * CliResponse.
   */
  fun execute(request: CliRequest): CliResponse {
    return try {
      val responseData =
          when (request.command) {
            "status" -> handleStatus()
            "modules" -> handleModules(request)
            "scope" -> handleScope(request)
            "config" -> handleConfig(request)
            "db" -> handleDatabase(request)
            "log" -> handleLog(request)
            else -> throw IllegalArgumentException("Unknown command: ${request.command}")
          }
      CliResponse(success = true, data = responseData)
    } catch (e: Exception) {
      CliResponse(success = false, error = e.message ?: "Unknown error occurred")
    }
  }

  private fun handleStatus(): Map<String, Any> {
    return mapOf(
        "Framework Version" to BuildConfig.VERSION_NAME,
        "Version Code" to BuildConfig.VERSION_CODE,
        "API Version" to IXposedService.LIB_API,
        "Enabled Modules" to ModuleDatabase.enabledModules().size,
        "Status Notification" to PreferenceStore.isStatusNotificationEnabled())
  }

  private fun handleModules(request: CliRequest): Any {
    return when (request.action) {
      "ls" -> {
        val enabledOnly = request.options["enabled"] as? Boolean ?: false
        val disabledOnly = request.options["disabled"] as? Boolean ?: false

        // Asked of the configuration, not of the cache. The cache holds what could be *loaded* and
        // is rebuilt asynchronously, so the CLI used to report a module the user had just enabled
        // as disabled, and disagree with both the manager and `ManagerService.getEnabledModules()`.
        val enabledModuleKeys = ModuleDatabase.enabledModules().toSet()
        //  Get all installed modules from the system
        val installed = ConfigCache.getInstalledModules()

        // Map to the CLI view model
        installed
            .mapNotNull { info ->
              val pkg = info.packageName
              val isEnabled = enabledModuleKeys.contains(pkg)

              // Filter based on CLI flags
              if (enabledOnly && !isEnabled) return@mapNotNull null
              if (disabledOnly && isEnabled) return@mapNotNull null

              mapOf(
                  "PACKAGE" to pkg,
                  "UID" to info.uid,
                  "STATUS" to (if (isEnabled) "enabled" else "disabled"))
            }
            .sortedBy { it["PACKAGE"] as String }
      }
      "enable" -> {
        if (request.targets.isEmpty())
            throw IllegalArgumentException("No packages provided to enable.")
        val success = mutableListOf<String>()
        val failed = mutableListOf<String>()
        request.targets.forEach { pkg ->
          if (ModuleDatabase.enableModule(pkg)) success.add(pkg) else failed.add(pkg)
        }
        mapOf("Enabled" to success, "Failed" to failed)
      }
      "disable" -> {
        if (request.targets.isEmpty())
            throw IllegalArgumentException("No packages provided to disable.")
        val success = mutableListOf<String>()
        val failed = mutableListOf<String>()
        request.targets.forEach { pkg ->
          if (ModuleDatabase.disableModule(pkg)) success.add(pkg) else failed.add(pkg)
        }
        mapOf("Disabled" to success, "Failed" to failed)
      }
      else -> throw IllegalArgumentException("Unknown module action: ${request.action}")
    }
  }

  private fun handleScope(request: CliRequest): Any {
    if (request.targets.isEmpty()) throw IllegalArgumentException("Module package name required.")
    val modulePkg = request.targets[0]
    val apps = request.targets.drop(1)

    // staticScope fixes the scope, so the CLI may still read it and take apps out of it, but not
    // put new ones in. Checked here as well as in the database so the answer names the packages.
    fun rejectBeyondStaticScope(apps: List<String>) {
      val claimed = ConfigCache.staticScopeOf(modulePkg) ?: return
      val beyond = apps.map { it.substringBefore('/') }.filterNot { claimed.contains(it) }
      if (beyond.isNotEmpty()) {
        throw IllegalArgumentException(
            "$modulePkg fixes its scope in module.prop, so ${beyond.joinToString()} cannot be " +
                "added. It claims: ${claimed.sorted().joinToString().ifEmpty { "nothing" }}.")
      }
    }

    return when (request.action) {
      "ls" -> {
        val scope =
            ModuleDatabase.getModuleScope(modulePkg)
                ?: throw IllegalArgumentException("Module not found: $modulePkg")
        scope.map { mapOf("APP_PACKAGE" to it.packageName, "USER_ID" to it.userId) }
      }
      "add" -> {
        if (apps.isEmpty()) throw IllegalArgumentException("No target apps provided.")
        val targets = apps.map(::scopeTargetOf)
        rejectBeyondStaticScope(apps)
        val current =
            (ModuleDatabase.getModuleScope(modulePkg) ?: emptyList()).map {
              it.packageName to it.userId
            }
        scopeAppend(modulePkg, targets, current) { scope ->
          ModuleDatabase.setModuleScope(modulePkg, scope.map(::scopeEntryOf).toMutableList())
        }
      }
      "set" -> {
        if (apps.isEmpty())
            throw IllegalArgumentException("No target apps provided for scope overwrite.")
        val targets = apps.map(::scopeTargetOf)
        rejectBeyondStaticScope(apps)
        scopeOverwrite(modulePkg, targets) { scope ->
          ModuleDatabase.setModuleScope(modulePkg, scope.map(::scopeEntryOf).toMutableList())
        }
      }
      "rm" -> {
        if (apps.isEmpty()) throw IllegalArgumentException("No target apps provided to remove.")
        scopeRemoval(modulePkg, apps) { pkg, user ->
          ModuleDatabase.removeModuleScope(modulePkg, pkg, user)
        }
      }
      else -> throw IllegalArgumentException("Unknown scope action: ${request.action}")
    }
  }

  private fun handleConfig(request: CliRequest): Any {
    val keys = request.targets
    return when (request.action) {
      "get" -> {
        if (keys.isEmpty()) throw IllegalArgumentException("Config key required.")
        val key = keys[0]
        val value =
            when (key) {
              "status-notification" -> ManagerService.isStatusNotificationEnabled()
              "verbose-log" -> ManagerService.isVerboseLogEnabled()
              else -> throw IllegalArgumentException("Unknown config key: $key")
            }
        mapOf("KEY" to key, "VALUE" to value)
      }
      "set" -> {
        if (keys.size < 2) throw IllegalArgumentException("Key and value required.")
        val key = keys[0]
        val value =
            keys[1].toBooleanStrictOrNull()
                ?: throw IllegalArgumentException("Value must be 'true' or 'false'.")

        when (key) {
          "status-notification" -> ManagerService.setStatusNotificationEnabled(value)
          "verbose-log" -> ManagerService.setVerboseLogEnabled(value)
          else -> throw IllegalArgumentException("Unknown config key: $key")
        }
        "Successfully set $key to $value."
      }
      else -> throw IllegalArgumentException("Unknown config action: ${request.action}")
    }
  }

  private fun handleDatabase(request: CliRequest): Any {
    val action = request.action

    return when (action) {
      "backup" -> {
        val path =
            request.targets.firstOrNull()
                ?: throw IllegalArgumentException(
                    "Target path is required for database operations.")
        writeBackupAtomically(File(path)) { staged ->
          // VACUUM INTO creates a consistent, defragmented copy without long-term locking.
          try {
            ModuleDatabase.dbHelper.writableDatabase.execSQL(
                "VACUUM INTO ${sqlStringLiteral(staged.path)}"
            )
          } catch (e: android.database.sqlite.SQLiteException) {
            // VACUUM INTO needs SQLite 3.27; an older platform SQLite rejects it as a syntax error.
            // Anything else is a real failure and is reported as one.
            if (e.message?.contains("syntax error") != true) throw e
            android.util.Log.w(
                "VectorCli",
                "VACUUM INTO unsupported, copying the closed database",
                e,
            )
            val helper = ModuleDatabase.dbHelper
            val currentDbPath = helper.readableDatabase.path
            helper.swapLock.lock()
            try {
              helper.close()
              // Closing checkpoints the WAL; a non-empty one left behind means another connection
              // still writes, and a copy of the main file alone would be torn.
              if (File("$currentDbPath-wal").length() > 0)
                  throw IOException("Database still in use, backup not written.")
              File(currentDbPath).copyTo(staged, overwrite = true)
            } finally {
              try {
                helper.writableDatabase
              } finally {
                helper.swapLock.unlock()
              }
            }
          }
        }
        "Database backed up successfully to: $path"
      }
      "restore" -> {
        val path =
            request.targets.firstOrNull()
                ?: throw IllegalArgumentException(
                    "Target path is required for database operations.")
        val sourceFile = File(path)
        if (!sourceFile.exists()) throw FileNotFoundException("Source file does not exist: $path")

        val currentDbPath = ModuleDatabase.dbHelper.readableDatabase.path
        // Copied beside the live file, then renamed over it: a copy that fails part-way leaves the
        // current database intact instead of truncated.
        val staged = File("$currentDbPath.restore")
        try {
          sourceFile.copyTo(staged, overwrite = true)
          // Checked on the copy, which nothing else changes before the swap.
          restoreRefusal(staged)?.let {
            throw IllegalArgumentException("Refusing to restore $path: $it")
          }
        } catch (e: Exception) {
          staged.delete()
          throw e
        }
        val helper = ModuleDatabase.dbHelper
        helper.swapLock.lock()
        try {
          helper.close()
          File("$currentDbPath-wal").delete()
          File("$currentDbPath-shm").delete()
          java.nio.file.Files.move(
              staged.toPath(), File(currentDbPath).toPath(), java.nio.file.StandardCopyOption.ATOMIC_MOVE)
          helper.writableDatabase // reopened before any other thread can open the old path
        } finally {
          staged.delete() // still there only when the swap failed
          helper.swapLock.unlock()
        }

        ConfigCache.requestCacheUpdate()
        val miscPath = ConfigCache.state.miscPath
        if (miscPath != null)
            PreferenceStore.updateModulePref("lspd", 0, "config", "misc_path", miscPath.toString())

        "Database restored from $path. Daemon state is being refreshed."
      }
      "reset" -> {
        val currentDbPath = ModuleDatabase.dbHelper.readableDatabase.path
        val helper = ModuleDatabase.dbHelper
        helper.swapLock.lock()
        try {
          helper.close()

          val dbFile = File(currentDbPath)
          val walFile = File("$currentDbPath-wal")
          val shmFile = File("$currentDbPath-shm")

          val deleted = dbFile.delete()
          if (walFile.exists()) walFile.delete()
          if (shmFile.exists()) shmFile.delete()
          if (!deleted) throw IOException("Failed to delete database file.")
          helper.writableDatabase // schema recreated before any other thread can open it
        } finally {
          helper.swapLock.unlock()
        }

        ConfigCache.requestCacheUpdate()
        val miscPath = ConfigCache.state.miscPath
        if (miscPath != null)
            PreferenceStore.updateModulePref("lspd", 0, "config", "misc_path", miscPath.toString())

        "Database reset successfully. Schema recreated."
      }
      else -> throw IllegalArgumentException("Unknown database action: ${request.action}")
    }
  }

  private fun handleLog(request: CliRequest): Any {
    return when (request.action) {
      "clear" -> {
        val verbose = request.options["verbose"] as? Boolean ?: false
        ManagerService.startNewLogPart(verbose)
        "Logs cleared successfully."
      }
      // "stream" is handled in CliSocketServer.kt, which attaches the FileDescriptor
      else -> throw IllegalArgumentException("Unknown log action: ${request.action}")
    }
  }
}

/** [text] as an SQL string literal: quoted, each quote inside doubled. */
internal fun sqlStringLiteral(text: String): String = "'" + text.replace("'", "''") + "'"
