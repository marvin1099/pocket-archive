package dev.pocketarchive.pocket_archive

import android.content.ComponentName
import android.content.Context
import android.content.ServiceConnection
import android.os.IBinder
import android.os.ParcelFileDescriptor
import android.util.Log
import rikka.shizuku.Shizuku
import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.nio.charset.StandardCharsets
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

internal class ShizukuBackupBridge(private val context: Context) {
    private val cacheDirectory: File
        get() = context.cacheDir
    private val serviceLock = Any()
    private val serviceArguments by lazy {
        Shizuku.UserServiceArgs(
            ComponentName(context, ShizukuBackupUserService::class.java),
        )
            .daemon(false)
            .processNameSuffix("backup")
            .tag(USER_SERVICE_TAG)
            .version(USER_SERVICE_VERSION)
    }
    private var serviceConnection: BackupServiceConnection? = null

    fun exportAndroidManagedBackup(packageName: String, targetDirectory: String): File {
        requireValidPackage(packageName)
        val outputDirectory = privateWorkingDirectory(targetDirectory)
        if (!outputDirectory.exists() && !outputDirectory.mkdirs()) {
            throw IOException("Could not create the Android backup staging directory.")
        }
        val output = File(outputDirectory, "$packageName.ab")
        if (output.exists() && !output.delete()) {
            throw IOException("Could not replace the temporary .ab backup.")
        }

        try {
            withService { service ->
                val result = OperationResultReceiver()
                val source = service.backup(packageName, result)
                val copyFailure = AtomicReference<Exception?>()
                val copyComplete = CountDownLatch(1)
                val copyThread = Thread {
                    try {
                        ParcelFileDescriptor.AutoCloseInputStream(source).use { input ->
                            output.outputStream().use { destination -> input.copyTo(destination) }
                        }
                    } catch (error: Exception) {
                        copyFailure.set(error)
                    } finally {
                        copyComplete.countDown()
                    }
                }.apply {
                    name = "pocket-archive-ab-backup"
                    isDaemon = true
                    start()
                }

                if (!result.await(OPERATION_TIMEOUT_MINUTES, TimeUnit.MINUTES)) {
                    cancelAndClose(service, source)
                    copyThread.join(CLEANUP_TIMEOUT_MS)
                    throw IOException(
                        "Android backup timed out. Confirm or cancel the Android backup dialog on the device.",
                    )
                }
                if (!copyComplete.await(CLEANUP_TIMEOUT_MS, TimeUnit.MILLISECONDS)) {
                    cancelAndClose(service, source)
                    copyThread.join(CLEANUP_TIMEOUT_MS)
                    throw IOException("Android stopped responding while streaming the .ab backup.")
                }

                val commandResult = result.value()
                if (commandResult.exitCode != 0) {
                    throw IOException(
                        commandError(
                            commandResult,
                            "Legacy Android backup failed or is unsupported on this device.",
                        ),
                    )
                }
                copyFailure.get()?.let { throw IOException("Could not save the .ab backup: ${it.message}", it) }
                validateAndroidBackupFile(output)
            }
            return output
        } catch (error: Exception) {
            if (output.exists()) output.delete()
            throw error
        }
    }

    fun restoreAndroidManagedBackup(archivePath: String) {
        val archive = privateWorkingFile(archivePath)
        validateAndroidBackupFile(archive)
        withService { service ->
            val result = OperationResultReceiver()
            ParcelFileDescriptor.open(archive, ParcelFileDescriptor.MODE_READ_ONLY).use { descriptor ->
                service.restore(descriptor, result)
            }
            if (!result.await(RESTORE_TIMEOUT_MINUTES, TimeUnit.MINUTES)) {
                try {
                    service.cancel()
                } catch (error: Exception) {
                    Log.i(TAG, "Could not cancel the timed-out Android restore", error)
                }
                throw IOException(
                    "Android restore timed out. Confirm or cancel the Android restore dialog on the device.",
                )
            }
            val commandResult = result.value()
            if (commandResult.exitCode != 0) {
                throw IOException(
                    commandError(
                        commandResult,
                        "Legacy Android restore failed or is unsupported on this device.",
                    ),
                )
            }
        }
    }

