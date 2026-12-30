package dev.pocketarchive.pocket_archive

import android.os.ParcelFileDescriptor
import android.util.Log
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.io.IOException
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.system.exitProcess

/** Runs Android's legacy backup utility with the shell/root identity provided by Shizuku. */
class ShizukuBackupUserService : IShizukuBackupService.Stub() {
    private val executor = Executors.newSingleThreadExecutor()
    private val busy = AtomicBoolean(false)

    @Volatile
    private var activeProcess: Process? = null

    override fun backup(
        packageName: String,
        callback: IShizukuBackupCallback,
    ): ParcelFileDescriptor {
        requireValidPackage(packageName)
        beginOperation()
        val pipe = try {
            ParcelFileDescriptor.createPipe()
        } catch (error: Exception) {
            busy.set(false)
            throw error
        }
        try {
            executor.execute { runBackup(packageName, pipe[1], callback) }
        } catch (error: Exception) {
            closeQuietly(pipe[0])
            closeQuietly(pipe[1])
            busy.set(false)
            throw error
        }
        return pipe[0]
    }

    override fun restore(
        archive: ParcelFileDescriptor,
        callback: IShizukuBackupCallback,
    ) {
        beginOperation()
        try {
            executor.execute { runRestore(archive, callback) }
        } catch (error: Exception) {
            closeQuietly(archive)
            busy.set(false)
            throw error
        }
    }

    override fun installApks(
        userId: Int,
        apks: Array<out ParcelFileDescriptor>,
        callback: IShizukuBackupCallback,
    ) {
        try {
            require(userId >= 0 && apks.isNotEmpty() && apks.all { it.statSize > 0 })
            beginOperation()
        } catch (error: Exception) {
            apks.forEach(::closeQuietly)
            throw error
        }
        try {
            executor.execute { runInstall(userId, apks, callback) }
        } catch (error: Exception) {
            apks.forEach(::closeQuietly)
            busy.set(false)
            throw error
        }
    }

    private fun runInstall(
        userId: Int,
        apks: Array<out ParcelFileDescriptor>,
        callback: IShizukuBackupCallback,
    ) {
        var sessionId: String? = null
        var exitCode = 1
        var message = ""
        try {
            val created = installCommand(
                listOf("install-create", "-r", "--user", userId.toString()),
            )
            val id = SESSION_ID.find(created)?.groupValues?.get(1)
                ?: throw IOException("Android did not return an install session ID.")
            sessionId = id
            apks.forEachIndexed { index, apk ->
                val size = apk.statSize.toString()
                ParcelFileDescriptor.AutoCloseInputStream(apk).use { input ->
                    installCommand(listOf("install-write", "-S", size, id, "$index.apk", "-"), input)
                }
            }
            installCommand(listOf("install-commit", id))
            sessionId = null
            exitCode = 0
        } catch (error: Exception) {
            message = error.message.orEmpty()
            if (error is InstallCommandFailure && (
                message.contains("INSTALL_FAILED_USER_RESTRICTED") ||
                    message.contains("SecurityException") ||
                    message.contains("Permission Denial", ignoreCase = true)
                )
            ) {
                exitCode = INSTALL_UNAVAILABLE
            }
        } finally {
            sessionId?.let { id ->
                try {
                    installCommand(listOf("install-abandon", id))
                } catch (_: IOException) {
                    // A failed commit may already have removed this session.
                }
            }
            apks.forEach(::closeQuietly)
            activeProcess = null
            busy.set(false)
            callback.onComplete(exitCode, message.take(MAX_ERROR_LENGTH))
        }
    }

