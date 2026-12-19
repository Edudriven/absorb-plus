package com.aksgon.myabsorb

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.IBinder
import android.util.Log
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Flutter ↔ Android bridge for the torrent engine.
 *
 * MethodChannel : "com.aksgon.myabsorb/torrents"
 * EventChannel  : "com.aksgon.myabsorb/torrent_events"
 *
 * The bridge forwards all method calls to [TorrentForegroundService] over a
 * bound service connection so the actual libtorrent4j session always lives
 * inside the foreground service, never in the UI process.
 */
class TorrentBridge(private val context: Context) {

    companion object {
        private const val TAG = "TorrentBridge"
        const val METHOD_CHANNEL = "com.aksgon.myabsorb/torrents"
        const val EVENT_CHANNEL  = "com.aksgon.myabsorb/torrent_events"
    }

    private var methodChannel: MethodChannel? = null
    private var eventChannel: EventChannel? = null
    private var eventSink: EventChannel.EventSink? = null

    // Bound service reference — null until the service connects.
    private var torrentService: TorrentForegroundService.LocalBinder? = null

    // Calls that arrived before the service was bound are queued here and
    // replayed once the connection is established.
    private data class PendingCall(
        val call: MethodCall,
        val result: MethodChannel.Result
    )
    private val pendingCalls = mutableListOf<PendingCall>()

