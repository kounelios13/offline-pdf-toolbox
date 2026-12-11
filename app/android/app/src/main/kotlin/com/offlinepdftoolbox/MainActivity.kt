package com.offlinepdftoolbox

import android.Manifest
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.StrictMode
import android.view.WindowManager
import com.offlinepdftoolbox.bridge.BackgroundJobHostApi
import com.offlinepdftoolbox.bridge.JobEventsFlutterApi
import com.offlinepdftoolbox.bridge.PdfGatekeeperHostApi
import com.offlinepdftoolbox.isolated.PdfiumIsolatedClient
import com.offlinepdftoolbox.storage.ShareProvider
import com.offlinepdftoolbox.storage.StorageProvider
import com.offlinepdftoolbox.storage.TemporaryFileManager
import com.offlinepdftoolbox.worker.JobQueueRepository
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * Main Flutter host Activity wiring Pigeon APIs ([PdfGatekeeperHostApi],
 * [BackgroundJobHostApi], [JobEventsFlutterApi]), `platform_shell` SAF/Share/Security
 * [MethodChannel], and ADR-004 cold-start retention cleanup.
 */
class MainActivity : FlutterActivity(), PlatformShellActivityDelegate {

    private var hostBridge: PlatformHostBridge? = null
    private var shellChannel: MethodChannel? = null

    private var pendingPickDocumentsResult: MethodChannel.Result? = null
    private var pendingSaveDestinationResult: MethodChannel.Result? = null
    private var secureScreenCount: Int = 0
    private val cleanupScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val activityScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    override fun onCreate(savedInstanceState: Bundle?) {
        configureDebugStrictMode()
        super.onCreate(savedInstanceState)
        if (coldStartCleanupStarted.compareAndSet(false, true)) {
            cleanupScope.launch {
                runColdStartRetentionCleanup()
            }
        }
        requestPostNotificationsIfNeeded()
    }

    private fun configureDebugStrictMode() {
        val isDebuggable = (applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0
        if (!isDebuggable) return
        StrictMode.setThreadPolicy(
            StrictMode.ThreadPolicy.Builder()
                .detectNetwork()
                .penaltyLog()
                .build(),
        )
        StrictMode.setVmPolicy(
            StrictMode.VmPolicy.Builder()
                .detectLeakedClosableObjects()
                .detectFileUriExposure()
                .detectActivityLeaks()
                .penaltyLog()
                .build(),
        )
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger

        val bridge = PlatformHostBridge(applicationContext, this)
        hostBridge = bridge

        PdfGatekeeperHostApi.setUp(messenger, bridge)
        BackgroundJobHostApi.setUp(messenger, bridge)
        bridge.attachEventsApi(JobEventsFlutterApi(messenger))

        val channel = MethodChannel(messenger, PlatformHostBridge.PLATFORM_SHELL_CHANNEL)
        channel.setMethodCallHandler(bridge)
        shellChannel = channel
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        PdfGatekeeperHostApi.setUp(messenger, null)
        BackgroundJobHostApi.setUp(messenger, null)
        shellChannel?.setMethodCallHandler(null)
        shellChannel = null
        hostBridge?.dispose()
        hostBridge = null
        runOnUiThread {
            secureScreenCount = 0
            window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
        }
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onDestroy() {
        cleanupScope.cancel()
        activityScope.cancel()
        pendingPickDocumentsResult = null
        pendingSaveDestinationResult = null
        super.onDestroy()
    }

    override fun launchDocumentPicker(
        mimeTypes: List<String>,
        allowMultiple: Boolean,
        result: MethodChannel.Result,
    ) {
        pendingPickDocumentsResult?.success(emptyList<Map<String, Any>>())
        pendingPickDocumentsResult = result

        val normalizedMimes = mimeTypes.filter { it.isNotBlank() }.ifEmpty { listOf("application/pdf") }
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = if (normalizedMimes.size == 1) normalizedMimes.first() else "*/*"
            if (normalizedMimes.size > 1) {
                putExtra(Intent.EXTRA_MIME_TYPES, normalizedMimes.toTypedArray())
            }
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, allowMultiple)
            addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION,
            )
        }

