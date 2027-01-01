package org.matrix.vector.manager.data.repository
import android.content.Context
import android.net.Uri
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.util.zip.GZIPInputStream
import java.util.zip.GZIPOutputStream
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import org.matrix.vector.ipc.ScopeEntry
import org.matrix.vector.manager.data.log.archiveBuildStamp
import org.matrix.vector.manager.ipc.DaemonClient
import org.matrix.vector.manager.logE
import org.matrix.vector.manager.logW

/**
 * Backup and restore of which modules are on and what each may hook.
 *
 * This is the configuration a user would most hate to rebuild by hand — a dozen modules each with
 * a hand-picked scope — and it is exactly what a bad flash destroys.
 *
 * Deliberately *not* backed up: anything the manager can rediscover. The module APKs themselves
 * belong to the package manager, and a restore proceeds module by module, so one the daemon
 * refuses costs that module alone rather than the whole operation.
 */
class BackupRepository(private val context: Context, private val daemon: DaemonClient) {

    @Serializable
    internal data class BackupFile(
        val version: Int = FORMAT_VERSION,
        // Which build wrote this. gzip's own comment field is not reachable through
        // GZIPOutputStream, and this document is ours, so it says so itself -- `zcat file | head`
        // answers "where did this come from" without a restore.
        val build: String = archiveBuildStamp(),
        val createdAt: Long,
        val modules: List<BackupModule>,
    )

    @Serializable
    internal data class BackupModule(
        val packageName: String,
        val enabled: Boolean,
        val scope: List<BackupTarget>,
    )

    @Serializable internal data class BackupTarget(val packageName: String, val userId: Int)

    /**
     * Result of a backup: [modules] written, and the packages among them whose scope could not be
     * read and is therefore saved empty, so the UI can call the backup partial instead of done.
     */
    data class BackupOutcome(val modules: Int, val unreadableScopes: List<String>)

    /**
     * Result of a restore, so the UI can say what actually happened rather than "done":
     * [scopeRefused] are the restored modules whose scope the daemon did not take.
     */
    data class RestoreOutcome(
        val restored: Int,
        val skipped: Int,
        val scopeRefused: List<String> = emptyList(),
    )

    /**
     * Writes a backup.
     *
     * [only] narrows it to a chosen set of packages, which is what the module list's selection mode
     * hands in; empty means everything currently enabled. The file format is identical either way,
     * so a partial backup restores through exactly the same path as a whole one.
     */
    suspend fun backupTo(uri: Uri, only: Set<String> = emptySet()): Result<BackupOutcome> =
        withContext(Dispatchers.IO) {
            runCatching {
                val unreadable = mutableListOf<String>()
                val enabled =
                    daemon.getEnabledModules().getOrThrow().let {
                        if (only.isEmpty()) it else it.filter { pkg -> pkg in only }
                    }
                val modules =
                    enabled.map { packageName ->
                        val scope =
                            daemon
                                .getModuleScope(packageName)
                                .onFailure { e ->
                                    unreadable += packageName
                                    logW(
                                        "backup: scope of $packageName unreadable, saved as empty",
                                        e,
                                    )
                                }
                                .getOrDefault(emptyList())
                                .map { BackupTarget(it.packageName, it.userId) }
                        BackupModule(packageName, enabled = true, scope = scope)
                    }

                val payload =
                    BackupFile(createdAt = System.currentTimeMillis() / 1000, modules = modules)

                // Gzipped: a scope list for a device with hundreds of apps is mostly repeated
                // package prefixes and compresses to a fraction of its size. "wt", because a
                // provider need not truncate on "w", and a longer file chosen to be overwritten
                // would keep its tail after the gzip trailer.
                context.contentResolver.openOutputStream(uri, "wt")?.use { out ->
                    GZIPOutputStream(out).use { gzip ->
                        gzip.write(json.encodeToString(payload).toByteArray())
                    }
                } ?: error("could not open the chosen file for writing")

                BackupOutcome(modules.size, unreadable)
            }
                .onFailure { e ->
                    if (e is CancellationException) throw e
                    logE(
                        "backup: writing a backup of " +
                            (if (only.isEmpty()) "all enabled" else "${only.size} selected") +
                            " modules failed",
                        e,
                    )
                }
        }