    private val serviceConnection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName, service: IBinder) {
            Log.d(TAG, "TorrentForegroundService bound")
            torrentService = service as TorrentForegroundService.LocalBinder
            torrentService?.setEventSinkProvider { eventSink }
            // Replay any method calls that arrived before we were bound.
            val queued = pendingCalls.toList()
            pendingCalls.clear()
            for (pending in queued) {
                dispatch(pending.call, pending.result)
            }
        }

        override fun onServiceDisconnected(name: ComponentName) {
            Log.w(TAG, "TorrentForegroundService disconnected")
            torrentService = null
        }
    }

    // -------------------------------------------------------------------------
    // Lifecycle
    // -------------------------------------------------------------------------

    fun register(messenger: BinaryMessenger) {
        methodChannel = MethodChannel(messenger, METHOD_CHANNEL).also { ch ->
            ch.setMethodCallHandler { call, result -> handleMethodCall(call, result) }
        }

        eventChannel = EventChannel(messenger, EVENT_CHANNEL).also { ch ->
            ch.setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, sink: EventChannel.EventSink) {
                    Log.d(TAG, "EventChannel listener attached")
                    eventSink = sink
                    torrentService?.setEventSinkProvider { eventSink }
                }
                override fun onCancel(arguments: Any?) {
                    Log.d(TAG, "EventChannel listener detached")
                    eventSink = null
                }
            })
        }

        // Start-and-bind so the service survives activity restarts.
        val intent = Intent(context, TorrentForegroundService::class.java)
        context.startService(intent)
        context.bindService(intent, serviceConnection, Context.BIND_AUTO_CREATE)
    }

    fun unregister() {
        try { context.unbindService(serviceConnection) } catch (_: IllegalArgumentException) {}
        methodChannel?.setMethodCallHandler(null)
        eventChannel?.setStreamHandler(null)
        methodChannel = null
        eventChannel = null
        eventSink = null
        torrentService = null
    }

    // -------------------------------------------------------------------------
    // Method dispatch
    // -------------------------------------------------------------------------

    private fun handleMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val svc = torrentService
        if (svc == null) {
            // Service not yet bound — queue the call.
            Log.d(TAG, "Service not bound yet, queuing ${call.method}")
            pendingCalls.add(PendingCall(call, result))
            return
        }
        dispatch(call, result)
    }

    private fun dispatch(call: MethodCall, result: MethodChannel.Result) {
        val svc = torrentService ?: run {
            result.error("SERVICE_UNAVAILABLE", "TorrentForegroundService is not bound", null)
            return
        }
        try {
            when (call.method) {
                "probeMagnet" -> {
                    val magnet     = call.argument<String>("magnetUri")
                        ?: return result.error("ARGS", "magnetUri required", null)
                    val timeoutMs  = call.argument<Int>("timeoutMs") ?: 30_000
                    svc.getService().probeMagnet(magnet, timeoutMs, result)
                }
                "startTorrent" -> {
                    val id         = call.argument<String>("id")
                        ?: return result.error("ARGS", "id required", null)
                    val title      = call.argument<String>("title") ?: ""
                    val source     = call.argument<String>("magnetOrPath")
                        ?: return result.error("ARGS", "magnetOrPath required", null)
                    val stagingDir = call.argument<String>("stagingDir")
                        ?: return result.error("ARGS", "stagingDir required", null)
                    val allowedExt = call.argument<List<String>>("allowedExtensions") ?: emptyList()
                    val selected   = call.argument<List<Int>>("selectedFileIndices")
                    ContextCompat.startForegroundService(
                        context,
                        Intent(context, TorrentForegroundService::class.java)
                    )
                    svc.getService().startTorrent(id, title, source, stagingDir, allowedExt, selected, result)
                }
                "pauseTorrent" -> {
                    val id = call.argument<String>("id")
                        ?: return result.error("ARGS", "id required", null)
                    svc.getService().pauseTorrent(id, result)
                }
                "resumeTorrent" -> {
                    val id = call.argument<String>("id")
                        ?: return result.error("ARGS", "id required", null)
                    svc.getService().resumeTorrent(id, result)
                }
                "cancelTorrent" -> {
                    val id          = call.argument<String>("id")
                        ?: return result.error("ARGS", "id required", null)
                    val deleteFiles = call.argument<Boolean>("deleteFiles") ?: true
                    svc.getService().cancelTorrent(id, deleteFiles, result)
                }
                "getStatus" -> {
                    val id = call.argument<String>("id")
                        ?: return result.error("ARGS", "id required", null)
                    svc.getService().getStatus(id, result)
                }
                "listTorrents" -> {
                    svc.getService().listTorrents(result)
                }
                "setInfinitePeerSearch" -> {
                    val enabled = call.argument<Boolean>("enabled") ?: true
                    svc.getService().setInfinitePeerSearch(enabled, result)
                }
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            Log.e(TAG, "dispatch failed for ${call.method}", e)
            result.error("INTERNAL", e.message, null)
        }
    }

    // -------------------------------------------------------------------------
    // Intent helpers — called from MainActivity
    // -------------------------------------------------------------------------

    /**
     * Returns the magnet URI from a magnet: intent, or null if not applicable.
     */
    fun extractMagnetFromIntent(intent: Intent?): String? {
        if (intent == null) return null
        val uri = intent.data ?: return null
        return if (uri.scheme?.lowercase() == "magnet") uri.toString() else null
    }

    /**
     * Returns the absolute path to a .torrent file from a file/content intent,
     * or null if not applicable.  The file is copied to internal storage so the
     * service can read it after the calling activity is gone.
     */
    fun extractTorrentFileFromIntent(intent: Intent?): String? {
        if (intent == null || intent.action != Intent.ACTION_VIEW) return null
        val uri = intent.data ?: return null
        val scheme = uri.scheme?.lowercase()
        if (scheme != "content" && scheme != "file") return null

        val mime = (intent.type ?: context.contentResolver.getType(uri))?.lowercase() ?: ""
        val segmentName = uri.lastPathSegment ?: ""
        var displayName = ""
        if (scheme == "content" &&
            mime != "application/x-bittorrent" &&
            !segmentName.lowercase().endsWith(".torrent")
        ) {
            try {
                context.contentResolver.query(
                    uri,
                    arrayOf(android.provider.OpenableColumns.DISPLAY_NAME),
                    null,
                    null,
                    null,
                )?.use { cursor ->
                    if (cursor.moveToFirst()) {
                        val idx = cursor.getColumnIndex(android.provider.OpenableColumns.DISPLAY_NAME)
                        if (idx >= 0) displayName = cursor.getString(idx) ?: ""
                    }
                }
            } catch (_: Exception) {}
        }

        val isTorrent = mime == "application/x-bittorrent" ||
            segmentName.lowercase().endsWith(".torrent") ||
            displayName.lowercase().endsWith(".torrent")
        if (!isTorrent) return null

        return try {
            val dir = java.io.File(context.filesDir, "torrent_files")
            if (!dir.exists()) dir.mkdirs()
            val out = java.io.File(dir, "imported_${System.currentTimeMillis()}.torrent")
            context.contentResolver.openInputStream(uri)?.use { input ->
                out.outputStream().use { input.copyTo(it) }
            }
            if (!out.exists() || out.length() == 0L) return null
            out.absolutePath
        } catch (e: Exception) {
            Log.w(TAG, "Could not copy .torrent file: ${e.message}")
            null
        }
    }
}
