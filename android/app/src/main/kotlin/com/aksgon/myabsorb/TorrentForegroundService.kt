package com.aksgon.myabsorb

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.Binder
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.Log
import androidx.core.app.NotificationCompat
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import org.libtorrent4j.AddTorrentParams
import org.libtorrent4j.Priority
import org.libtorrent4j.SessionHandle
import org.libtorrent4j.SessionManager
import org.libtorrent4j.SessionParams
import org.libtorrent4j.SettingsPack
import org.libtorrent4j.Sha1Hash
import org.libtorrent4j.TorrentFlags
import org.libtorrent4j.TorrentHandle
import org.libtorrent4j.TorrentInfo
import org.libtorrent4j.AlertListener
import org.libtorrent4j.alerts.AddTorrentAlert
import org.libtorrent4j.alerts.Alert
import org.libtorrent4j.alerts.AlertType
import org.libtorrent4j.alerts.MetadataReceivedAlert
import org.libtorrent4j.alerts.TorrentFinishedAlert
import org.libtorrent4j.alerts.TorrentErrorAlert
import org.libtorrent4j.alerts.StateChangedAlert
import org.libtorrent4j.swig.settings_pack
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors

/**
 * Foreground service that owns the libtorrent4j [SessionManager].
 *
 * The service is bound by [TorrentBridge] and runs for as long as there are
 * active torrents; it stops itself when the last torrent is removed.
 *
 * **Seeding is permanently disabled**: the moment a torrent reaches 100 % the
 * [TorrentFinishedAlert] handler pauses it, removes it from the session, and
 * emits a "completed" event.
 */
class TorrentForegroundService : Service() {

    companion object {
        private const val TAG = "TorrentFgSvc"
        private const val NOTIFICATION_ID   = 9900
        private const val CHANNEL_ID        = "torrent_downloads"
        private const val PROGRESS_INTERVAL = 2_000L  // ms between progress ticks
        private const val ACTION_PAUSE_ONE   = "com.aksgon.myabsorb.TORRENT_PAUSE_ONE"
        private const val ACTION_RESUME_ONE  = "com.aksgon.myabsorb.TORRENT_RESUME_ONE"
        private const val ACTION_DISMISS_ONE = "com.aksgon.myabsorb.TORRENT_DISMISS_ONE"
        private const val EXTRA_TORRENT_ID   = "torrent_id"
        private const val ZERO_PEER_TIMEOUT_MS = 60_000L

        // Extensions allowed to download by default.
        val DEFAULT_AUDIO_EXTENSIONS  = setOf("mp3", "m4a", "m4b", "opus", "aac", "flac", "ogg")
        val DEFAULT_EBOOK_EXTENSIONS  = setOf("epub", "pdf", "kepub")
        val DEFAULT_COVER_EXTENSIONS  = setOf("jpg", "jpeg", "png", "webp")
        val DEFAULT_ALLOWED_EXTENSIONS: Set<String> =
            DEFAULT_AUDIO_EXTENSIONS + DEFAULT_EBOOK_EXTENSIONS + DEFAULT_COVER_EXTENSIONS
    }

    // -------------------------------------------------------------------------
    // Binder
    // -------------------------------------------------------------------------

    inner class LocalBinder : Binder() {
        fun getService(): TorrentForegroundService = this@TorrentForegroundService
        fun setEventSinkProvider(provider: () -> EventChannel.EventSink?) {
            this@TorrentForegroundService.sinkProvider = provider
        }
    }

    private val binder = LocalBinder()

    override fun onBind(intent: Intent): IBinder = binder

    // -------------------------------------------------------------------------
    // State
    // -------------------------------------------------------------------------

    /** Provides the current [EventChannel.EventSink], if any listener is attached. */
    var sinkProvider: (() -> EventChannel.EventSink?) = { null }

    private val mainHandler   = Handler(Looper.getMainLooper())
    private val workerThread  = Executors.newSingleThreadExecutor { r ->
        Thread(r, "libtorrent-worker").also { it.isDaemon = true }
    }

    private val session = SessionManager()
    private val sessionLock = Any()
    @Volatile
    private var sessionStarted = false

    // id → TorrentEntry
    private val torrents = ConcurrentHashMap<String, TorrentEntry>()

    // Paused notifications explicitly swiped away by the user — never re-posted
    // until resumed.
    private val dismissedNotifs = ConcurrentHashMap.newKeySet<String>()

    @Volatile
    private var infinitePeerSearch: Boolean = true

    private fun notifIdFor(id: String): Int =
        NOTIFICATION_ID + 1 + (id.hashCode() and 0x7FFF)