    private fun installCommand(arguments: List<String>, input: InputStream? = null): String {
        val process = ProcessBuilder(listOf("/system/bin/cmd", "package") + arguments)
            .redirectErrorStream(true).start()
        activeProcess = process
        val output = ByteArrayOutputStream()
        val reader = drainInBackground(process.inputStream, output)
        try {
            process.outputStream.use { target -> input?.copyTo(target) }
            val exitCode = process.waitFor()
            reader.join()
            val message = output.toString(Charsets.UTF_8.name()).trim()
            if (exitCode != 0 || !message.startsWith("Success")) {
                throw InstallCommandFailure(message.ifEmpty { "Android package command failed (exit $exitCode)." })
            }
            return message
        } finally {
            process.destroy()
            activeProcess = null
        }
    }

    private class InstallCommandFailure(message: String) : IOException(message)

    override fun rootDirectoryExists(path: String): Boolean {
        requireRootDataPath(path)
        requireRootIdentity()
        return try {
            ProcessBuilder("/system/bin/test", "-d", path).start().waitFor() == 0
        } catch (error: Exception) {
            throw IllegalStateException("Could not inspect a root app-data directory.", error)
        }
    }

    override fun backupRootDirectory(
        path: String,
        callback: IShizukuBackupCallback,
    ): ParcelFileDescriptor {
        requireRootDataPath(path)
        requireRootIdentity()
        beginOperation()
        val pipe = try {
            ParcelFileDescriptor.createPipe()
        } catch (error: Exception) {
            busy.set(false)
            throw error
        }
        try {
            executor.execute { runRootBackup(path, pipe[1], callback) }
        } catch (error: Exception) {
            closeQuietly(pipe[0])
            closeQuietly(pipe[1])
            busy.set(false)
            throw error
        }
        return pipe[0]
    }

    override fun restoreRootDirectory(
        path: String,
        appUid: Int,
        archive: ParcelFileDescriptor,
        callback: IShizukuBackupCallback,
    ) {
        requireRootDataPath(path)
        requireRootIdentity()
        if (appUid < 1000) {
            throw IllegalArgumentException("The installed app UID is invalid.")
        }
        beginOperation()
        try {
            executor.execute { runRootRestore(path, appUid, archive, callback) }
        } catch (error: Exception) {
            closeQuietly(archive)
            busy.set(false)
            throw error
        }
    }

    override fun cancel() {
        try {
            activeProcess?.destroy()
        } catch (error: RuntimeException) {
            Log.w(TAG, "Could not stop the Android backup process", error)
        }
    }

    override fun destroy() {
        cancel()
        executor.shutdownNow()
        exitProcess(0)
    }

    private fun beginOperation() {
        if (!busy.compareAndSet(false, true)) {
            throw IllegalStateException("Another Android backup operation is already running.")
        }
    }

    private fun runBackup(
        packageName: String,
        outputPipe: ParcelFileDescriptor,
        callback: IShizukuBackupCallback,
    ) {
        var exitCode = -1
        var errorOutput = ""
        var process: Process? = null
        var stderrThread: Thread? = null
        val stderr = ByteArrayOutputStream()
        try {
            process = ProcessBuilder(
                "/system/bin/bu",
                "backup",
                "-noapk",
                "-noshared",
                packageName,
            ).start()
            activeProcess = process
            stderrThread = drainInBackground(process.errorStream, stderr)
            ParcelFileDescriptor.AutoCloseOutputStream(outputPipe).use { destination ->
                process.inputStream.use { source -> source.copyTo(destination) }
            }
            exitCode = process.waitFor()
            stderrThread.join(STREAM_JOIN_TIMEOUT_MS)
            errorOutput = stderr.toString(Charsets.UTF_8.name()).take(MAX_ERROR_LENGTH)
        } catch (error: Exception) {
            errorOutput = error.message ?: "Could not run Android's backup utility."
            try {
                process?.destroy()
            } catch (destroyError: RuntimeException) {
                Log.w(TAG, "Could not stop a failed backup process", destroyError)
            }
            closeQuietly(outputPipe)
        } finally {
            activeProcess = null
            busy.set(false)
            complete(callback, exitCode, errorOutput)
        }
    }

