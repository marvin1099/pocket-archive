package dev.pocketarchive.pocket_archive

import android.app.Activity
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageInstaller
import android.net.Uri
import android.os.Build
import android.provider.Settings
import java.io.File
import java.io.IOException
import java.util.UUID
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException

/** Unprivileged installation. Android decides whether the user allows it. */
internal class LocalApkInstaller(private val activity: Activity) {
    private var permissionResult: CompletableFuture<Boolean>? = null

    fun install(apks: List<File>) {
        requireInstallPermission()
        val installer = activity.packageManager.packageInstaller
        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
        params.setSize(apks.sumOf { it.length() })
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            params.setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_REQUIRED)
        }
        val sessionId = installer.createSession(params)
        val action = "${activity.packageName}.INSTALL.${UUID.randomUUID()}"
        val result = CompletableFuture<String?>()
        val receiver = installReceiver(result)
        var registered = false
        var installed = false
        var callback: PendingIntent? = null
        try {
            val permission = "${activity.packageName}.INSTALL_RESULT"
            val filter = IntentFilter(action)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                activity.registerReceiver(receiver, filter, permission, null, Context.RECEIVER_NOT_EXPORTED)
            } else {
                activity.registerReceiver(receiver, filter, permission, null)
            }
            registered = true
            callback = PendingIntent.getBroadcast(
                activity, sessionId, Intent(action).setPackage(activity.packageName),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE,
            )
            installer.openSession(sessionId).use { session ->
                apks.forEachIndexed { index, apk ->
                    session.openWrite("$index.apk", 0, apk.length()).use { output ->
                        apk.inputStream().use { input -> input.copyTo(output) }
                        session.fsync(output)
                    }
                }
                session.commit(callback.intentSender)
            }
            val error = await(result, "Android did not report an install result. Check the installed apps before retrying.")
            if (error != null) throw IOException(error)
            installed = true
        } finally {
            callback?.cancel()
            if (registered) activity.unregisterReceiver(receiver)
            if (!installed) {
                try {
                    installer.abandonSession(sessionId)
                } catch (_: RuntimeException) {
                    // Android may already have finalized the session.
                }
            }
        }
    }

    private fun installReceiver(result: CompletableFuture<String?>): BroadcastReceiver =
        object : BroadcastReceiver() {
            @Suppress("DEPRECATION")
            override fun onReceive(context: Context, intent: Intent) {
                when (intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)) {
                    PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                        val prompt = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            intent.getParcelableExtra(Intent.EXTRA_INTENT, Intent::class.java)
                        } else {
                            intent.getParcelableExtra<Intent>(Intent.EXTRA_INTENT)
                        }
                        try {
                            if (prompt == null) throw IOException("Android did not provide an install confirmation.")
                            activity.startActivity(prompt)
                        } catch (error: Exception) {
                            result.complete(error.message ?: "Could not open Android's install confirmation.")
                        }
                    }
                    PackageInstaller.STATUS_SUCCESS -> result.complete(null)
                    PackageInstaller.STATUS_FAILURE_ABORTED -> result.complete("Android APK installation was cancelled.")
                    else -> result.complete(
                        intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE)
                            ?: "Android rejected the APK installation.",
                    )
                }
            }
        }

    @Suppress("DEPRECATION")
    private fun requireInstallPermission() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O ||
            activity.packageManager.canRequestPackageInstalls()
        ) return
        val allowed = CompletableFuture<Boolean>()
        activity.runOnUiThread {
            permissionResult = allowed
            try {
                activity.startActivityForResult(
                    Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:${activity.packageName}")),
                    INSTALL_PERMISSION_REQUEST,
                )
            } catch (_: RuntimeException) {
                permissionResult = null
                allowed.complete(false)
            }
        }
        if (!await(allowed, "Timed out waiting for permission to install apps.")) {
            throw IOException("Android did not allow Pocket Archive to install apps from this source.")
        }
    }

    fun onActivityResult(requestCode: Int): Boolean {
        if (requestCode != INSTALL_PERMISSION_REQUEST) return false
        val result = permissionResult
        permissionResult = null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            result?.complete(activity.packageManager.canRequestPackageInstalls())
        }
        return true
    }

    fun close() {
        permissionResult?.complete(false)
        permissionResult = null
    }

    private fun <T> await(result: CompletableFuture<T>, timeoutMessage: String): T =
        try {
            result.get(10, TimeUnit.MINUTES)
        } catch (_: TimeoutException) {
            throw IOException(timeoutMessage)
        }

    companion object {
        private const val INSTALL_PERMISSION_REQUEST = 20546
    }
}