    private data class TorrentEntry(
        val id: String,
        var title: String,
        val stagingDir: File,
        val allowedExtensions: Set<String>,
        val selectedFileIndices: List<Int>?,
        var handle: TorrentHandle?,
        var infoHash: String = "",
        var state: String = "queued",   // queued | downloading | paused | completed | error
        var errorMessage: String? = null,
        var lastProgress: Double = 0.0,
        var lastDownloadRate: Int = 0,
        var zeroPeersSinceMs: Long = 0L,
        var isSilent: Boolean = false,
        var hasMetadata: Boolean = false
    )

    private var progressTickRunnable: Runnable? = null

    // -------------------------------------------------------------------------
    // Service lifecycle
    // -------------------------------------------------------------------------

    override fun onCreate() {
        super.onCreate()
        createNotificationChannel()
        scheduleProgressTicks()
        Log.i(TAG, "TorrentForegroundService created (session will start on demand)")
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val id = intent?.getStringExtra(EXTRA_TORRENT_ID)
        when (intent?.action) {
            ACTION_PAUSE_ONE   -> if (id != null) pauseOneFromNotification(id)
            ACTION_RESUME_ONE  -> if (id != null) resumeOneFromNotification(id)
            ACTION_DISMISS_ONE -> if (id != null) {
                dismissedNotifs.add(id)
                val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                nm.cancel(notifIdFor(id))
            }
        }
        return START_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        val hasActive = torrents.values.any {
            it.state == "downloading" || it.state == "queued" || it.state == "paused"
        }
        if (hasActive) {
            Log.i(TAG, "App task removed — keeping active torrent downloads alive")
            updateNotification()
        } else {
            stopSelf()
        }
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        Log.i(TAG, "TorrentForegroundService destroyed")
        stopProgressTicks()
        workerThread.submit {
            if (sessionStarted) {
                try { session.stop() } catch (e: Exception) { Log.e(TAG, "Session stop error", e) }
            }
        }
        workerThread.shutdown()
        super.onDestroy()
    }

    // -------------------------------------------------------------------------
    // Session setup (lazy — only starts when probing or downloading)
    // -------------------------------------------------------------------------

    private fun ensureSessionStarted() {
        if (sessionStarted) return
        synchronized(sessionLock) {
            if (sessionStarted) return
            try {
                val sp = SettingsPack()
                // Unlimited upload during download so protocol/metadata/request
                // packets aren't choked; seeding is disabled via seed_time_limit=0,
                // active_seeds=0, and immediate removal on TorrentFinishedAlert.
                sp.setInteger(settings_pack.int_types.upload_rate_limit.swigValue(), 0)
                sp.setInteger(settings_pack.int_types.seed_time_limit.swigValue(), 0)
                sp.setInteger(settings_pack.int_types.active_seeds.swigValue(), 0)
                // Allow reasonable download parallelism.
                sp.setInteger(settings_pack.int_types.active_downloads.swigValue(), 3)
                sp.setInteger(settings_pack.int_types.active_limit.swigValue(), 5)
                // DHT enabled; disable UPnP/NAT-PMP/LSD to avoid background
                // gateway XML/route-enum native heap churn on mobile networks.
                sp.setBoolean(settings_pack.bool_types.enable_dht.swigValue(), true)
                sp.setBoolean(settings_pack.bool_types.enable_lsd.swigValue(), false)
                sp.setBoolean(settings_pack.bool_types.enable_upnp.swigValue(), false)
                sp.setBoolean(settings_pack.bool_types.enable_natpmp.swigValue(), false)
                session.start(SessionParams(sp))
                session.addListener(sessionListener)
                sessionStarted = true
                Log.i(TAG, "libtorrent4j session started")
            } catch (e: Exception) {
                Log.e(TAG, "Session start failed", e)
            }
        }
    }

    // Remove a torrent (optionally deleting its files) via SessionManager.
    private fun removeTorrent(handle: TorrentHandle, deleteFiles: Boolean) {
        try {
            if (!handle.isValid) return
            if (deleteFiles) {
                session.remove(handle, SessionHandle.DELETE_FILES)
            } else {
                session.remove(handle)
            }
        } catch (e: Exception) {
            Log.w(TAG, "removeTorrent error: ${e.message}")
        }
    }

    // -------------------------------------------------------------------------
    // Alert listener
    // -------------------------------------------------------------------------

