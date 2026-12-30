package dev.pocketarchive.pocket_archive

import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import rikka.shizuku.Shizuku
import java.io.File
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.security.MessageDigest
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

class MainActivity : FlutterActivity() {
    private val channelName = "dev.pocketarchive/device"
    private val archiveChannelName = "dev.pocketarchive/archive"
    private val mainHandler = Handler(Looper.getMainLooper())
    private val executor: ExecutorService = Executors.newSingleThreadExecutor()
    private val shizukuBackupBridge by lazy { ShizukuBackupBridge.shared(applicationContext) }
    private val localApkInstaller = LocalApkInstaller(this)
    private lateinit var channel: MethodChannel
    private lateinit var archiveChannel: MethodChannel
    private var hasShizukuListener = false
    private var pendingShizukuPermissionResult: MethodChannel.Result? = null
    private var pendingArchiveSaveResult: MethodChannel.Result? = null
    private var pendingArchiveSaveSource: File? = null

    private val permissionResultListener =
        Shizuku.OnRequestPermissionResultListener { requestCode, grantResult ->
            if (requestCode == SHIZUKU_PERMISSION_REQUEST) {
                mainHandler.post {
                    val pendingResult = pendingShizukuPermissionResult
                    pendingShizukuPermissionResult = null
                    pendingResult?.success(grantResult == PackageManager.PERMISSION_GRANTED)
                }
            }
        }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
        channel.setMethodCallHandler(::handleMethodCall)
        archiveChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            archiveChannelName,
        )
        archiveChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "saveArchive" -> saveArchiveToUserLocation(call, result)
                else -> result.notImplemented()
            }
        }
        try {
            Shizuku.addRequestPermissionResultListener(permissionResultListener)
            hasShizukuListener = true
        } catch (error: RuntimeException) {
            Log.i(TAG, "Shizuku permission callbacks are unavailable", error)
        }
    }

    private fun handleMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "deviceInfo" -> result.success(deviceInfo())
            "listApps" -> runInBackground(result, "inventory_error") { listApps() }
            "exportApks" -> {
                val packageName = call.argument<String>("packageName")
                val targetDirectory = call.argument<String>("targetDirectory")
                if (packageName == null || targetDirectory == null) {
                    result.error("invalid_arguments", "Package name and export directory are required.", null)
                } else {
                    runInBackground(result, "apk_export_error") {
                        exportApks(packageName, targetDirectory)
                    }
                }
            }
            "exportAndroidManagedBackup" -> {
                val packageName = call.argument<String>("packageName")
                val targetDirectory = call.argument<String>("targetDirectory")
                if (packageName == null || targetDirectory == null) {
                    result.error("invalid_arguments", "Package name and backup directory are required.", null)
                } else {
                    runInBackground(result, "android_backup_error") {
                        shizukuBackupBridge
                            .exportAndroidManagedBackup(packageName, targetDirectory)
                            .canonicalPath
                    }
                }
            }
            "exportRootData" -> {
                val packageName = call.argument<String>("packageName")
                val artifactType = call.argument<String>("artifactType")
                val targetDirectory = call.argument<String>("targetDirectory")
                val accessMode = call.argument<String>("accessMode")
                if (packageName == null || artifactType == null ||
                    targetDirectory == null || accessMode == null
                ) {
                    result.error(
                        "invalid_arguments",
                        "Package name, artifact type, export directory, and access mode are required.",
                        null,
                    )
                } else {
                    runInBackground(result, "root_backup_error") {
                        exportRootData(packageName, artifactType, targetDirectory, accessMode)
                    }
                }
            }
            "restoreRootData" -> {
                val packageName = call.argument<String>("packageName")
                val artifactType = call.argument<String>("artifactType")
                val archivePaths = call.argument<List<String>>("archivePaths")
                val partNames = call.argument<List<String>>("partNames")
                val accessMode = call.argument<String>("accessMode")
                if (packageName == null || artifactType == null ||
                    archivePaths == null || partNames == null || accessMode == null
                ) {
                    result.error(
                        "invalid_arguments",
                        "Package, artifact type, root archives, and access mode are required.",
                        null,
                    )
                } else {
                    runInBackground(result, "root_restore_error") {
                        restoreRootData(
                            packageName,
                            artifactType,
                            archivePaths,
                            partNames,
                            accessMode,
                        )
                        true
                    }
                }
            }
            "checkRoot" -> runInBackground(result, "root_check_error") {
                checkRootAccess()
            }
            "restoreAndroidManagedBackup" -> {
                val archivePath = call.argument<String>("archivePath")
                if (archivePath == null) {
                    result.error("invalid_arguments", "The staged .ab archive path is required.", null)
                } else {
                    runInBackground(result, "android_restore_error") {
                        shizukuBackupBridge.restoreAndroidManagedBackup(archivePath)
                        true
                    }
                }
            }
            "requestShizukuPermission" -> requestShizukuPermission(result)
            "inspectApk" -> runInBackground(result, "apk_inspection_error") {
                inspectApk(privateWorkingFile(requireNotNull(call.argument<String>("path"))))
            }
            "installApks" -> runInBackground(result, "apk_install_error") {
                val apks = requireNotNull(call.argument<List<String>>("paths")).map(::privateWorkingFile)
                require(apks.isNotEmpty() && apks.distinct().size == apks.size)
                val base = if (apks.size == 1) apks.single() else apks.single { it.name == "base.apk" }
                if (inspectApk(base)["packageName"] == packageName) {
                    throw IllegalArgumentException("Restore Pocket Archive itself from a desktop ADB connection.")
                }
                if (!shizukuBackupBridge.tryInstallApks(android.os.Process.myUid() / USER_ID_RANGE, apks)) {
                    localApkInstaller.install(apks)
                }
                true
            }
            else -> result.notImplemented()
        }
    }

    @Suppress("DEPRECATION")
    private fun saveArchiveToUserLocation(
        call: MethodCall,
        result: MethodChannel.Result,
    ) {
        val sourcePath = call.argument<String>("archivePath")
        val suggestedName = call.argument<String>("suggestedName")
        if (sourcePath.isNullOrBlank() || suggestedName.isNullOrBlank()) {
            result.error(
                "invalid_arguments",
                "An archive path and suggested filename are required.",
                null,
            )
            return
        }
        val source = File(sourcePath)
        if (!source.isFile || !source.canRead()) {
            result.error("archive_unavailable", "The archive file cannot be read.", null)
            return
        }
        if (pendingArchiveSaveResult != null) {
            result.error(
                "save_in_progress",
                "An archive save location is already open.",
                null,
            )
            return
        }

        pendingArchiveSaveSource = source
        pendingArchiveSaveResult = result
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "application/octet-stream"
            putExtra(Intent.EXTRA_TITLE, suggestedName)
        }
        try {
            startActivityForResult(intent, SAVE_ARCHIVE_REQUEST)
        } catch (error: Exception) {
            pendingArchiveSaveSource = null
            pendingArchiveSaveResult = null
            result.error(
                "save_picker_unavailable",
                error.message ?: "Could not open a save location.",
                null,
            )
        }
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (localApkInstaller.onActivityResult(requestCode)) return
        if (requestCode != SAVE_ARCHIVE_REQUEST) return

        val result = pendingArchiveSaveResult
        val source = pendingArchiveSaveSource
        pendingArchiveSaveResult = null
        pendingArchiveSaveSource = null
        val destination = data?.data
        if (result == null) return
        if (resultCode != RESULT_OK || destination == null) {
            result.success(null)
            return
        }
        if (source == null) {
            result.error("archive_unavailable", "The archive file is unavailable.", null)
            return
        }

        executor.execute {
            try {
                val output = contentResolver.openOutputStream(destination, "wt")
                    ?: throw IllegalStateException("Could not open the selected save location.")
                source.inputStream().buffered().use { input ->
                    output.buffered().use { target ->
                        input.copyTo(target, ARCHIVE_COPY_BUFFER_SIZE)
                    }
                }
                mainHandler.post { result.success(destination.toString()) }
            } catch (error: Exception) {
                Log.w(TAG, "Could not save archive to the selected location", error)
                mainHandler.post {
                    result.error(
                        "archive_save_error",
                        error.message ?: "Could not save the archive.",
                        null,
                    )
                }
            }
        }
    }

    private fun runInBackground(
        result: MethodChannel.Result,
        errorCode: String,
        operation: () -> Any?,
    ) {
        executor.execute {
            try {
                val value = operation()
                mainHandler.post { result.success(value) }
            } catch (error: Exception) {
                Log.w(TAG, "Android device operation failed", error)
                mainHandler.post {
                    result.error(errorCode, error.message ?: "Android operation failed.", null)
                }
            }
        }
    }

    private fun deviceInfo(): Map<String, Any?> {
        var shizukuAvailable = false
        var shizukuPermissionGranted = false
        var shizukuUid: Int? = null
        try {
            shizukuAvailable = Shizuku.pingBinder()
            if (shizukuAvailable) {
                shizukuPermissionGranted =
                    Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED
                if (shizukuPermissionGranted) {
                    shizukuUid = Shizuku.getUid()
                }
            }
        } catch (error: RuntimeException) {
            Log.i(TAG, "Shizuku status could not be read", error)
        }
        return mapOf(
            "model" to Build.MODEL,
            "manufacturer" to Build.MANUFACTURER,
            "androidRelease" to Build.VERSION.RELEASE,
            "androidSdk" to Build.VERSION.SDK_INT,
            "buildType" to Build.TYPE,
            "shizukuAvailable" to shizukuAvailable,
            "shizukuPermissionGranted" to shizukuPermissionGranted,
            "shizukuUid" to shizukuUid,
        )
    }

    @Suppress("DEPRECATION")
    private fun listApps(): List<Map<String, Any?>> {
        val applications = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            packageManager.getInstalledApplications(PackageManager.ApplicationInfoFlags.of(0L))
        } else {
            packageManager.getInstalledApplications(0)
        }
        return applications
            .asSequence()
            .filter { (it.flags and ApplicationInfo.FLAG_SYSTEM) == 0 }
            .mapNotNull { applicationInfo ->
                try {
                    val packageInfo = getPackageInfo(applicationInfo.packageName)
                    mapOf(
                        "packageName" to applicationInfo.packageName,
                        "label" to applicationInfo.loadLabel(packageManager).toString(),
                        "versionName" to packageInfo.versionName,
                        "versionCode" to versionCode(packageInfo),
                        "targetSdk" to applicationInfo.targetSdkVersion,
                        "signingCertificateSha256" to signingCertificateHashes(packageInfo),
                        "systemApp" to false,
                    )
                } catch (error: PackageManager.NameNotFoundException) {
                    Log.i(TAG, "Skipping app no longer installed: ${applicationInfo.packageName}")
                    null
                }
            }
            .sortedBy { it["label"].toString().lowercase() }
            .toList()
    }

    private fun checkRootAccess(): Map<String, Any?> {
        try {
            if (Shizuku.pingBinder() &&
                Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED &&
                Shizuku.getUid() == 0
            ) {
                return mapOf("rootMode" to "shizukuRoot")
            }
        } catch (error: RuntimeException) {
            Log.i(TAG, "Shizuku root status could not be checked", error)
        }
        val process = try {
            ProcessBuilder("su", "-c", "id").redirectErrorStream(true).start()
        } catch (_: Exception) {
            return mapOf("rootMode" to null)
        }
        val output = ByteArrayOutputStream()
        val reader = drainStream(process.inputStream, output, "pocket-archive-root-check")
        val granted = try {
            process.waitFor(ROOT_CHECK_TIMEOUT_SECONDS, TimeUnit.SECONDS) &&
                process.exitValue() == 0 &&
                Regex("uid=0(?:\\(|\\s)").containsMatchIn(output.toString(Charsets.UTF_8.name()))
        } catch (error: Exception) {
            process.destroy()
            false
        } finally {
            reader.join(STREAM_JOIN_TIMEOUT_MS)
        }
        return mapOf("rootMode" to if (granted) "suRoot" else null)
    }

    private fun exportRootData(
        packageName: String,
        artifactType: String,
        targetDirectory: String,
        accessMode: String,
    ): List<Map<String, String>> {
        requireValidPackage(packageName)
        requireRootMode(accessMode)
        val outputDirectory = privateWorkingDirectory(targetDirectory)
        if (!outputDirectory.exists() && !outputDirectory.mkdirs()) {
            throw IllegalStateException("Could not create the root-data staging directory.")
        }
        val locations = rootDataLocations(packageName, artifactType)
        val exported = if (accessMode == "shizukuRoot") {
            shizukuBackupBridge
                .exportRootDirectories(locations, outputDirectory.canonicalPath)
                .map { (partName, file) ->
                    if (!file.isFile || file.length() == 0L) {
                        throw IllegalStateException("The $partName root-data archive is empty.")
                    }
                    mapOf("partName" to partName, "path" to file.canonicalPath)
                }
        } else {
            locations.mapNotNull { (partName, path) ->
                val output = File(outputDirectory, "$partName.tar")
                if (output.exists() && !output.delete()) {
                    throw IllegalStateException("Could not replace a temporary root-data archive.")
                }
                if (!rootDirectoryExistsWithSu(path)) {
                    null
                } else {
                    exportRootDirectoryWithSu(path, output)
                    if (!output.isFile || output.length() == 0L) {
                        throw IllegalStateException("The $partName root-data archive is empty.")
                    }
                    mapOf("partName" to partName, "path" to output.canonicalPath)
                }
            }
        }
        if (exported.isEmpty()) {
            throw IllegalStateException("No app-data folders were found for $packageName.")
        }
        return exported
    }

    private fun restoreRootData(
        packageName: String,
        artifactType: String,
        archivePaths: List<String>,
        partNames: List<String>,
        accessMode: String,
    ) {
        requireValidPackage(packageName)
        requireRootMode(accessMode)
        if (archivePaths.isEmpty() || archivePaths.size != partNames.size) {
            throw IllegalArgumentException("The root-data archive list is invalid.")
        }
        val applicationInfo = packageManager.getApplicationInfo(packageName, 0)
        val uid = applicationInfo.uid
        val expectedLocations = rootDataLocations(packageName, artifactType).toMap()
        if (partNames.distinct().size != partNames.size ||
            partNames.any { partName -> !expectedLocations.containsKey(partName) }
        ) {
            throw SecurityException("The root-data archive part does not match the app.")
        }
        val restoreLocations = archivePaths.indices.map { index ->
            val archive = privateWorkingFile(archivePaths[index])
            if (archive.name != "${partNames[index]}.tar" || archive.length() == 0L) {
                throw SecurityException("The root-data archive is missing or invalid.")
            }
            val target = expectedLocations.getValue(partNames[index])
            target to archive.canonicalPath
        }
        if (accessMode == "shizukuRoot") {
            shizukuBackupBridge.restoreRootDirectories(restoreLocations, uid)
        } else {
            restoreLocations.forEach { (target, archivePath) ->
                val archive = File(archivePath)
                restoreRootDirectoryWithSu(packageName, target, uid, archive)
            }
        }
    }

    private fun rootDataLocations(
        packageName: String,
        artifactType: String,
    ): List<Pair<String, String>> {
        val applicationInfo = packageManager.getApplicationInfo(packageName, 0)
        val userId = applicationInfo.uid / USER_ID_RANGE
        return when (artifactType) {
            "private_app_data" -> buildList {
                add("private-credential" to applicationInfo.dataDir)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                    add("private-device" to applicationInfo.deviceProtectedDataDir)
                }
            }
            "shared_external_files" -> {
                val externalRoot = "/storage/emulated/$userId/Android"
                listOf(
                    "shared-data" to "$externalRoot/data/$packageName",
                    "shared-obb" to "$externalRoot/obb/$packageName",
                    "shared-media" to "$externalRoot/media/$packageName",
                )
            }
            else -> throw IllegalArgumentException("Unsupported root-data artifact type.")
        }
    }

    private fun privateWorkingDirectory(path: String): File {
        val root = cacheDir.canonicalFile
        val directory = File(path).canonicalFile
        if (directory.path != root.path &&
            !directory.path.startsWith(root.path + File.separator)
        ) {
            throw SecurityException("Root-data staging must remain in Pocket Archive's private cache.")
        }
        return directory
    }

    private fun privateWorkingFile(path: String): File {
        val root = cacheDir.canonicalFile
        val file = File(path).canonicalFile
        if (!file.path.startsWith(root.path + File.separator) || !file.isFile) {
            throw SecurityException("Restore input must be a staged file in Pocket Archive's private cache.")
        }
        return file
    }

    private fun requireRootMode(accessMode: String) {
        if (accessMode != "suRoot" && accessMode != "shizukuRoot") {
            throw SecurityException("Root access must be confirmed before this app-data operation.")
        }
        if (accessMode == "shizukuRoot" &&
            (!Shizuku.pingBinder() ||
                Shizuku.checkSelfPermission() != PackageManager.PERMISSION_GRANTED ||
                Shizuku.getUid() != 0)
        ) {
            throw SecurityException("Shizuku root access is no longer authorized.")
        }
    }

    private fun rootDirectoryExistsWithSu(path: String): Boolean {
        val process = ProcessBuilder("su", "-c", "test -d '${path}'").start()
        val stderr = drainStream(process.errorStream, ByteArrayOutputStream(), "pocket-archive-root-test")
        val exited = process.waitFor(ROOT_CHECK_TIMEOUT_SECONDS, TimeUnit.SECONDS)
        if (!exited) {
            process.destroy()
            throw IllegalStateException("Root directory check timed out.")
        }
        stderr.join(STREAM_JOIN_TIMEOUT_MS)
        return process.exitValue() == 0
    }

    private fun exportRootDirectoryWithSu(path: String, output: File) {
        val command = "exec tar -cpf - -C '${path}' ."
        val process = ProcessBuilder("su", "-c", command).start()
        val stderrBytes = ByteArrayOutputStream()
        val stderr = drainStream(process.errorStream, stderrBytes, "pocket-archive-root-tar-error")
        try {
            process.inputStream.use { source ->
                output.outputStream().use { destination -> source.copyTo(destination) }
            }
            if (!process.waitFor(ROOT_OPERATION_TIMEOUT_MINUTES, TimeUnit.MINUTES)) {
                process.destroy()
                throw IllegalStateException("Root app-data backup timed out.")
            }
            stderr.join(STREAM_JOIN_TIMEOUT_MS)
            if (process.exitValue() != 0) {
                throw IllegalStateException(
                    stderrBytes.toString(Charsets.UTF_8.name()).trim()
                        .ifEmpty { "Could not create the root-data tar archive." },
                )
            }
        } catch (error: Exception) {
            process.destroy()
            if (output.exists()) output.delete()
            throw error
        }
    }

    private fun restoreRootDirectoryWithSu(
        packageName: String,
        target: String,
        appUid: Int,
        archive: File,
    ) {
        val command = "set -e; am force-stop $packageName; " +
            "rm -rf '$target'; mkdir -p '$target'; " +
            "tar -xpf - -C '$target'; " +
            "chown -R $appUid:$appUid '$target'; restorecon -RF '$target'"
        val process = ProcessBuilder("su", "-c", command).start()
        val stdoutBytes = ByteArrayOutputStream()
        val stderrBytes = ByteArrayOutputStream()
        val stdout = drainStream(process.inputStream, stdoutBytes, "pocket-archive-root-restore-out")
        val stderr = drainStream(process.errorStream, stderrBytes, "pocket-archive-root-restore-error")
        try {
            archive.inputStream().use { source ->
                process.outputStream.use { destination -> source.copyTo(destination) }
            }
            if (!process.waitFor(ROOT_OPERATION_TIMEOUT_MINUTES, TimeUnit.MINUTES)) {
                process.destroy()
                throw IllegalStateException("Root app-data restore timed out.")
            }
            stdout.join(STREAM_JOIN_TIMEOUT_MS)
            stderr.join(STREAM_JOIN_TIMEOUT_MS)
            if (process.exitValue() != 0) {
                val diagnostic = listOf(
                    stdoutBytes.toString(Charsets.UTF_8.name()).trim(),
                    stderrBytes.toString(Charsets.UTF_8.name()).trim(),
                ).filter { it.isNotEmpty() }.joinToString("\n")
                throw IllegalStateException(diagnostic.ifEmpty { "Root app-data restore failed." })
            }
        } catch (error: Exception) {
            process.destroy()
            throw error
        }
    }

    private fun drainStream(input: InputStream, output: ByteArrayOutputStream, name: String): Thread =
        Thread {
            input.use { it.copyTo(output) }
        }.apply {
            this.name = name
            isDaemon = true
            start()
        }

    private fun requireValidPackage(packageName: String) {
        if (!PACKAGE_NAME.matches(packageName)) {
            throw IllegalArgumentException("The Android package name is invalid.")
        }
    }

    private fun exportApks(packageName: String, targetDirectory: String): List<Map<String, String>> {
        if (!PACKAGE_NAME.matches(packageName)) {
            throw IllegalArgumentException("The Android package name is invalid.")
        }
        val cacheRoot = cacheDir.canonicalFile
        val outputDirectory = File(targetDirectory).canonicalFile
        if (outputDirectory.path != cacheRoot.path &&
            !outputDirectory.path.startsWith(cacheRoot.path + File.separator)
        ) {
            throw SecurityException("APK export must stay within Pocket Archive's temporary cache.")
        }
        if (!outputDirectory.exists() && !outputDirectory.mkdirs()) {
            throw IllegalStateException("Could not create the temporary APK export directory.")
        }

        val applicationInfo = packageManager.getApplicationInfo(packageName, 0)
        val sourcePaths = buildList {
            add(applicationInfo.sourceDir)
            applicationInfo.splitSourceDirs?.let { addAll(it) }
        }.distinct()
        if (sourcePaths.isEmpty()) {
            throw IllegalStateException("Android did not report any APK files for this app.")
        }

        return sourcePaths.mapIndexed { index, path ->
            val source = File(path)
            if (!source.isFile || source.length() <= 0L) {
                throw IllegalStateException("An installed APK is not readable: ${source.name}")
            }
            val originalName = source.nameWithoutExtension
            val splitName = if (source.name == "base.apk") "base" else originalName
            if (!SPLIT_NAME.matches(splitName)) {
                throw IllegalStateException("Android returned an unexpected split APK name.")
            }
            val output = File(outputDirectory, "apk-$index.apk")
            source.inputStream().use { input ->
                output.outputStream().use { target -> input.copyTo(target) }
            }
            mapOf("path" to output.canonicalPath, "splitName" to splitName)
        }
    }

    @Suppress("DEPRECATION")
    private fun getPackageInfo(packageName: String): PackageInfo {
        val signatureFlag = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            PackageManager.GET_SIGNING_CERTIFICATES
        } else {
            PackageManager.GET_SIGNATURES
        }
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            packageManager.getPackageInfo(
                packageName,
                PackageManager.PackageInfoFlags.of(signatureFlag.toLong()),
            )
        } else {
            packageManager.getPackageInfo(packageName, signatureFlag)
        }
    }

    @Suppress("DEPRECATION")
    private fun inspectApk(apk: File): Map<String, Any> {
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            PackageManager.GET_SIGNING_CERTIFICATES
        } else {
            PackageManager.GET_SIGNATURES
        }
        val info = packageManager.getPackageArchiveInfo(apk.path, flags)
            ?: throw IllegalArgumentException("Android could not read the base APK.")
        return mapOf(
            "packageName" to info.packageName,
            "versionCode" to versionCode(info),
            "signingCertificateSha256" to signingCertificateHashes(info),
        )
    }

    private fun versionCode(packageInfo: PackageInfo): Long =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            packageInfo.longVersionCode
        } else {
            @Suppress("DEPRECATION")
            packageInfo.versionCode.toLong()
        }

    @Suppress("DEPRECATION")
    private fun signingCertificateHashes(packageInfo: PackageInfo): List<String> {
        val certificates = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            packageInfo.signingInfo?.apkContentsSigners
                ?: packageInfo.signatures
                ?: emptyArray()
        } else {
            packageInfo.signatures ?: emptyArray()
        }
        return certificates
            .mapNotNull { signature ->
                try {
                    MessageDigest.getInstance("SHA-256")
                        .digest(signature.toByteArray())
                        .joinToString("") { byte -> "%02x".format(byte) }
                } catch (error: Exception) {
                    Log.w(TAG, "Could not calculate APK signer fingerprint", error)
                    null
                }
            }
            .distinct()
            .sorted()
    }

    private fun requestShizukuPermission(result: MethodChannel.Result) {
        try {
            if (!Shizuku.pingBinder()) {
                result.error("shizuku_unavailable", "Shizuku is not running on this device.", null)
                return
            }
            if (Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED) {
                result.success(true)
                return
            }
            if (!hasShizukuListener) {
                result.error(
                    "shizuku_permission_unavailable",
                    "Shizuku permission callbacks are unavailable in this app session.",
                    null,
                )
                return
            }
            if (pendingShizukuPermissionResult != null) {
                result.error(
                    "shizuku_permission_in_progress",
                    "A Shizuku permission request is already in progress.",
                    null,
                )
                return
            }
            pendingShizukuPermissionResult = result
            Shizuku.requestPermission(SHIZUKU_PERMISSION_REQUEST)
        } catch (error: RuntimeException) {
            pendingShizukuPermissionResult = null
            result.error("shizuku_error", error.message ?: "Could not request Shizuku permission.", null)
        }
    }

    override fun onDestroy() {
        if (hasShizukuListener) {
            try {
                Shizuku.removeRequestPermissionResultListener(permissionResultListener)
            } catch (error: RuntimeException) {
                Log.i(TAG, "Could not remove Shizuku permission listener", error)
            }
        }
        localApkInstaller.close()
        executor.shutdownNow()
        super.onDestroy()
    }

    companion object {
        private const val TAG = "PocketArchive"
        private const val SHIZUKU_PERMISSION_REQUEST = 7312
        private const val SAVE_ARCHIVE_REQUEST = 20545
        private const val ARCHIVE_COPY_BUFFER_SIZE = 64 * 1024
        private const val ROOT_CHECK_TIMEOUT_SECONDS = 90L
        private const val ROOT_OPERATION_TIMEOUT_MINUTES = 30L
        private const val STREAM_JOIN_TIMEOUT_MS = 5000L
        private const val USER_ID_RANGE = 100000
        private val PACKAGE_NAME = Regex("^[A-Za-z0-9_]+(?:\\.[A-Za-z0-9_]+)+$")
        private val SPLIT_NAME = Regex("^[A-Za-z0-9_.-]+$")
    }
}