    private fun runRestore(
        archive: ParcelFileDescriptor,
        callback: IShizukuBackupCallback,
    ) {
        var exitCode = -1
        var errorOutput = ""
        var process: Process? = null
        var stdoutThread: Thread? = null
        var stderrThread: Thread? = null
        val stdout = ByteArrayOutputStream()
        val stderr = ByteArrayOutputStream()
        try {
            process = ProcessBuilder("/system/bin/bu", "restore").start()
            activeProcess = process
            stdoutThread = drainInBackground(process.inputStream, stdout)
            stderrThread = drainInBackground(process.errorStream, stderr)
            ParcelFileDescriptor.AutoCloseInputStream(archive).use { source ->
                process.outputStream.use { destination -> source.copyTo(destination) }
            }
            exitCode = process.waitFor()
            stdoutThread.join(STREAM_JOIN_TIMEOUT_MS)
            stderrThread.join(STREAM_JOIN_TIMEOUT_MS)
            errorOutput = listOf(
                stdout.toString(Charsets.UTF_8.name()),
                stderr.toString(Charsets.UTF_8.name()),
            ).filter { it.isNotBlank() }.joinToString("\n").take(MAX_ERROR_LENGTH)
        } catch (error: Exception) {
            errorOutput = error.message ?: "Could not run Android's restore utility."
            try {
                process?.destroy()
            } catch (destroyError: RuntimeException) {
                Log.w(TAG, "Could not stop a failed restore process", destroyError)
            }
            closeQuietly(archive)
        } finally {
            activeProcess = null
            busy.set(false)
            complete(callback, exitCode, errorOutput)
        }
    }

    private fun runRootBackup(
        path: String,
        outputPipe: ParcelFileDescriptor,
        callback: IShizukuBackupCallback,
    ) {
        var exitCode = -1
        var errorOutput = ""
        var process: Process? = null
        var stderrThread: Thread? = null
        val stderr = ByteArrayOutputStream()
        try {
            process = ProcessBuilder(
                "/system/bin/tar",
                "-cpf",
                "-",
                "-C",
                path,
                ".",
            ).start()
            activeProcess = process
            stderrThread = drainInBackground(process.errorStream, stderr)
            ParcelFileDescriptor.AutoCloseOutputStream(outputPipe).use { destination ->
                process.inputStream.use { source -> source.copyTo(destination) }
            }
            exitCode = process.waitFor()
            stderrThread.join(STREAM_JOIN_TIMEOUT_MS)
            errorOutput = stderr.toString(Charsets.UTF_8.name()).take(MAX_ERROR_LENGTH)
        } catch (error: Exception) {
            errorOutput = error.message ?: "Could not create the root-data tar archive."
            try {
                process?.destroy()
            } catch (destroyError: RuntimeException) {
                Log.w(TAG, "Could not stop a failed root-data backup", destroyError)
            }
            closeQuietly(outputPipe)
        } finally {
            activeProcess = null
            busy.set(false)
            complete(callback, exitCode, errorOutput)
        }
    }

    private fun runRootRestore(
        path: String,
        appUid: Int,
        archive: ParcelFileDescriptor,
        callback: IShizukuBackupCallback,
    ) {
        var exitCode = -1
        var errorOutput = ""
        var process: Process? = null
        var stdoutThread: Thread? = null
        var stderrThread: Thread? = null
        val stdout = ByteArrayOutputStream()
        val stderr = ByteArrayOutputStream()
        try {
            val packageName = path.substringAfterLast('/')
            val command = "set -e; am force-stop $packageName; " +
                "rm -rf '$path'; mkdir -p '$path'; " +
                "tar -xpf - -C '$path'; " +
                "chown -R $appUid:$appUid '$path'; restorecon -RF '$path'"
            process = ProcessBuilder("/system/bin/sh", "-c", command).start()
            activeProcess = process
            stdoutThread = drainInBackground(process.inputStream, stdout)
            stderrThread = drainInBackground(process.errorStream, stderr)
            ParcelFileDescriptor.AutoCloseInputStream(archive).use { source ->
                process.outputStream.use { destination -> source.copyTo(destination) }
            }
            exitCode = process.waitFor()
            stdoutThread.join(STREAM_JOIN_TIMEOUT_MS)
            stderrThread.join(STREAM_JOIN_TIMEOUT_MS)
            errorOutput = listOf(
                stdout.toString(Charsets.UTF_8.name()),
                stderr.toString(Charsets.UTF_8.name()),
            ).filter { it.isNotBlank() }.joinToString("\n").take(MAX_ERROR_LENGTH)
        } catch (error: Exception) {
            errorOutput = error.message ?: "Could not restore the root app-data archive."
            try {
                process?.destroy()
            } catch (destroyError: RuntimeException) {
                Log.w(TAG, "Could not stop a failed root-data restore", destroyError)
            }
            closeQuietly(archive)
        } finally {
            activeProcess = null
            busy.set(false)
            complete(callback, exitCode, errorOutput)
        }
    }