    private val sessionListener = object : AlertListener {
        // Subscribe only to the 5 alert types we actually handle rather than
        // wrapping thousands of stats/DHT/peer alerts in SWIG C++ objects.
        override fun types(): IntArray = intArrayOf(
            AlertType.ADD_TORRENT.swig(),
            AlertType.METADATA_RECEIVED.swig(),
            AlertType.TORRENT_FINISHED.swig(),
            AlertType.TORRENT_ERROR.swig(),
            AlertType.STATE_CHANGED.swig()
        )

        override fun alert(alert: Alert<*>) {
            when (alert.type()) {

                // ---- Torrent added (async magnet add) ----------------------
                AlertType.ADD_TORRENT -> {
                    val a = alert as AddTorrentAlert
                    val infoHash = a.handle().infoHash().toString().lowercase()
                    val entry = torrents.values.find { it.infoHash.equals(infoHash, ignoreCase = true) }
                        ?: return
                    workerThread.submit {
                        val th = entry.handle ?: session.find(Sha1Hash.parseHex(infoHash))
                        if (th != null && th.isValid) {
                            entry.handle = th
                            if (entry.state == "paused") {
                                pauseHandle(th)
                            }
                        }
                    }
                }

                // ---- Metadata received (regular download) -------------------
                AlertType.METADATA_RECEIVED -> {
                    val a = alert as MetadataReceivedAlert
                    val infoHash = a.handle().infoHash().toString().lowercase()
                    val entry = torrents.values.find { it.infoHash.equals(infoHash, ignoreCase = true) }
                        ?: return
                    workerThread.submit {
                        val th = entry.handle ?: session.find(Sha1Hash.parseHex(infoHash))
                        if (th == null || !th.isValid) return@submit
                        entry.handle = th
                        entry.hasMetadata = true
                        val info = th.torrentFile() ?: return@submit
                        val metaName = try { info.name() } catch (_: Exception) { "" }
                        if (metaName.isNotEmpty() &&
                            (entry.title.isEmpty() || entry.title == "Untitled")) {
                            entry.title = metaName
                        }
                        if (metaName.isNotEmpty()) {
                            emitEvent(mapOf(
                                "type" to "metadata",
                                "id" to entry.id,
                                "title" to metaName
                            ))
                        }
                        applyFilePriorities(th, info, entry)
                        if (entry.state != "paused") {
                            resumeHandle(th)
                            entry.state = "downloading"
                            emitEvent(mapOf("type" to "state", "id" to entry.id, "state" to "downloading"))
                        }
                        updateNotification()
                    }
                }

                // ---- Torrent finished ----------------------------------------
                AlertType.TORRENT_FINISHED -> {
                    val a = alert as TorrentFinishedAlert
                    val infoHash = a.handle().infoHash().toString()
                    val entry = torrents.values.find { it.infoHash.equals(infoHash, ignoreCase = true) } ?: return
                    completeEntry(entry)
                }

                // ---- Torrent error ------------------------------------------
                AlertType.TORRENT_ERROR -> {
                    val a = alert as TorrentErrorAlert
                    val infoHash = a.handle().infoHash().toString()
                    val entry = torrents.values.find { it.infoHash.equals(infoHash, ignoreCase = true) } ?: return
                    val msg = a.error()?.getMessage() ?: "unknown error"
                    Log.e(TAG, "Torrent error for ${entry.id}: $msg")
                    entry.state = "error"
                    entry.errorMessage = msg
                    emitEvent(mapOf("type" to "error", "id" to entry.id, "error" to msg))
                }

                // ---- State changed ------------------------------------------
                AlertType.STATE_CHANGED -> {
                    val a = alert as StateChangedAlert
                    val infoHash = a.handle().infoHash().toString()
                    val entry = torrents.values.find { it.infoHash.equals(infoHash, ignoreCase = true) } ?: return
                    if (entry.state != "completed" && entry.state != "error") {
                        emitEvent(mapOf(
                            "type"  to "state",
                            "id"    to entry.id,
                            "state" to entry.state
                        ))
                    }
                }

                else -> { /* ignore */ }
            }
        }
    }

    // -------------------------------------------------------------------------
    // Public API (called from TorrentBridge on the main thread)
    // -------------------------------------------------------------------------