    /** False means the privileged route was unavailable or explicitly refused. */
    fun tryInstallApks(userId: Int, apks: List<File>): Boolean {
        var submitted = false
        try {
            return withService { service ->
                val descriptors = mutableListOf<ParcelFileDescriptor>()
                val result = OperationResultReceiver()
                try {
                    apks.forEach { descriptors.add(ParcelFileDescriptor.open(it, ParcelFileDescriptor.MODE_READ_ONLY)) }
                    submitted = true
                    service.installApks(userId, descriptors.toTypedArray(), result)
                } finally {
                    descriptors.forEach { it.close() }
                }
                if (!result.await(RESTORE_TIMEOUT_MINUTES, TimeUnit.MINUTES)) {
                    service.cancel()
                    throw IOException("The Shizuku install timed out; check whether the app was installed before retrying.")
                }
                val response = result.value()
                when (response.exitCode) {
                    0 -> true
                    ShizukuBackupUserService.INSTALL_UNAVAILABLE -> false
                    else -> throw IOException(commandError(response, "Android rejected the APK installation."))
                }
            }
        } catch (error: Exception) {
            // After submission a lost connection may hide a successful install.
            if (submitted) throw error
            return false
        }
    }

    fun exportRootDirectories(
        locations: List<Pair<String, String>>,
        targetDirectory: String,
    ): List<Pair<String, File>> {
        if (locations.isEmpty() || locations.map { it.first }.distinct().size != locations.size) {
            throw IllegalArgumentException("The root-data directory list is invalid.")
        }
        locations.forEach { (_, sourcePath) -> requireRootDataPath(sourcePath) }
        val outputDirectory = privateWorkingDirectory(targetDirectory)
        if (!outputDirectory.exists() && !outputDirectory.mkdirs()) {
            throw IOException("Could not create the root-data staging directory.")
        }
        val outputs = locations.map { (partName, sourcePath) ->
            val output = File(outputDirectory, "$partName.tar").canonicalFile
            if (output.parentFile?.canonicalPath != outputDirectory.canonicalPath ||
                !ROOT_TAR_NAME.matches(output.name)
            ) {
                throw SecurityException("Root-data archive output is outside Pocket Archive's private cache.")
            }
            Triple(partName, sourcePath, output)
        }
        outputs.forEach { (_, _, output) ->
            if (output.exists() && !output.delete()) {
                throw IOException("Could not replace the temporary root-data archive.")
            }
        }

        try {
            return withService(requireRoot = true) { service ->
                outputs.mapNotNull { (partName, sourcePath, output) ->
                    if (!service.rootDirectoryExists(sourcePath)) return@mapNotNull null
                    exportRootDirectory(service, sourcePath, output)
                    if (!output.isFile || output.length() == 0L) {
                        throw IOException("The $partName root-data archive is empty.")
                    }
                    partName to output
                }
            }
        } catch (error: Exception) {
            outputs.forEach { (_, _, output) -> if (output.exists()) output.delete() }
            throw error
        }
    }

    fun restoreRootDirectories(
        locations: List<Pair<String, String>>,
        appUid: Int,
    ) {
        if (appUid < 1000) throw IllegalArgumentException("The installed app UID is invalid.")
        if (locations.isEmpty()) throw IllegalArgumentException("The root-data directory list is empty.")
        val archives = locations.map { (targetPath, archivePath) ->
            requireRootDataPath(targetPath)
            val archive = privateWorkingFile(archivePath)
            if (archive.length() == 0L) throw IOException("The root-data archive is empty.")
            targetPath to archive
        }
        withService(requireRoot = true) { service ->
            archives.forEach { (targetPath, archive) ->
                val result = OperationResultReceiver()
                ParcelFileDescriptor.open(archive, ParcelFileDescriptor.MODE_READ_ONLY).use { descriptor ->
                    service.restoreRootDirectory(targetPath, appUid, descriptor, result)
                }
                if (!result.await(ROOT_OPERATION_TIMEOUT_MINUTES, TimeUnit.MINUTES)) {
                    try {
                        service.cancel()
                    } catch (error: Exception) {
                        Log.i(TAG, "Could not cancel the timed-out root restore", error)
                    }
                    throw IOException("Root app-data restore timed out.")
                }
                val commandResult = result.value()
                if (commandResult.exitCode != 0) {
                    throw IOException(
                        commandError(commandResult, "Root app-data restore failed."),
                    )
                }
            }
        }
    }