    private fun drainInBackground(input: InputStream, capture: ByteArrayOutputStream): Thread =
        Thread {
            val buffer = ByteArray(STREAM_BUFFER_SIZE)
            try {
                input.use { stream ->
                    while (true) {
                        val count = stream.read(buffer)
                        if (count < 0) break
                        val remaining = MAX_ERROR_LENGTH - capture.size()
                        if (remaining > 0) {
                            capture.write(buffer, 0, minOf(count, remaining))
                        }
                    }
                }
            } catch (error: Exception) {
                Log.i(TAG, "Could not read backup utility diagnostics", error)
            }
        }.apply {
            name = "pocket-archive-bu-stream"
            isDaemon = true
            start()
        }

    private fun complete(
        callback: IShizukuBackupCallback,
        exitCode: Int,
        errorOutput: String,
    ) {
        try {
            callback.onComplete(exitCode, errorOutput.take(MAX_ERROR_LENGTH))
        } catch (error: Exception) {
            Log.i(TAG, "Could not report the backup operation result", error)
        }
    }

    private fun requireValidPackage(packageName: String) {
        if (!PACKAGE_NAME.matches(packageName)) {
            throw IllegalArgumentException("The Android package name is invalid.")
        }
    }

    private fun requireRootDataPath(path: String) {
        val valid = ROOT_PRIVATE_PATH.matches(path) ||
            ROOT_DEVICE_PATH.matches(path) ||
            ROOT_SHARED_PATH.matches(path)
        if (!valid) {
            throw SecurityException("The root-data path is outside an app-owned directory.")
        }
    }

    private fun requireRootIdentity() {
        if (android.os.Process.myUid() != 0) {
            throw SecurityException("Shizuku must be running with root access for this operation.")
        }
    }

    private fun closeQuietly(closeable: AutoCloseable) {
        try {
            closeable.close()
        } catch (_: Exception) {
            // Best-effort cleanup after a failed or cancelled operation.
        }
    }

    companion object {
        const val INSTALL_UNAVAILABLE = -2
        private val SESSION_ID = Regex("""\[(\d+)]""")
        private const val TAG = "PocketArchiveBu"
        private const val STREAM_BUFFER_SIZE = 8192
        private const val MAX_ERROR_LENGTH = 4096
        private const val STREAM_JOIN_TIMEOUT_MS = 5000L
        private val PACKAGE_NAME = Regex("^[A-Za-z0-9_]+(?:\\.[A-Za-z0-9_]+)+$")
        private val ROOT_PRIVATE_PATH = Regex("^/data/user/[0-9]+/[A-Za-z0-9_]+(?:\\.[A-Za-z0-9_]+)+$")
        private val ROOT_DEVICE_PATH = Regex("^/data/user_de/[0-9]+/[A-Za-z0-9_]+(?:\\.[A-Za-z0-9_]+)+$")
        private val ROOT_SHARED_PATH = Regex("^/storage/emulated/[0-9]+/Android/(?:data|obb|media)/[A-Za-z0-9_]+(?:\\.[A-Za-z0-9_]+)+$")
    }
}