    /**
     * Fetch torrent metadata without downloading any file data.
     * All files are Priority.IGNORE during the probe so only the metadata
     * pieces are retrieved from peers/DHT.
     */
    fun probeMagnet(magnetUri: String, timeoutMs: Int, result: MethodChannel.Result) {
        workerThread.submit {
            val tempDir = File(cacheDir, "probe_${System.currentTimeMillis()}")
            try {
                val info: TorrentInfo = if (magnetUri.startsWith("magnet:", ignoreCase = true)) {
                    ensureSessionStarted()
                    tempDir.mkdirs()
                    val timeoutSec = (timeoutMs / 1000).coerceIn(5, 45)
                    val data = session.fetchMagnet(magnetUri, timeoutSec, tempDir)
                    if (data == null || data.isEmpty()) {
                        mainHandler.post {
                            result.error("PROBE_TIMEOUT", "Could not fetch torrent metadata", null)
                        }
                        return@submit
                    }
                    TorrentInfo.bdecode(data)
                } else {
                    val file = File(magnetUri)
                    if (!file.exists()) {
                        mainHandler.post {
                            result.error("PROBE_ERROR", "Torrent file not found", null)
                        }
                        return@submit
                    }
                    TorrentInfo(file)
                }
                val files = buildFileList(info)
                val infoHash = try { info.infoHash().toString().lowercase() } catch (_: Exception) { "" }
                val trackers = try {
                    info.trackers().mapNotNull { it.url()?.takeIf { u -> u.isNotBlank() } }
                } catch (_: Exception) {
                    emptyList<String>()
                }
                val payload: Map<String, Any?> = mapOf(
                    "name"                  to (try { info.name() } catch (_: Exception) { "" }),
                    "infoHash"              to infoHash,
                    "trackers"              to trackers,
                    "files"                 to files,
                    "numSeeds"              to 1,
                    "numPeers"              to 1,
                    "distributedFullCopies" to 1,
                    "distributedFraction"   to 1.0
                )
                mainHandler.post { result.success(payload) }
            } catch (e: Exception) {
                Log.e(TAG, "probeMagnet failed", e)
                mainHandler.post { result.error("PROBE_ERROR", e.message, null) }
            } finally {
                try { tempDir.deleteRecursively() } catch (_: Exception) {}
            }
        }
    }

    private fun extractInfoHashFromMagnet(magnetUri: String): String {
        val m = Regex("xt=urn:btih:([a-fA-F0-9]{40})").find(magnetUri)
        if (m != null) return m.groupValues[1].lowercase()
        return try {
            AddTorrentParams.parseMagnetUri(magnetUri).getInfoHashes().getV1().toHex().lowercase()
        } catch (_: Exception) {
            ""
        }
    }

    /**
     * Start downloading a torrent, restricted to [allowedExtensions] (or
     * [selectedFileIndices] when provided).  All other files are Priority.IGNORE.
     */
    fun startTorrent(
        id: String,
        title: String,
        magnetOrPath: String,
        stagingDir: String,
        allowedExtensions: List<String>,
        selectedFileIndices: List<Int>?,
        result: MethodChannel.Result
    ) {
        if (torrents.containsKey(id)) {
            result.error("DUPLICATE_ID", "Torrent $id already exists", null)
            return
        }
        val saveDir = File(stagingDir).also { it.mkdirs() }
        // .nomedia keeps the staging folder invisible to MediaStore.
        File(saveDir, ".nomedia").createNewFile()

        val exts = if (allowedExtensions.isEmpty()) DEFAULT_ALLOWED_EXTENSIONS
                   else allowedExtensions.map { it.lowercase().trimStart('.') }.toSet()

        val entry = TorrentEntry(
            id = id,
            title = title,
            stagingDir = saveDir,
            allowedExtensions = exts,
            selectedFileIndices = selectedFileIndices,
            handle = null
        )
        torrents[id] = entry
        updateNotification(promoteForeground = true)

        workerThread.submit {
            ensureSessionStarted()
            try {
                if (magnetOrPath.startsWith("magnet:")) {
                    entry.infoHash = extractInfoHashFromMagnet(magnetOrPath)
                    session.download(magnetOrPath, saveDir, TorrentFlags.AUTO_MANAGED)
                    if (entry.infoHash.isNotEmpty()) {
                        entry.handle = session.find(Sha1Hash.parseHex(entry.infoHash))
                    }
                    entry.state = "queued"
                } else {
                    val ti = TorrentInfo(File(magnetOrPath))
                    entry.infoHash = ti.infoHash().toString().lowercase()
                    val numFiles = ti.numFiles()
                    val priorities = Array(numFiles) { Priority.IGNORE }
                    for (i in 0 until numFiles) {
                        val path = ti.files().filePath(i).lowercase()
                        val ext = path.substringAfterLast('.', "")
                        val wanted = when {
                            selectedFileIndices != null -> i in selectedFileIndices
                            else -> ext in exts
                        }
                        if (wanted) priorities[i] = Priority.DEFAULT
                    }
                    session.download(ti, saveDir, null, priorities, null, TorrentFlags.AUTO_MANAGED)
                    entry.handle = session.find(ti.infoHash())
                    entry.hasMetadata = true
                    entry.state = "downloading"
                }

                mainHandler.post {
                    result.success(mapOf("id" to id, "state" to entry.state))
                }
                emitEvent(mapOf("type" to "state", "id" to id, "state" to entry.state))
                updateNotification()
            } catch (e: Exception) {
                Log.e(TAG, "startTorrent failed for $id", e)
                torrents.remove(id)
                mainHandler.post { result.error("START_FAILED", e.message, null) }
            }
        }
    }