    private fun exportRootDirectory(
        service: IShizukuBackupService,
        sourcePath: String,
        output: File,
    ) {
        val result = OperationResultReceiver()
        val source = service.backupRootDirectory(sourcePath, result)
        val copyFailure = AtomicReference<Exception?>()
        val copyComplete = CountDownLatch(1)
        val copyThread = Thread {
            try {
                ParcelFileDescriptor.AutoCloseInputStream(source).use { input ->
                    output.outputStream().use { destination -> input.copyTo(destination) }
                }
            } catch (error: Exception) {
                copyFailure.set(error)
            } finally {
                copyComplete.countDown()
            }
        }.apply {
            name = "pocket-archive-root-backup"
            isDaemon = true
            start()
        }

        if (!result.await(ROOT_OPERATION_TIMEOUT_MINUTES, TimeUnit.MINUTES)) {
            cancelAndClose(service, source)
            copyThread.join(CLEANUP_TIMEOUT_MS)
            throw IOException("Root app-data backup timed out.")
        }
        if (!copyComplete.await(CLEANUP_TIMEOUT_MS, TimeUnit.MILLISECONDS)) {
            cancelAndClose(service, source)
            copyThread.join(CLEANUP_TIMEOUT_MS)
            throw IOException("The root app-data stream stopped responding.")
        }
        val commandResult = result.value()
        if (commandResult.exitCode != 0) {
            throw IOException(commandError(commandResult, "Could not create a root-data archive."))
        }
        copyFailure.get()?.let {
            throw IOException("Could not save the root-data archive: ${it.message}", it)
        }
    }

    private fun <T> withService(
        requireRoot: Boolean = false,
        operation: (IShizukuBackupService) -> T,
    ): T = synchronized(serviceLock) {
        requireShizukuAccess(requireRoot)
        var connection = serviceConnection
        if (connection?.isServiceAlive() != true) {
            if (connection != null) {
                try {
                    Shizuku.unbindUserService(serviceArguments, connection, true)
                } catch (error: Exception) {
                    Log.i(TAG, "Could not clear the disconnected Shizuku backup service", error)
                }
            }
            connection = BackupServiceConnection()
            serviceConnection = connection
            Shizuku.bindUserService(serviceArguments, connection)
        }
        try {
            operation(connection.awaitService())
        } catch (error: Exception) {
            if (!connection.isServiceAlive()) {
                serviceConnection = null
                try {
                    Shizuku.unbindUserService(serviceArguments, connection, true)
                } catch (unbindError: Exception) {
                    Log.i(TAG, "Could not clear the failed Shizuku backup service", unbindError)
                }
            }
            throw error
        }
    }

    private fun requireShizukuAccess(requireRoot: Boolean = false) {
        if (!Shizuku.pingBinder()) {
            throw IOException("Shizuku is not running on this device.")
        }
        if (Shizuku.checkSelfPermission() != android.content.pm.PackageManager.PERMISSION_GRANTED) {
            throw IOException("Grant Pocket Archive permission in Shizuku before using Android-managed backups.")
        }
        val uid = Shizuku.getUid()
        if (uid != SHELL_UID && uid != ROOT_UID) {
            throw IOException("Shizuku did not provide a shell or root process for the Android backup operation.")
        }
        if (requireRoot && uid != ROOT_UID) {
            throw IOException("Shizuku must have root access for private app-data operations.")
        }
    }

    private fun privateWorkingDirectory(path: String): File {
        val root = cacheDirectory.canonicalFile
        val directory = File(path).canonicalFile
        if (directory.path != root.path && !directory.path.startsWith(root.path + File.separator)) {
            throw SecurityException("Android backup staging must remain in Pocket Archive's private cache.")
        }
        return directory
    }

    private fun privateWorkingFile(path: String): File {
        val root = cacheDirectory.canonicalFile
        val file = File(path).canonicalFile
        if (!file.path.startsWith(root.path + File.separator)) {
            throw SecurityException("Android restore input must remain in Pocket Archive's private cache.")
        }
        if (!file.isFile) throw IOException("The staged .ab backup is missing.")
        return file
    }

    private fun requireRootDataPath(path: String) {
        if (!ROOT_PRIVATE_PATH.matches(path) &&
            !ROOT_DEVICE_PATH.matches(path) &&
            !ROOT_SHARED_PATH.matches(path)
        ) {
            throw SecurityException("The root-data path is outside an app-owned directory.")
        }
    }

    private fun validateAndroidBackupFile(file: File) {
        if (!file.isFile || file.length() <= MINIMUM_BACKUP_SIZE) {
            throw IOException(
                "Android returned an empty legacy .ab backup. The app or device may have declined or omitted its data.",
            )
        }
        val header = ByteArray(BACKUP_HEADER.length)
        FileInputStream(file).use { input ->
            var offset = 0
            while (offset < header.size) {
                val count = input.read(header, offset, header.size - offset)
                if (count < 0) break
                offset += count
            }
            if (offset != header.size || String(header, StandardCharsets.UTF_8) != BACKUP_HEADER) {
                throw IOException("The file is not a valid Android .ab backup.")
            }
        }
    }

