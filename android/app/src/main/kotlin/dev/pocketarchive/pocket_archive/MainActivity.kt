package dev.pocketarchive.pocket_archive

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
import java.security.MessageDigest
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private val channelName = "dev.pocketarchive/device"
    private val mainHandler = Handler(Looper.getMainLooper())
    private val executor: ExecutorService = Executors.newSingleThreadExecutor()
    private lateinit var channel: MethodChannel
    private var hasShizukuListener = false

    private val permissionResultListener =
        Shizuku.OnRequestPermissionResultListener { requestCode, grantResult ->
            if (requestCode == SHIZUKU_PERMISSION_REQUEST) {
                mainHandler.post {
                    if (::channel.isInitialized) {
                        channel.invokeMethod(
                            "shizukuPermissionResult",
                            grantResult == PackageManager.PERMISSION_GRANTED,
                        )
                    }
                }
            }
        }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
        channel.setMethodCallHandler(::handleMethodCall)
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
            "requestShizukuPermission" -> requestShizukuPermission(result)
            "installApks" -> result.error(
                "unsupported",
                "On-device APK installation is not implemented. Restore from a desktop ADB connection.",
                null,
            )
            else -> result.notImplemented()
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
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            packageManager.getPackageInfo(packageName, PackageManager.PackageInfoFlags.of(0L))
        } else {
            packageManager.getPackageInfo(packageName, 0)
        }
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
            Shizuku.requestPermission(SHIZUKU_PERMISSION_REQUEST)
            result.success(false)
        } catch (error: RuntimeException) {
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
        executor.shutdownNow()
        super.onDestroy()
    }

    companion object {
        private const val TAG = "PocketArchive"
        private const val SHIZUKU_PERMISSION_REQUEST = 7312
        private val PACKAGE_NAME = Regex("^[A-Za-z0-9_]+(?:\\.[A-Za-z0-9_]+)+$")
        private val SPLIT_NAME = Regex("^[A-Za-z0-9_.-]+$")
    }
}