    private fun resolveHandle(entry: TorrentEntry): TorrentHandle? {
        val current = entry.handle
        if (current != null && current.isValid) return current
        if (entry.infoHash.isEmpty()) return null
        return try {
            session.find(Sha1Hash.parseHex(entry.infoHash))?.also { entry.handle = it }
        } catch (_: Exception) {
            null
        }
    }

    private fun pauseHandle(h: TorrentHandle?) {
        if (h == null || !h.isValid) return
        try {
            // Clear AUTO_MANAGED so libtorrent's queue manager never auto-resumes a paused torrent.
            h.unsetFlags(TorrentFlags.AUTO_MANAGED)
            h.pause()
        } catch (_: Exception) {}
    }

    private fun resumeHandle(h: TorrentHandle?) {
        if (h == null || !h.isValid) return
        try {
            h.setFlags(TorrentFlags.AUTO_MANAGED)
            h.resume()
        } catch (_: Exception) {}
    }

    private fun completeEntry(entry: TorrentEntry) {
        if (entry.state == "completed") return
        Log.i(TAG, "Torrent finished — removing (no seeding): ${entry.id}")
        entry.state = "completed"
        entry.lastProgress = 1.0
        workerThread.submit {
            val th = resolveHandle(entry)
            if (th != null && th.isValid) {
                pauseHandle(th)
                removeTorrent(th, false)  // keep files in stagingDir
            }
        }
        dismissedNotifs.remove(entry.id)
        emitEvent(mapOf(
            "type"       to "completed",
            "id"         to entry.id,
            "stagingDir" to entry.stagingDir.absolutePath
        ))
        mainHandler.post {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.cancel(notifIdFor(entry.id))
        }
        updateNotification()
        stopSelfIfIdle()
    }

    fun pauseTorrent(id: String, result: MethodChannel.Result) {
        val entry = torrents[id] ?: return result.error("NOT_FOUND", "No torrent $id", null)
        workerThread.submit {
            try {
                pauseHandle(resolveHandle(entry))
                entry.state = "paused"
                dismissedNotifs.remove(id)
                emitEvent(mapOf("type" to "state", "id" to id, "state" to "paused"))
                mainHandler.post { result.success(true) }
                updateNotification()
            } catch (e: Exception) {
                mainHandler.post { result.error("PAUSE_FAILED", e.message, null) }
            }
        }
    }

    fun resumeTorrent(id: String, result: MethodChannel.Result) {
        val entry = torrents[id] ?: return result.error("NOT_FOUND", "No torrent $id", null)
        workerThread.submit {
            try {
                val h = resolveHandle(entry)
                resumeHandle(h)
                val hasMeta = entry.hasMetadata || (h?.let { it.isValid && it.status().totalWanted() > 0 } == true)
                if (hasMeta) entry.hasMetadata = true
                entry.state = if (hasMeta) "downloading" else "queued"
                entry.errorMessage = null
                entry.zeroPeersSinceMs = 0L
                entry.isSilent = false
                dismissedNotifs.remove(id)
                emitEvent(mapOf("type" to "state", "id" to id, "state" to entry.state))
                mainHandler.post { result.success(true) }
                updateNotification(promoteForeground = true)
            } catch (e: Exception) {
                mainHandler.post { result.error("RESUME_FAILED", e.message, null) }
            }
        }
    }

    fun cancelTorrent(id: String, deleteFiles: Boolean, result: MethodChannel.Result) {
        val entry = torrents.remove(id) ?: return result.error("NOT_FOUND", "No torrent $id", null)
        dismissedNotifs.remove(id)
        mainHandler.post {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.cancel(notifIdFor(id))
        }
        workerThread.submit {
            try {
                entry.handle?.let { h -> removeTorrent(h, deleteFiles) }
                if (deleteFiles) {
                    try { entry.stagingDir.deleteRecursively() } catch (_: Exception) {}
                }
                emitEvent(mapOf("type" to "cancelled", "id" to id))
                mainHandler.post { result.success(true) }
                stopSelfIfIdle()
                updateNotification()
            } catch (e: Exception) {
                mainHandler.post { result.error("CANCEL_FAILED", e.message, null) }
            }
        }
    }

    fun getStatus(id: String, result: MethodChannel.Result) {
        val entry = torrents[id] ?: return result.error("NOT_FOUND", "No torrent $id", null)
        workerThread.submit {
            try {
                val snapshot = buildStatusSnapshot(entry)
                mainHandler.post { result.success(snapshot) }
            } catch (e: Exception) {
                mainHandler.post { result.error("STATUS_FAILED", e.message, null) }
            }
        }
    }

    fun setInfinitePeerSearch(enabled: Boolean, result: MethodChannel.Result) {
        infinitePeerSearch = enabled
        mainHandler.post { result.success(true) }
    }