    private fun requireValidPackage(packageName: String) {
        if (!PACKAGE_NAME.matches(packageName)) {
            throw IllegalArgumentException("The Android package name is invalid.")
        }
    }

    private fun cancelAndClose(service: IShizukuBackupService, source: ParcelFileDescriptor) {
        try {
            service.cancel()
        } catch (error: Exception) {
            Log.i(TAG, "Could not cancel the Android backup process", error)
        }
        try {
            source.close()
        } catch (_: IOException) {
            // Best-effort cleanup after timeout.
        }
    }

    private fun commandError(result: CommandResult, fallback: String): String =
        result.errorOutput.trim().takeIf { it.isNotEmpty() } ?: "$fallback (exit ${result.exitCode})."

    private class BackupServiceConnection : ServiceConnection {
        private val connected = CountDownLatch(1)
        private val remoteService = AtomicReference<IShizukuBackupService?>()
        private val connectionError = AtomicReference<String?>()

        override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
            if (binder == null) {
                connectionError.set("Shizuku connected without a backup service binder.")
            } else {
                remoteService.set(IShizukuBackupService.Stub.asInterface(binder))
            }
            connected.countDown()
        }

        override fun onServiceDisconnected(name: ComponentName?) {
            remoteService.set(null)
            connectionError.compareAndSet(null, "The Shizuku backup service disconnected.")
            connected.countDown()
        }

        fun isServiceAlive(): Boolean = remoteService.get()?.asBinder()?.isBinderAlive == true

        fun awaitService(): IShizukuBackupService {
            if (!connected.await(SERVICE_CONNECTION_TIMEOUT_SECONDS, TimeUnit.SECONDS)) {
                throw IOException("Timed out while starting the Shizuku backup service.")
            }
            return remoteService.get()
                ?: throw IOException(connectionError.get() ?: "Could not connect to the Shizuku backup service.")
        }
    }

    private class OperationResultReceiver : IShizukuBackupCallback.Stub() {
        private val completed = CountDownLatch(1)
        @Volatile private var result: CommandResult? = null

        override fun onComplete(exitCode: Int, errorOutput: String?) {
            result = CommandResult(exitCode, errorOutput.orEmpty())
            completed.countDown()
        }

        fun await(timeout: Long, unit: TimeUnit): Boolean = completed.await(timeout, unit)

        fun value(): CommandResult = result
            ?: throw IOException("The Shizuku backup service returned no operation result.")
    }

    private data class CommandResult(val exitCode: Int, val errorOutput: String)

    companion object {
        @Volatile
        private var sharedInstance: ShizukuBackupBridge? = null

        fun shared(context: Context): ShizukuBackupBridge = synchronized(this) {
            sharedInstance ?: ShizukuBackupBridge(context.applicationContext).also {
                sharedInstance = it
            }
        }

        private const val TAG = "PocketArchiveBu"
        private const val SHELL_UID = 2000
        private const val ROOT_UID = 0
        private const val SERVICE_CONNECTION_TIMEOUT_SECONDS = 30L
        private const val OPERATION_TIMEOUT_MINUTES = 5L
        private const val RESTORE_TIMEOUT_MINUTES = 30L
        private const val CLEANUP_TIMEOUT_MS = 10_000L
        private const val ROOT_OPERATION_TIMEOUT_MINUTES = 30L
        private const val USER_SERVICE_TAG = "pocket-archive-android-backup"
        private const val USER_SERVICE_VERSION = 2
        private const val MINIMUM_BACKUP_SIZE = 24L
        private const val BACKUP_HEADER = "ANDROID BACKUP\n"
        private val PACKAGE_NAME = Regex("^[A-Za-z0-9_]+(?:\\.[A-Za-z0-9_]+)+$")
        private val ROOT_PRIVATE_PATH = Regex("^/data/user/[0-9]+/[A-Za-z0-9_]+(?:\\.[A-Za-z0-9_]+)+$")
        private val ROOT_DEVICE_PATH = Regex("^/data/user_de/[0-9]+/[A-Za-z0-9_]+(?:\\.[A-Za-z0-9_]+)+$")
        private val ROOT_SHARED_PATH = Regex("^/storage/emulated/[0-9]+/Android/(?:data|obb|media)/[A-Za-z0-9_]+(?:\\.[A-Za-z0-9_]+)+$")
        private val ROOT_TAR_NAME = Regex("^(?:private|shared)-[a-z-]+\\.tar$")
    }
}