        if (!launchForResultSafely(intent, REQ_PICK_DOCUMENTS)) {
            pendingPickDocumentsResult = null
            result.success(emptyList<Map<String, Any>>())
        }
    }

    override fun launchSaveDestinationPicker(
        suggestedFilename: String,
        mimeType: String,
        isDirectoryTree: Boolean,
        result: MethodChannel.Result,
    ) {
        pendingSaveDestinationResult?.success(null)
        pendingSaveDestinationResult = result

        val intent = if (isDirectoryTree) {
            Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                addFlags(
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or
                        Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                        Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION,
                )
            }
        } else {
            val safeTitle = sanitizeSaveTitle(suggestedFilename)
            Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = mimeType.ifBlank { "application/pdf" }
                putExtra(Intent.EXTRA_TITLE, safeTitle)
            }
        }

        if (!launchForResultSafely(intent, REQ_PICK_SAVE_DESTINATION)) {
            pendingSaveDestinationResult = null
            result.success(null)
        }
    }

    override fun startActivitySafely(intent: Intent): Boolean {
        return try {
            startActivity(intent)
            true
        } catch (_: ActivityNotFoundException) {
            false
        } catch (_: SecurityException) {
            false
        }
    }

    override fun setSecureScreenEnabled(enabled: Boolean) {
        runOnUiThread {
            if (enabled) {
                val prev = secureScreenCount
                secureScreenCount = prev + 1
                if (prev == 0) {
                    window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                }
            } else if (secureScreenCount > 0) {
                secureScreenCount -= 1
                if (secureScreenCount == 0) {
                    window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                }
            }
        }
    }

    override fun requestPostNotificationsIfNeeded() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED) {
            return
        }
        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQ_POST_NOTIFICATIONS)
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        when (requestCode) {
            REQ_PICK_DOCUMENTS -> {
                val callback = pendingPickDocumentsResult
                pendingPickDocumentsResult = null
                if (callback != null) {
                    handleDocumentPickerResult(resultCode, data, callback)
                }
            }

            REQ_PICK_SAVE_DESTINATION -> {
                val callback = pendingSaveDestinationResult
                pendingSaveDestinationResult = null
                if (callback != null) {
                    handleSaveDestinationResult(resultCode, data, callback)
                }
            }

            else -> super.onActivityResult(requestCode, resultCode, data)
        }
    }

    private fun handleDocumentPickerResult(
        resultCode: Int,
        data: Intent?,
        callback: MethodChannel.Result,
    ) {
        if (resultCode != RESULT_OK || data == null) {
            callback.success(emptyList<Map<String, Any>>())
            return
        }
        val bridge = hostBridge
        if (bridge == null) {
            callback.success(emptyList<Map<String, Any>>())
            return
        }

        val uris = ArrayList<Uri>()
        val clip = data.clipData
        if (clip != null && clip.itemCount > 0) {
            for (i in 0 until clip.itemCount) {
                clip.getItemAt(i)?.uri?.let { uris.add(it) }
            }
        } else {
            data.data?.let { uris.add(it) }
        }

        if (uris.isEmpty()) {
            callback.success(emptyList<Map<String, Any>>())
            return
        }

        activityScope.launch {
            val results = try {
                uris.mapNotNull { uri -> bridge.buildPickedInputReference(uri) }
            } catch (_: Throwable) {
                emptyList()
            }
            withContext(Dispatchers.Main) {
                callback.success(results)
            }
        }
    }

    private fun handleSaveDestinationResult(
        resultCode: Int,
        data: Intent?,
        callback: MethodChannel.Result,
    ) {
        if (resultCode != RESULT_OK || data == null) {
            callback.success(null)
            return
        }
        val uri = data.data
        val bridge = hostBridge
        if (uri == null || bridge == null || !bridge.isValidIncomingSafUri(uri)) {
            callback.success(null)
            return
        }
        activityScope.launch {
            try {
                val takeFlags = Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                contentResolver.takePersistableUriPermission(uri, takeFlags)
            } catch (_: SecurityException) {
                // Single-document providers may grant one-shot write access without persistable grants.
            }
            withContext(Dispatchers.Main) {
                callback.success(uri.toString())
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun launchForResultSafely(intent: Intent, requestCode: Int): Boolean {
        return try {
            startActivityForResult(intent, requestCode)
            true
        } catch (_: ActivityNotFoundException) {
            false
        }
    }

    private fun runColdStartRetentionCleanup() {
        val repository = JobQueueRepository.getInstance(applicationContext)
        val tempManager = TemporaryFileManager(applicationContext)
        val protectedIds = repository.protectedStagingJobIds()
        tempManager.runCleanup(
            protectedJobIds = protectedIds,
            purgeSessionEndOutputs = true,
        )
        ShareProvider(applicationContext, tempManager).cleanupShareTmp()
        if (protectedIds.isEmpty()) {
            File(filesDir, "ephemeral_work").deleteRecursively()
        }
        File(cacheDir, PlatformHostBridge.SESSIONS_DIR).deleteRecursively()
        File(cacheDir, PlatformHostBridge.INSPECT_TMP_DIR).deleteRecursively()
        File(cacheDir, PlatformHostBridge.PICKED_CACHE_DIR).deleteRecursively()
        File(cacheDir, PdfiumIsolatedClient.THUMBS_DIR_NAME).deleteRecursively()
    }

    private fun sanitizeSaveTitle(raw: String): String {
        val dot = raw.lastIndexOf('.')
        return if (dot in 1 until raw.length - 1) {
            val stem = StorageProvider.sanitizeSegment(raw.substring(0, dot), fallback = "output")
            val ext = StorageProvider.sanitizeSegment(raw.substring(dot + 1), fallback = "pdf")
            "$stem.$ext"
        } else {
            StorageProvider.sanitizeSegment(raw, fallback = "output.pdf")
        }
    }

    companion object {
        private const val REQ_PICK_DOCUMENTS = 4101
        private const val REQ_PICK_SAVE_DESTINATION = 4102
        private const val REQ_POST_NOTIFICATIONS = 4103
        private val coldStartCleanupStarted = AtomicBoolean(false)
    }
}