    fun listTorrents(result: MethodChannel.Result) {
        workerThread.submit {
            try {
                val list = torrents.values.map { buildStatusSnapshot(it) }
                mainHandler.post { result.success(list) }
            } catch (e: Exception) {
                mainHandler.post { result.error("LIST_FAILED", e.message, null) }
            }
        }
    }

    // -------------------------------------------------------------------------
    // Internal helpers
    // -------------------------------------------------------------------------

    private fun applyFilePriorities(handle: TorrentHandle, info: TorrentInfo, entry: TorrentEntry) {
        applyFilePrioritiesWithConfig(handle, info, entry.selectedFileIndices, entry.allowedExtensions)
    }

    private fun applyFilePrioritiesWithConfig(
        handle: TorrentHandle,
        info: TorrentInfo,
        selectedIndices: List<Int>?,
        allowedExt: Set<String>
    ) {
        val numFiles = info.numFiles()
        val priorities = Array(numFiles) { Priority.IGNORE }
        for (i in 0 until numFiles) {
            val path = info.files().filePath(i).lowercase()
            val ext  = path.substringAfterLast('.', "")
            val wanted = when {
                selectedIndices != null -> i in selectedIndices
                else -> ext in allowedExt
            }
            if (wanted) priorities[i] = Priority.DEFAULT
        }
        handle.prioritizeFiles(priorities)
        Log.d(TAG, "File priorities: ${priorities.count { it != Priority.IGNORE }} / $numFiles active")
    }

    private fun buildFileList(info: TorrentInfo): List<Map<String, Any>> {
        return (0 until info.numFiles()).map { i ->
            mapOf(
                "index" to i,
                "path"  to info.files().filePath(i),
                "size"  to info.files().fileSize(i)
            )
        }
    }

    private fun buildStatusSnapshot(entry: TorrentEntry): Map<String, Any?> {
        val handle = entry.handle
        return if (handle != null && handle.isValid) {
            val ts = handle.status(true)
            val totalWanted = ts.totalWanted()
            val totalWantedDone = ts.totalWantedDone()
            val hasMeta = (entry.hasMetadata || totalWanted > 0) && totalWanted > 0
            val pct = if (hasMeta && totalWantedDone > 0)
                (totalWantedDone.toDouble() / totalWanted.toDouble()).coerceIn(0.0, 1.0)
            else 0.0
            mapOf(
                "id"           to entry.id,
                "state"        to entry.state,
                "progress"     to pct,
                "downloadRate" to ts.downloadRate(),
                "uploadRate"   to ts.uploadRate(),
                "numSeeds"     to ts.numSeeds(),
                "numPeers"     to ts.numPeers(),
                "totalDone"    to ts.totalDone(),
                "totalWanted"  to totalWanted,
                "stagingDir"   to entry.stagingDir.absolutePath,
                "error"        to entry.errorMessage
            )
        } else {
            mapOf(
                "id"    to entry.id,
                "state" to entry.state,
                "error" to entry.errorMessage
            )
        }
    }

    // -------------------------------------------------------------------------
    // Progress ticks — periodic events pushed on the EventChannel
    // -------------------------------------------------------------------------

    private fun scheduleProgressTicks() {
        progressTickRunnable = object : Runnable {
            override fun run() {
                emitProgressEvents()
                mainHandler.postDelayed(this, PROGRESS_INTERVAL)
            }
        }
        mainHandler.postDelayed(progressTickRunnable!!, PROGRESS_INTERVAL)
    }

    private fun stopProgressTicks() {
        progressTickRunnable?.let { mainHandler.removeCallbacks(it) }
        progressTickRunnable = null
    }