    /** The entries of the backup at [uri], for the user to see before [restore] writes them. */
    internal suspend fun readFrom(uri: Uri): Result<List<BackupModule>> =
        withContext(Dispatchers.IO) {
            runCatching {
                context.contentResolver.openInputStream(uri)?.use { input ->
                    readBackup(input).modules
                } ?: error("could not open the chosen file for reading")
            }
                .onFailure { e ->
                    if (e is CancellationException) throw e
                    logE(
                        "restore: reading or parsing the backup file from ${uri.authority} failed",
                        e,
                    )
                }
        }

    /** Writes [modules], as [readFrom] gave them, to the daemon. */
    internal suspend fun restore(modules: List<BackupModule>): Result<RestoreOutcome> =
        withContext(Dispatchers.IO) {
            runCatching {
                applyRestore(
                    modules,
                    enable = { packageName, enabled ->
                        // A refusal is counted and stepped over rather than failing the restore —
                        // a backup is routinely carried between devices. It is not the
                        // missing-module case: the daemon accepts an enable for a package this
                        // device does not have, and drops the row itself on its next cache update.
                        daemon
                            .setModuleEnabled(packageName, enabled)
                            .onFailure { e ->
                                logW("restore: enabling $packageName failed, skipping", e)
                            }
                            .getOrDefault(false)
                    },
                    setScope = { packageName, targets ->
                        val scope =
                            targets.map { target ->
                                ScopeEntry().apply {
                                    this.packageName = target.packageName
                                    userId = target.userId
                                }
                            }
                        val scopeResult = daemon.setModuleScope(packageName, scope)
                        scopeResult.getOrDefault(false).also { ok ->
                            if (!ok) {
                                logE(
                                    "restore: scope of $packageName not applied " +
                                        "(${scope.size} targets)",
                                    scopeResult.exceptionOrNull(),
                                )
                            }
                        }
                    },
                )
            }
                .onFailure { e ->
                    if (e is CancellationException) throw e
                    logE("restore: writing ${modules.size} modules failed", e)
                }
        }

    internal companion object {
        const val FORMAT_VERSION = 1

        /**
         * Applies [modules] one by one: [enable] first, and [setScope] only for a module that
         * took its enable, is on in the backup and has a scope to restore: the daemon switches a
         * module on when its scope is written. A module whose enable is refused is skipped; one
         * whose scope is refused still counts as restored and is named in
         * [RestoreOutcome.scopeRefused], so the UI does not call that restore complete.
         */
        internal suspend fun applyRestore(
            modules: List<BackupModule>,
            enable: suspend (String, Boolean) -> Boolean,
            setScope: suspend (String, List<BackupTarget>) -> Boolean,
        ): RestoreOutcome {
            var restored = 0
            var skipped = 0
            val scopeRefused = mutableListOf<String>()
            for (module in modules) {
                if (!enable(module.packageName, module.enabled)) {
                    skipped++
                    continue
                }
                if (
                    module.enabled &&
                        module.scope.isNotEmpty() &&
                        !setScope(module.packageName, module.scope)
                ) {
                    scopeRefused += module.packageName
                }
                restored++
            }
            return RestoreOutcome(restored, skipped, scopeRefused)
        }

        /**
         * The most a backup may inflate to. A scope list of hundreds of modules is a few megabytes
         * of JSON; past this the file is not one of ours, and reading it whole would exhaust the
         * heap, which parasitically is `com.android.shell`'s.
         */
        const val MAX_BACKUP_BYTES = 16 * 1024 * 1024

        private val json = Json { ignoreUnknownKeys = true }

        /**
         * A backup file read from [input], refused when it inflates past [limit] bytes or was
         * written in a format newer than [FORMAT_VERSION].
         */
        internal fun readBackup(input: InputStream, limit: Int = MAX_BACKUP_BYTES): BackupFile {
            val bytes = ByteArrayOutputStream()
            GZIPInputStream(input).use { gzip ->
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    val read = gzip.read(buffer)
                    if (read < 0) break
                    check(bytes.size() + read <= limit) { "backup inflates past $limit bytes" }
                    bytes.write(buffer, 0, read)
                }
            }
            val payload = json.decodeFromString<BackupFile>(bytes.toByteArray().decodeToString())
            // A newer format may mean something this build cannot know; refused like an unreadable
            // file rather than half-applied.
            check(payload.version <= FORMAT_VERSION) {
                "backup format ${payload.version} is newer than $FORMAT_VERSION"
            }
            return payload
        }
    }
}