    private fun emitProgressEvents() {
        if (torrents.isEmpty()) return
        val now = System.currentTimeMillis()
        workerThread.submit {
            for (entry in torrents.values) {
                if (entry.state != "downloading" && entry.state != "queued") continue
                val handle = entry.handle
                    ?: (if (entry.infoHash.isNotEmpty()) session.find(Sha1Hash.parseHex(entry.infoHash)) else null)
                        ?.also { entry.handle = it }
                if (handle == null || !handle.isValid) {
                    // Still waiting on metadata/handle creation: track zero-peer timeout.
                    if (entry.zeroPeersSinceMs == 0L) entry.zeroPeersSinceMs = now
                    handleZeroPeerDuration(entry, now)
                    continue
                }
                try {
                    val ts = handle.status(true)
                    val peers = ts.numPeers()
                    val rate = ts.downloadRate()
                    val totalWanted = ts.totalWanted()
                    val totalWantedDone = ts.totalWantedDone()
                    val hasMeta = (entry.hasMetadata || totalWanted > 0) && totalWanted > 0
                    if (hasMeta) {
                        entry.hasMetadata = true
                        if (entry.state == "queued") {
                            entry.state = "downloading"
                            emitEvent(mapOf("type" to "state", "id" to entry.id, "state" to "downloading"))
                        }
                    }
                    entry.lastProgress = if (hasMeta && totalWantedDone > 0) {
                        (totalWantedDone.toDouble() / totalWanted.toDouble()).coerceIn(0.0, 1.0)
                    } else {
                        0.0
                    }
                    entry.lastDownloadRate = rate

                    if (ts.isFinished || (hasMeta && totalWantedDone >= totalWanted)) {
                        completeEntry(entry)
                        continue
                    }

                    if (peers > 0 || rate > 0) {
                        entry.zeroPeersSinceMs = 0L
                        if (entry.isSilent) {
                            entry.isSilent = false
                            dismissedNotifs.remove(entry.id)
                        }
                    } else {
                        if (entry.zeroPeersSinceMs == 0L) entry.zeroPeersSinceMs = now
                        handleZeroPeerDuration(entry, now)
                    }

                    if (entry.state == "downloading") {
                        emitEvent(mapOf(
                            "type"         to "progress",
                            "id"           to entry.id,
                            "progress"     to entry.lastProgress,
                            "downloadRate" to entry.lastDownloadRate,
                            "uploadRate"   to ts.uploadRate(),
                            "numSeeds"     to ts.numSeeds(),
                            "numPeers"     to peers,
                            "totalDone"    to ts.totalDone(),
                            "totalWanted"  to ts.totalWanted()
                        ))
                    }
                } catch (_: Exception) {}
            }
            updateNotification()
        }
    }

    private fun handleZeroPeerDuration(entry: TorrentEntry, now: Long) {
        if (entry.zeroPeersSinceMs == 0L) return
        if (now - entry.zeroPeersSinceMs < ZERO_PEER_TIMEOUT_MS) return
        if (infinitePeerSearch) {
            entry.isSilent = true
        } else {
            pauseHandle(resolveHandle(entry))
            entry.state = "paused"
            entry.isSilent = false
            entry.errorMessage = "No peers found — tap Resume to retry"
            dismissedNotifs.remove(entry.id)
            emitEvent(mapOf(
                "type"  to "state",
                "id"    to entry.id,
                "state" to "paused",
                "error" to entry.errorMessage
            ))
        }
    }

    // -------------------------------------------------------------------------
    // Event emission (always on main thread)
    // -------------------------------------------------------------------------

    private fun emitEvent(payload: Map<String, Any?>) {
        mainHandler.post {
            try {
                sinkProvider()?.success(payload)
            } catch (e: Exception) {
                Log.w(TAG, "EventChannel emit failed: ${e.message}")
            }
        }
    }

    // -------------------------------------------------------------------------
    // Notification
    // -------------------------------------------------------------------------

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                "Torrent Downloads",
                NotificationManager.IMPORTANCE_LOW
            ).apply {
                description = "Background torrent download progress"
                setShowBadge(false)
            }
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.createNotificationChannel(channel)
        }
    }

    private fun pauseOneFromNotification(id: String) {
        workerThread.submit {
            val entry = torrents[id] ?: return@submit
            try {
                pauseHandle(resolveHandle(entry))
                entry.state = "paused"
                dismissedNotifs.remove(id)
                emitEvent(mapOf("type" to "state", "id" to id, "state" to "paused"))
            } catch (_: Exception) {}
            updateNotification()
        }
    }

    private fun resumeOneFromNotification(id: String) {
        workerThread.submit {
            val entry = torrents[id] ?: return@submit
            try {
                val h = resolveHandle(entry)
                resumeHandle(h)
                val hasMeta = entry.hasMetadata || (h?.let { it.isValid && it.status().totalWanted() > 0 } == true)
                if (hasMeta) entry.hasMetadata = true
                entry.state = if (hasMeta) "downloading" else "queued"
                entry.errorMessage = null
                entry.zeroPeersSinceMs = 0L
                entry.isSilent = false
                dismissedNotifs.remove(id)
                emitEvent(mapOf("type" to "state", "id" to id, "state" to entry.state))
            } catch (_: Exception) {}
            updateNotification(promoteForeground = true)
        }
    }

    private fun formatSpeed(bytesPerSec: Int): String {
        if (bytesPerSec <= 0) return "0 KB/s"
        if (bytesPerSec < 1024 * 1024) return "${(bytesPerSec / 1024)} KB/s"
        return String.format("%.1f MB/s", bytesPerSec / (1024.0 * 1024.0))
    }

    private fun buildBookNotification(entry: TorrentEntry): Notification {
        val tapIntent = (packageManager.getLaunchIntentForPackage(packageName)
            ?: Intent(this, MainActivity::class.java)).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            putExtra("open_torrents", true)
        }
        val pendingFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M)
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        else PendingIntent.FLAG_UPDATE_CURRENT
        val reqBase = (entry.id.hashCode() and 0x7FFF) * 4
        val tap = PendingIntent.getActivity(this, reqBase, tapIntent, pendingFlags)

        val isActive = entry.state == "downloading" || entry.state == "queued"
        val pct = (entry.lastProgress * 100).toInt().coerceIn(0, 100)
        val bodyText = when (entry.state) {
            "queued" -> "Connecting to peers…"
            "paused" -> entry.errorMessage
                ?: if (pct > 0) "Paused · $pct%" else "Paused"
            else -> "$pct% · ${formatSpeed(entry.lastDownloadRate)}"
        }

        val builder = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle(entry.title.ifEmpty { "Downloading audiobook" })
            .setContentText(bodyText)
            .setContentIntent(tap)
            .setOngoing(isActive)
            .setAutoCancel(false)
            .setSilent(true)
            .setOnlyAlertOnce(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)

        if (entry.state == "downloading") {
            builder.setProgress(100, pct, false)
        } else if (entry.state == "paused" && pct > 0) {
            builder.setProgress(100, pct, false)
        }

        // Per-book Pause / Resume action only (no Cancel button).
        if (isActive) {
            val pauseIntent = Intent(this, TorrentForegroundService::class.java).apply {
                action = ACTION_PAUSE_ONE
                putExtra(EXTRA_TORRENT_ID, entry.id)
            }
            val pausePi = PendingIntent.getService(this, reqBase + 1, pauseIntent, pendingFlags)
            builder.addAction(android.R.drawable.ic_media_pause, "Pause", pausePi)
        } else if (entry.state == "paused") {
            val resumeIntent = Intent(this, TorrentForegroundService::class.java).apply {
                action = ACTION_RESUME_ONE
                putExtra(EXTRA_TORRENT_ID, entry.id)
            }
            val resumePi = PendingIntent.getService(this, reqBase + 2, resumeIntent, pendingFlags)
            builder.addAction(android.R.drawable.ic_media_play, "Resume", resumePi)

            // When paused and swiped away, remember dismissal so it doesn't return.
            val dismissIntent = Intent(this, TorrentForegroundService::class.java).apply {
                action = ACTION_DISMISS_ONE
                putExtra(EXTRA_TORRENT_ID, entry.id)
            }
            val dismissPi = PendingIntent.getService(this, reqBase + 3, dismissIntent, pendingFlags)
            builder.setDeleteIntent(dismissPi)
        }

        return builder.build()
    }

    private fun updateNotification(promoteForeground: Boolean = false) {
        val activeList = torrents.values.filter {
            (it.state == "downloading" || it.state == "queued") && !it.isSilent
        }
        val silentList = torrents.values.filter {
            (it.state == "downloading" || it.state == "queued") && it.isSilent
        }
        val pausedList = torrents.values.filter {
            it.state == "paused" && !dismissedNotifs.contains(it.id)
        }

        mainHandler.post {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            for (entry in silentList) {
                nm.cancel(notifIdFor(entry.id))
            }
            if (activeList.isEmpty()) {
                // Detach foreground status so paused notifications can be swiped away
                // and stay dismissed whether app is open or closed. Also removes
                // notification completely when running silently with 0 peers.
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                    stopForeground(if (pausedList.isEmpty()) STOP_FOREGROUND_REMOVE else STOP_FOREGROUND_DETACH)
                } else {
                    @Suppress("DEPRECATION")
                    stopForeground(pausedList.isEmpty())
                }
                for (entry in pausedList) {
                    nm.notify(notifIdFor(entry.id), buildBookNotification(entry))
                }
                return@post
            }

            // Promote the first active torrent to foreground, and post the rest
            // as individual per-book notifications.
            val primary = activeList.first()
            val primaryNotif = buildBookNotification(primary)
            val primaryId = notifIdFor(primary.id)
            if (promoteForeground) {
                startForeground(primaryId, primaryNotif)
            } else {
                startForeground(primaryId, primaryNotif)
            }
            for (entry in activeList.drop(1)) {
                nm.notify(notifIdFor(entry.id), buildBookNotification(entry))
            }
            for (entry in pausedList) {
                nm.notify(notifIdFor(entry.id), buildBookNotification(entry))
            }
        }
    }

    private fun stopSelfIfIdle() {
        mainHandler.post {
            if (torrents.isEmpty()) {
                Log.i(TAG, "No active torrents — stopping service")
                stopSelf()
            }
        }
    }
}
