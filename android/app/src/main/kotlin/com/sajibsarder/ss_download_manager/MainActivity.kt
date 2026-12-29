package com.sajibsarder.ss_download_manager

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.media.MediaScannerConnection
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.os.IBinder
import android.os.PowerManager
import android.os.StatFs
import android.provider.Settings
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.webkit.CookieManager
import org.schabi.newpipe.extractor.NewPipe
import org.schabi.newpipe.extractor.ServiceList
import org.schabi.newpipe.extractor.downloader.Downloader
import org.schabi.newpipe.extractor.downloader.Request
import org.schabi.newpipe.extractor.downloader.Response
import org.schabi.newpipe.extractor.stream.AudioStream
import org.schabi.newpipe.extractor.stream.VideoStream
import java.net.HttpURLConnection
import java.net.URL
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.android.FlutterActivityLaunchConfigs.BackgroundMode
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.ByteArrayOutputStream
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.io.SequenceInputStream
import java.util.Collections
import java.io.File
import java.io.FileInputStream
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

open class MainActivity : FlutterActivity() {
    private var sharedText: String? = null
    private var channel: MethodChannel? = null
    private var systemChannel: MethodChannel? = null

    // True when this activity attached to the already-running cached
    // engine (Dart is up, initial route will be ignored); false when
    // this activity created the engine (cold start, Dart not up yet).
    private var engineWasCached = false

    /** Publish waiting on the API <29 storage-permission answer. */
    private class PendingPublish(
        val id: String?,
        val path: String,
        val fileName: String,
        val mimeType: String,
        val relativePath: String,
        val result: MethodChannel.Result
    )

    private var pendingPublish: PendingPublish? = null

    companion object {
        private const val PUBLISH_PERMISSION_REQUEST = 1002
        private const val ENGINE_ID = "ssdm_engine"

        // The live ShareActivity, if any. The "ssdm/share" handler is
        // re-registered by whichever activity configured the engine
        // last, so closePopup cannot rely on `this` being the
        // ShareActivity; it finishes this instance instead.
        private var activeShareActivity: ShareActivity? = null
        // Headroom so B-frame PTS (which step back by the reorder
        // delay, a few frames) stay >= 0 after the origin shift,
        // applied to BOTH tracks so A/V sync is unchanged. Mirrored
        // as muxPtsShiftUs in lib/main.dart.
        const val MUX_PTS_SHIFT_US = 250_000L
    }

    // One cached engine shared by MainActivity and the translucent
    // ShareActivity popup, so a download started from the share
    // popup keeps running in the background after returning to the
    // sharing app, and opening SSDM later shows the same downloads.
    override fun provideFlutterEngine(context: Context): FlutterEngine {
        val cache = FlutterEngineCache.getInstance()
        cache.get(ENGINE_ID)?.let {
            engineWasCached = true
            return it
        }
        val engine = FlutterEngine(context)
        engine.navigationChannel.setInitialRoute(getInitialRoute() ?: "/")
        engine.dartExecutor.executeDartEntrypoint(
            DartExecutor.DartEntrypoint.createDefault()
        )
        cache.put(ENGINE_ID, engine)
        return engine
    }

    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        sharedText = extractSharedText(intent)
        channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "ssdm/share")
        channel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "getSharedText" -> {
                    result.success(sharedText)
                    sharedText = null
                }
                "closePopup" -> {
                    // Finish only ShareActivity so Android returns to
                    // the sharing app (e.g. YouTube). moveTaskToBack
                    // could instead bring SSDM's main task forward.
                    // The cached engine survives (see
                    // shouldDestroyEngineWithHost), so any download
                    // just started keeps running in the background.
                    val share = activeShareActivity
                    when {
                        share != null && !share.isFinishing &&
                            !share.isDestroyed -> {
                            share.finish()
                            result.success(true)
                        }
                        this@MainActivity is ShareActivity -> {
                            finish()
                            result.success(true)
                        }
                        else -> result.success(false)
                    }
                }
                else -> result.notImplemented()
            }
        }
        systemChannel =
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "ssdm/system")
        systemChannel?.setMethodCallHandler { call, result ->
                when (call.method) {
                    "openExternal" -> {
                        val url = call.argument<String>("url")
                        try {
                            val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url))
                            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            startActivity(intent)
                            result.success(true)
                        } catch (e: Exception) {
                            result.success(false)
                        }
                    }
                    "isWifi" -> result.success(isWifiConnected())
                    // In-app updates: ABI choice + install permission.
                    "supportedAbis" ->
                        result.success(Build.SUPPORTED_ABIS.toList())
                    "canInstallPackages" -> result.success(
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            packageManager.canRequestPackageInstalls()
                        } else {
                            true
                        }
                    )
                    "requestInstallPermission" -> {
                        try {
                            if (Build.VERSION.SDK_INT >=
                                Build.VERSION_CODES.O
                            ) {
                                val intent = Intent(
                                    Settings
                                        .ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                    Uri.parse("package:$packageName")
                                )
                                intent.addFlags(
                                    Intent.FLAG_ACTIVITY_NEW_TASK
                                )
                                startActivity(intent)
                            }
                            result.success(true)
                        } catch (e: Exception) {
                            result.success(false)
                        }
                    }
                    "getCookies" -> {
                        val url = call.argument<String>("url")
                        result.success(
                            try {
                                if (url == null) null
                                else CookieManager.getInstance().getCookie(url)
                            } catch (e: Exception) {
                                null
                            }
                        )
                    }
                    "extractYouTube" -> {
                        val url = call.argument<String>("url")
                        val cookies = call.argument<String>("cookies")
                        if (url == null) {
                            result.success(null)
                        } else {
                            // Extraction does network I/O + cipher solving:
                            // background thread, answer on the UI thread.
                            Thread {
                                val extracted = try {
                                    extractYouTube(url, cookies)
                                } catch (e: Exception) {
                                    null
                                }
                                runOnUiThread { result.success(extracted) }
                            }.start()
                        }
                    }
                    "startDownloadService" -> {
                        val text = call.argument<String>("text") ?: "Downloading…"
                        val percent = call.argument<Int>("percent") ?: -1
                        result.success(startDownloadService(text, percent))
                    }
                    "updateDownloadService" -> {
                        val text = call.argument<String>("text") ?: "Downloading…"
                        val percent = call.argument<Int>("percent") ?: -1
                        result.success(updateDownloadService(text, percent))
                    }
                    "stopDownloadService" -> {
                        result.success(stopDownloadService())
                    }
                    "requestNotificationPermission" -> {
                        result.success(requestNotificationPermission())
                    }
                    "freeSpaceBytes" -> {
                        val path = call.argument<String>("path")
                        result.success(freeSpaceBytes(path))
                    }
                    // v1.5.2: publish completed files to public
                    // Download/SSDM so every app can play them.
                    "publishToDownloads" -> {
                        val publishId = call.argument<String>("id")
                        val path = call.argument<String>("path")
                        val fileName = call.argument<String>("fileName")
                        val mimeType = call.argument<String>("mimeType")
                        val relativePath =
                            call.argument<String>("relativePath")
                        if (path == null || fileName == null) {
                            result.success(
                                mapOf(
                                    "success" to false,
                                    "error" to "Missing publish arguments"
                                )
                            )
                        } else if (Build.VERSION.SDK_INT < 29 &&
                            checkSelfPermission(
                                Manifest.permission.WRITE_EXTERNAL_STORAGE
                            ) != PackageManager.PERMISSION_GRANTED
                        ) {
                            // API <29 public copy needs the legacy
                            // storage permission: ask, then publish (or
                            // fail visibly) from the callback.
                            pendingPublish = PendingPublish(
                                publishId, path, fileName,
                                mimeType ?: "application/octet-stream",
                                relativePath ?: "Download/SSDM", result
                            )
                            try {
                                requestPermissions(
                                    arrayOf(
                                        Manifest.permission
                                            .WRITE_EXTERNAL_STORAGE
                                    ),
                                    PUBLISH_PERMISSION_REQUEST
                                )
                            } catch (e: Exception) {
                                pendingPublish = null
                                result.success(
                                    mapOf(
                                        "success" to false,
                                        "error" to "Storage permission " +
                                            "could not be requested"
                                    )
                                )
                            }
                        } else {
                            runPublish(
                                publishId, path, fileName,
                                mimeType ?: "application/octet-stream",
                                relativePath ?: "Download/SSDM", result
                            )
                        }
                    }
                    "openPublished" -> {
                        result.success(
                            openPublished(
                                call.argument<String>("uri"),
                                call.argument<String>("mimeType"),
                                call.argument<String>("title")
                            )
                        )
                    }
                    "deletePublished" -> {
                        val uri = call.argument<String>("uri")
                        Thread {
                            val deleted = deletePublished(uri)
                            runOnUiThread { result.success(deleted) }
                        }.start()
                    }
                    "publishedExists" -> {
                        val uri = call.argument<String>("uri")
                        Thread {
                            val exists = publishedExists(uri)
                            runOnUiThread { result.success(exists) }
                        }.start()
                    }
                    "sha256Uri" -> {
                        val uri = call.argument<String>("uri")
                        Thread {
                            val hash = sha256Uri(uri)
                            runOnUiThread { result.success(hash) }
                        }.start()
                    }
                    "muxMp4" -> {
                        val muxId = call.argument<String>("id")
                        val video = call.argument<String>("video")
                        val audio = call.argument<String>("audio")
                        val videoParts =
                            call.argument<List<String>>("videoParts")
                        val audioParts =
                            call.argument<List<String>>("audioParts")
                        val output = call.argument<String>("output")
                        if (video == null || audio == null || output == null) {
                            result.success(
                                mapOf(
                                    "success" to false,
                                    "videoSamples" to 0,
                                    "audioSamples" to 0,
                                    "hasAudioTrack" to false,
                                    "error" to "Missing mux arguments"
                                )
                            )
                        } else {
                            // Muxing is file I/O + sample copying: keep it
                            // off the UI thread, answer back on it.
                            Thread {
                                val outcome: Map<String, Any?> = try {
                                    muxMp4(
                                        video, audio, output,
                                        videoParts ?: listOf(video),
                                        audioParts ?: listOf(audio)
                                    ) { percent ->
                                        runOnUiThread {
                                            systemChannel?.invokeMethod(
                                                "muxProgress",
                                                mapOf(
                                                    "id" to muxId,
                                                    "percent" to percent
                                                )
                                            )
                                        }
                                    }
                                } catch (e: Exception) {
                                    try {
                                        File(output).delete()
                                    } catch (_: Exception) {
                                    }
                                    mapOf(
                                        "success" to false,
                                        "videoSamples" to 0,
                                        "audioSamples" to 0,
                                        "hasAudioTrack" to false,
                                        "error" to (e.message ?: e.javaClass.simpleName)
                                    )
                                }
                                runOnUiThread { result.success(outcome) }
                            }.start()
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        if (this is ShareActivity) {
            activeShareActivity = this
            deliverSharedTextIfWarm()
        } else if (engineWasCached) {
            // Main UI created over the running engine (e.g. opened
            // after a share popup finished): Dart may still be in
            // popup mode, tell it the main UI is in front now. On
            // cold start Dart has no handler yet and popup mode is
            // off anyway, so this is warm-only.
            channel?.invokeMethod("onMainActivityForeground", null)
        }
    }

    /**
     * Warm-start share delivery. Cold start: this activity created
     * the engine, Dart is not running yet, and the `/share?text=...`
     * initial route (plus the getSharedText fallback) delivers the
     * text — pushing onSharedText here would be lost and could
     * double-deliver. Warm start: the cached engine/Dart is already
     * running and the initial route is ignored, so without this push
     * the shared text never reached Dart and no popup appeared.
     * Clearing [sharedText] stops getSharedText delivering the same
     * share a second time; Dart also dedupes by URL (SharePopupGate).
     */
    private fun deliverSharedTextIfWarm() {
        if (!engineWasCached) return
        val text = sharedText ?: return
        sharedText = null
        channel?.invokeMethod("onSharedText", text, object : MethodChannel.Result {
            override fun success(result: Any?) {
                // No Dart handler yet (engine created moments ago,
                // app still starting) replies null, and a share with
                // no URL replies false: keep the text so Dart's
                // getSharedText fallback can still pick it up.
                if (result != true) sharedText = text
            }

            override fun error(
                errorCode: String,
                errorMessage: String?,
                errorDetails: Any?
            ) {
                sharedText = text
            }

            override fun notImplemented() {
                sharedText = text
            }
        })
    }

    override fun onResume() {
        super.onResume()
        if (this !is ShareActivity) {
            // Existing MainActivity brought back to the front (its
            // configureFlutterEngine is not called again): if Dart is
            // still in share-popup mode, leave it now that the main
            // UI is actually visible. No-op in Dart otherwise; on
            // cold start the Dart handler is not registered yet and
            // the call is simply dropped.
            channel?.invokeMethod("onMainActivityForeground", null)
        }
    }

    override fun onDestroy() {
        if (activeShareActivity === this) activeShareActivity = null
        // Engine is cached and shouldDestroyEngineWithHost() is
        // false, so finishing ShareActivity does not stop Dart or
        // any download running in it.
        super.onDestroy()
    }

// FASTMUX-BEGIN
/**
 * Thrown when the fast muxer cannot prove it can handle these parts
 * (non-TS video, non-H.264, non-ADTS audio, odd timestamps...). The
 * caller deletes any partial output and falls back to the proven
 * MediaExtractor -> MediaMuxer path. Verification failures (audio too
 * short etc.) are NOT this exception: they must surface with their
 * exact numbers instead of silently retrying through the slow path.
 */
private class FastMuxUnsupported(message: String) : Exception(message)

private class IntVec {
    var a = IntArray(1024)
    var size = 0
        private set

    fun add(v: Int) {
        if (size == a.size) a = a.copyOf(a.size * 2)
        a[size++] = v
    }
}

private class LongVec {
    var a = LongArray(1024)
    var size = 0
        private set

    fun add(v: Long) {
        if (size == a.size) a = a.copyOf(a.size * 2)
        a[size++] = v
    }
}

/**
 * Fast stream-copy MP4 muxer for the common SSDM case: H.264 video in
 * MPEG-TS (HLS part) + raw ADTS AAC audio (separate HLS rendition).
 *
 * Why: MediaExtractor -> MediaMuxer costs a JNI call + native demux
 * step for every one of the ~500k samples in a movie, which is the
 * long "Merging audio…" pause users compare against SnapTube/Seal
 * (ffmpeg stream copy). This muxer does one buffered sequential pass:
 * TS packets are gathered into access units, Annex B is converted to
 * AVCC length-prefixed samples, ADTS frames are written raw, samples
 * are interleaved in ~1 s / 1 MB chunks into mdat, and the sample
 * tables (stts/ctts/stss/stsc/stsz/stco) are built in memory and
 * written as moov at the end (same layout ffmpeg produces without
 * faststart; local players seek via the index).
 *
 * Correctness rules (any doubt -> [FastMuxUnsupported] -> fallback):
 *  - 188-byte TS with PAT/PMT naming exactly one H.264 (0x1B) stream
 *  - every video PES carries PTS (DTS optional), DTS strictly
 *    increasing apart from segment-clock discontinuities, which are
 *    rebased like the slow path; composition offset PTS-DTS in
 *    [0, 2 s] and preserved exactly (B-frame deltas survive)
 *  - SPS/PPS present and stable; AUD/SPS/PPS/filler NALs stripped,
 *    everything else copied byte-for-byte
 *  - audio is ADTS (ID3 tags skipped by [AdtsAudioReader])
 * Verification (audio span/start, counts) matches the slow path and
 * the caller still probes the finished MP4 with MediaExtractor.
 */
private class FastMp4Muxer(
    private val videoParts: List<String>,
    private val audioParts: List<String>,
    private val outputPath: String,
    private val width: Int,
    private val height: Int,
    private val onProgress: ((Int) -> Unit)?
) {
    private class VideoSample(
        val data: ByteArray,
        val pts90: Long,
        val dts90: Long,
        val keyFrame: Boolean
    )

    private class TrackTables {
        val sizes = IntVec()
        val dts = LongVec() // normalized, track timescale
        val ctts = IntVec() // video only; empty for audio
        val keyFrames = IntVec() // 1-based sample numbers, video only
        val chunkOffsets = LongVec()
        val chunkCounts = IntVec()
        var minPts = Long.MAX_VALUE
        var maxPts = Long.MIN_VALUE
        val samples: Int get() = sizes.size
    }

    // ---- TS video reader -------------------------------------------------
    private inner class TsVideoReader(paths: List<String>) {
        // Segment files are read as one virtual concatenated stream,
        // so merging no longer needs a separate concat copy pass.
        private val input = BufferedInputStream(
            SequenceInputStream(
                Collections.enumeration(
                    paths.map { FileInputStream(it) }
                )
            ),
            1024 * 1024
        )
        val fileLength = paths.sumOf { File(it).length() }
        private var buf = ByteArray(4 * 1024 * 1024)
        private var bufLen = 0
        private var bufPos = 0
        private var eof = false
        var bytesConsumed = 0L
            private set
        private var pmtPid = -1
        private var videoPid = -1
        private var sawPat = false

        // Current access unit being gathered.
        private var au = ByteArray(256 * 1024)
        private var auLen = 0
        private var auPts = -1L
        private var auDts = -1L
        private var auStarted = false
        private var finished = false
        var sps: ByteArray? = null
            private set
        var pps: ByteArray? = null
            private set

        fun close() {
            try {
                input.close()
            } catch (_: Exception) {
            }
        }

        /** Next packet payload view: returns (offset,len,pid,pusi) via fields. */
        private var pktOff = 0
        private var pktLen = 0
        private var pktPid = -1
        private var pktPusi = false

        private fun nextPacket(): Boolean {
            while (bufLen - bufPos < 188) {
                if (eof) {
                    if (bufLen - bufPos == 0) return false
                    throw FastMuxUnsupported("TS truncated packet")
                }
                if (bufPos > 0) {
                    System.arraycopy(buf, bufPos, buf, 0, bufLen - bufPos)
                    bufLen -= bufPos
                    bufPos = 0
                }
                val read = input.read(buf, bufLen, buf.size - bufLen)
                if (read < 0) eof = true else bufLen += read
            }
            val p = bufPos
            if (buf[p] != 0x47.toByte()) {
                throw FastMuxUnsupported("TS sync lost at $bytesConsumed")
            }
            val tei = buf[p + 1].toInt() and 0x80 != 0
            pktPusi = buf[p + 1].toInt() and 0x40 != 0
            pktPid = ((buf[p + 1].toInt() and 0x1F) shl 8) or
                (buf[p + 2].toInt() and 0xFF)
            val afc = (buf[p + 3].toInt() shr 4) and 0x03
            var off = p + 4
            if (afc == 0) throw FastMuxUnsupported("TS bad adaptation control")
            if (afc == 2 || afc == 3) {
                val afl = buf[off].toInt() and 0xFF
                off += 1 + afl
                if (off > p + 188) {
                    throw FastMuxUnsupported("TS bad adaptation field")
                }
            }
            pktOff = off
            pktLen = if (afc == 2 || tei) 0 else p + 188 - off
            bufPos += 188
            bytesConsumed += 188
            return true
        }

        private fun parsePat(off: Int, len: Int) {
            var i = off
            if (pktPusi) {
                if (len < 1) return
                i += 1 + (buf[i].toInt() and 0xFF)
            }
            if (i + 8 > off + len) return
            if (buf[i].toInt() != 0) return // table_id
            val sectionLength = ((buf[i + 1].toInt() and 0x0F) shl 8) or
                (buf[i + 2].toInt() and 0xFF)
            var j = i + 8
            val end = minOf(off + len, i + 3 + sectionLength - 4)
            while (j + 4 <= end) {
                val program = ((buf[j].toInt() and 0xFF) shl 8) or
                    (buf[j + 1].toInt() and 0xFF)
                val pid = ((buf[j + 2].toInt() and 0x1F) shl 8) or
                    (buf[j + 3].toInt() and 0xFF)
                if (program != 0) pmtPid = pid
                j += 4
            }
            sawPat = true
        }

        private fun parsePmt(off: Int, len: Int) {
            var i = off
            if (pktPusi) {
                if (len < 1) return
                i += 1 + (buf[i].toInt() and 0xFF)
            }
            if (i + 12 > off + len) return
            if (buf[i].toInt() != 2) return // table_id PMT
            val sectionLength = ((buf[i + 1].toInt() and 0x0F) shl 8) or
                (buf[i + 2].toInt() and 0xFF)
            val programInfoLength = ((buf[i + 10].toInt() and 0x0F) shl 8) or
                (buf[i + 11].toInt() and 0xFF)
            var j = i + 12 + programInfoLength
            val end = minOf(off + len, i + 3 + sectionLength - 4)
            var found = -1
            while (j + 5 <= end) {
                val streamType = buf[j].toInt() and 0xFF
                val pid = ((buf[j + 1].toInt() and 0x1F) shl 8) or
                    (buf[j + 2].toInt() and 0xFF)
                val esInfoLength = ((buf[j + 3].toInt() and 0x0F) shl 8) or
                    (buf[j + 4].toInt() and 0xFF)
                when (streamType) {
                    0x1B -> { // H.264
                        if (found >= 0 && found != pid) {
                            throw FastMuxUnsupported("multiple H.264 streams")
                        }
                        found = pid
                    }
                    0x24, 0x42, 0x10, 0x02, 0x01 -> throw FastMuxUnsupported(
                        "video stream type 0x${streamType.toString(16)} not H.264"
                    )
                }
                j += 5 + esInfoLength
            }
            if (found >= 0) videoPid = found
        }

        private fun appendAu(off: Int, len: Int) {
            if (len <= 0) return
            if (auLen + len > au.size) {
                var cap = au.size
                while (cap < auLen + len) cap *= 2
                au = au.copyOf(cap)
            }
            System.arraycopy(buf, off, au, auLen, len)
            auLen += len
        }

        private fun parsePesHeader(off: Int, len: Int): Int {
            // Returns payload offset within packet, sets auPts/auDts.
            if (len < 9 || buf[off].toInt() != 0 || buf[off + 1].toInt() != 0 ||
                buf[off + 2].toInt() != 1
            ) {
                throw FastMuxUnsupported("video PES start code missing")
            }
            val streamId = buf[off + 3].toInt() and 0xFF
            if (streamId !in 0xE0..0xEF) {
                throw FastMuxUnsupported("video PES stream id $streamId")
            }
            val ptsDtsFlags = (buf[off + 7].toInt() shr 6) and 0x03
            val headerDataLength = buf[off + 8].toInt() and 0xFF
            var p = off + 9
            fun timestamp(): Long {
                val b = buf
                return (((b[p].toLong() shr 1) and 0x07) shl 30) or
                    ((b[p + 1].toLong() and 0xFF) shl 22) or
                    (((b[p + 2].toLong() shr 1) and 0x7F) shl 15) or
                    ((b[p + 3].toLong() and 0xFF) shl 7) or
                    ((b[p + 4].toLong() shr 1) and 0x7F)
            }
            when (ptsDtsFlags) {
                2 -> {
                    if (len < 14) throw FastMuxUnsupported("short PES PTS")
                    auPts = timestamp()
                    auDts = auPts
                }
                3 -> {
                    if (len < 19) throw FastMuxUnsupported("short PES PTS/DTS")
                    auPts = timestamp()
                    p += 5
                    auDts = timestamp()
                }
                else -> throw FastMuxUnsupported("video PES without PTS")
            }
            val payloadOff = off + 9 + headerDataLength
            if (payloadOff > off + len) {
                throw FastMuxUnsupported("PES header overruns packet")
            }
            return payloadOff
        }

        /** Convert gathered Annex B AU to an AVCC sample. */
        private fun finishAu(): VideoSample {
            // Find NAL units.
            var nalStarts = IntArray(64)
            var nalCount = 0
            var i = 0
            val n = auLen
            while (i + 3 <= n) {
                if (au[i].toInt() == 0 && au[i + 1].toInt() == 0 &&
                    au[i + 2].toInt() == 1
                ) {
                    if (nalCount == nalStarts.size) {
                        nalStarts = nalStarts.copyOf(nalStarts.size * 2)
                    }
                    nalStarts[nalCount++] = i
                    i += 3
                } else {
                    i++
                }
            }
            if (nalCount == 0) throw FastMuxUnsupported("AU without NAL units")
            var outSize = 0
            var keyFrame = false
            var hasSlice = false
            // First pass: sizes + SPS/PPS capture.
            val keep = BooleanArray(nalCount)
            for (k in 0 until nalCount) {
                val start = nalStarts[k]
                var end = if (k + 1 < nalCount) nalStarts[k + 1] else n
                // Trim trailing zero bytes that belong to the next
                // start code prefix (00 00 00 01) or zero_byte stuffing.
                while (end > start + 3 && au[end - 1].toInt() == 0) end--
                val nalOff = start + 3
                if (nalOff >= end) continue
                val type = au[nalOff].toInt() and 0x1F
                when (type) {
                    7 -> { // SPS
                        val bytes = au.copyOfRange(nalOff, end)
                        val prev = sps
                        if (prev == null) sps = bytes
                        else if (!prev.contentEquals(bytes)) {
                            throw FastMuxUnsupported("SPS changes mid-stream")
                        }
                    }
                    8 -> { // PPS
                        val bytes = au.copyOfRange(nalOff, end)
                        val prev = pps
                        if (prev == null) pps = bytes
                        else if (!prev.contentEquals(bytes)) {
                            throw FastMuxUnsupported("PPS changes mid-stream")
                        }
                    }
                    9, 12 -> Unit // AUD / filler: strip
                    else -> {
                        keep[k] = true
                        outSize += 4 + (end - nalOff)
                        if (type == 5) {
                            keyFrame = true
                            hasSlice = true
                        } else if (type == 1) {
                            hasSlice = true
                        }
                    }
                }
                // Stash trimmed end in a parallel slot via nalStarts
                // mutation is unsafe; recompute in second pass.
            }
            if (!hasSlice || outSize <= 0) {
                throw FastMuxUnsupported("AU without slice NAL")
            }
            val out = ByteArray(outSize)
            var o = 0
            for (k in 0 until nalCount) {
                if (!keep[k]) continue
                val start = nalStarts[k]
                var end = if (k + 1 < nalCount) nalStarts[k + 1] else n
                while (end > start + 3 && au[end - 1].toInt() == 0) end--
                val nalOff = start + 3
                val nalLen = end - nalOff
                out[o] = (nalLen shr 24).toByte()
                out[o + 1] = (nalLen shr 16).toByte()
                out[o + 2] = (nalLen shr 8).toByte()
                out[o + 3] = nalLen.toByte()
                System.arraycopy(au, nalOff, out, o + 4, nalLen)
                o += 4 + nalLen
            }
            return VideoSample(out, auPts, auDts, keyFrame)
        }

        fun nextSample(): VideoSample? {
            if (finished) return null
            while (nextPacket()) {
                if (pktLen <= 0) continue
                when {
                    pktPid == 0 -> parsePat(pktOff, pktLen)
                    pktPid == pmtPid && pmtPid > 0 -> parsePmt(pktOff, pktLen)
                    videoPid >= 0 && pktPid == videoPid -> {
                        if (pktPusi) {
                            val prev = if (auStarted && auLen > 0) {
                                finishAu()
                            } else {
                                null
                            }
                            val prevPts = auPts
                            val prevDts = auDts
                            auLen = 0
                            auStarted = true
                            val payloadOff = parsePesHeader(pktOff, pktLen)
                            appendAu(payloadOff, pktOff + pktLen - payloadOff)
                            if (prev != null) {
                                // finishAu used auPts/auDts of the
                                // previous AU; parsePesHeader overwrote
                                // them, so rebuild with saved values.
                                return VideoSample(
                                    prev.data, prevPts, prevDts, prev.keyFrame
                                )
                            }
                        } else {
                            if (!auStarted) continue // mid-AU at file start
                            appendAu(pktOff, pktLen)
                        }
                    }
                    else -> Unit // audio/other PIDs ignored
                }
            }
            finished = true
            if (!sawPat || videoPid < 0) {
                throw FastMuxUnsupported("no PAT/PMT H.264 stream found")
            }
            if (auStarted && auLen > 0) {
                val sample = finishAu()
                auLen = 0
                return sample
            }
            return null
        }
    }

    // ---- MP4 box writing ---------------------------------------------------
    private class BoxWriter {
        val out = ByteArrayOutputStream()
        fun u8(v: Int) = out.write(v and 0xFF)
        fun u16(v: Int) {
            out.write((v shr 8) and 0xFF)
            out.write(v and 0xFF)
        }
        fun u32(v: Long) {
            out.write(((v shr 24) and 0xFF).toInt())
            out.write(((v shr 16) and 0xFF).toInt())
            out.write(((v shr 8) and 0xFF).toInt())
            out.write((v and 0xFF).toInt())
        }
        fun u64(v: Long) {
            u32(v shr 32)
            u32(v)
        }
        fun bytes(b: ByteArray) = out.write(b)
        fun fourcc(s: String) = out.write(s.toByteArray(Charsets.US_ASCII))
        fun zeros(n: Int) = out.write(ByteArray(n))
        fun box(type: String, body: BoxWriter.() -> Unit) {
            val inner = BoxWriter()
            inner.body()
            u32((inner.out.size() + 8).toLong())
            fourcc(type)
            out.write(inner.out.toByteArray())
        }
        fun fullBox(type: String, version: Int, flags: Int, body: BoxWriter.() -> Unit) {
            box(type) {
                u8(version)
                u8((flags shr 16) and 0xFF)
                u8((flags shr 8) and 0xFF)
                u8(flags and 0xFF)
                body()
            }
        }
    }

    private fun runLength(values: LongArray, count: Int): List<Pair<Int, Long>> {
        val runs = mutableListOf<Pair<Int, Long>>()
        var i = 0
        while (i < count) {
            var j = i + 1
            while (j < count && values[j] == values[i]) j++
            runs.add((j - i) to values[i])
            i = j
        }
        return runs
    }

    fun mux(): Map<String, Any?> {
        val video = TsVideoReader(videoParts)
        val audio = AdtsAudioReader(audioParts)
        var output: BufferedOutputStream? = null
        try {
            if (!audio.probe()) {
                throw FastMuxUnsupported("audio part is not ADTS")
            }
            val sampleRate = audio.sampleRate
            val channels = audio.channels
            val profile = audio.profile
            if (sampleRate <= 0 || channels <= 0) {
                throw FastMuxUnsupported("ADTS format unknown")
            }

            val firstVideo = video.nextSample()
                ?: throw FastMuxUnsupported("no video samples")
            var nextVideo: VideoSample? = firstVideo
            var nextAudio: ByteArray? = audio.nextFrame()
            if (nextAudio == null) {
                // Let the slow path produce the exact error.
                throw FastMuxUnsupported("no audio frames")
            }
            // Timestamp normalization (90 kHz video clock).
            fun signed33(delta: Long): Long {
                val mask = (1L shl 33) - 1
                val d = delta and mask
                return if (d >= (1L shl 32)) d - (1L shl 33) else d
            }
            val firstCtts = signed33(firstVideo.pts90 - firstVideo.dts90)
            if (firstCtts < 0 || firstCtts > 180_000L) {
                throw FastMuxUnsupported("composition offset $firstCtts")
            }
            // Same headroom idea as the slow path: first presentation
            // time lands at >= 250 ms on both tracks.
            val shift90 = maxOf(22_500L, firstCtts + 3_600L)
            val shiftSamples = shift90 * sampleRate / 90_000L
            var origin90 = firstVideo.dts90 - (shift90 - firstCtts)
            var prevRawDts = firstVideo.dts90
            var prevDelta90 = 3_600L
            var videoIndex = 0

            // Normalized presentation time (microseconds) of peeked items.
            fun videoPtsUs(sample: VideoSample): Long {
                val ctts = signed33(sample.pts90 - sample.dts90)
                val dtsNorm = signed33(sample.dts90 - origin90)
                return (dtsNorm + ctts) * 1_000_000L / 90_000L
            }
            fun audioPtsUs(index: Int): Long =
                (shiftSamples + index * 1024L) * 1_000_000L / sampleRate

            val vTables = TrackTables()
            val aTables = TrackTables()
            val out = BufferedOutputStream(FileOutputStream(outputPath), 1024 * 1024)
            output = out
            var written = 0L
            fun writeBytes(b: ByteArray) {
                out.write(b)
                written += b.size
            }
            // ftyp
            val ftyp = BoxWriter()
            ftyp.box("ftyp") {
                fourcc("isom")
                u32(512)
                fourcc("isom")
                fourcc("iso2")
                fourcc("avc1")
                fourcc("mp41")
            }
            writeBytes(ftyp.out.toByteArray())
            // mdat header (64-bit size patched at the end)
            val mdatStart = written
            val mdatHeader = BoxWriter()
            mdatHeader.u32(1)
            mdatHeader.fourcc("mdat")
            mdatHeader.u64(0)
            writeBytes(mdatHeader.out.toByteArray())

            var lastPercent = -1
            fun reportProgress() {
                if (onProgress == null) return
                val vf = if (video.fileLength > 0) {
                    video.bytesConsumed.toDouble() / video.fileLength
                } else {
                    0.0
                }
                val percent = (vf * 100).toInt().coerceIn(0, 99)
                if (percent != lastPercent) {
                    lastPercent = percent
                    onProgress(percent)
                }
            }

            var audioIndex = 0
            while (nextVideo != null || nextAudio != null) {
                val chooseVideo = when {
                    nextVideo == null -> false
                    nextAudio == null -> true
                    else -> videoPtsUs(nextVideo!!) <= audioPtsUs(audioIndex)
                }
                if (chooseVideo) {
                    val chunkOffset = written
                    var chunkCount = 0
                    var chunkBytes = 0L
                    val chunkStartUs = videoPtsUs(nextVideo!!)
                    while (nextVideo != null && chunkBytes < 1_048_576L &&
                        videoPtsUs(nextVideo!!) < chunkStartUs + 1_000_000L &&
                        (nextAudio == null ||
                            videoPtsUs(nextVideo!!) <= audioPtsUs(audioIndex) + 1_000_000L)
                    ) {
                        val sample = nextVideo!!
                        val ctts = signed33(sample.pts90 - sample.dts90)
                        if (ctts < 0 || ctts > 180_000L) {
                            throw FastMuxUnsupported("composition offset $ctts")
                        }
                        if (videoIndex > 0) {
                            val delta = signed33(sample.dts90 - prevRawDts)
                            when {
                                delta > 900_000L || delta < -90_000L -> {
                                    // Segment clock discontinuity:
                                    // rebase so DTS continues smoothly.
                                    origin90 += delta - prevDelta90
                                }
                                delta <= 0L -> throw FastMuxUnsupported(
                                    "video DTS not increasing ($delta)"
                                )
                                else -> prevDelta90 = delta
                            }
                        }
                        prevRawDts = sample.dts90
                        val dtsNorm = signed33(sample.dts90 - origin90)
                        val ptsNorm = dtsNorm + ctts
                        writeBytes(sample.data)
                        vTables.sizes.add(sample.data.size)
                        vTables.dts.add(dtsNorm)
                        vTables.ctts.add(ctts.toInt())
                        if (sample.keyFrame) {
                            vTables.keyFrames.add(videoIndex + 1)
                        }
                        if (ptsNorm < vTables.minPts) vTables.minPts = ptsNorm
                        if (ptsNorm > vTables.maxPts) vTables.maxPts = ptsNorm
                        chunkCount++
                        chunkBytes += sample.data.size
                        videoIndex++
                        nextVideo = video.nextSample()
                    }
                    if (chunkCount > 0) {
                        vTables.chunkOffsets.add(chunkOffset)
                        vTables.chunkCounts.add(chunkCount)
                    }
                } else {
                    val chunkOffset = written
                    var chunkCount = 0
                    var chunkBytes = 0L
                    val chunkStartUs = audioPtsUs(audioIndex)
                    while (nextAudio != null && chunkBytes < 1_048_576L &&
                        audioPtsUs(audioIndex) < chunkStartUs + 1_000_000L &&
                        (nextVideo == null ||
                            audioPtsUs(audioIndex) <= videoPtsUs(nextVideo!!) + 1_000_000L)
                    ) {
                        val frame = nextAudio!!
                        val pts = shiftSamples + audioIndex * 1024L
                        writeBytes(frame)
                        aTables.sizes.add(frame.size)
                        aTables.dts.add(pts)
                        if (pts < aTables.minPts) aTables.minPts = pts
                        if (pts > aTables.maxPts) aTables.maxPts = pts
                        chunkCount++
                        chunkBytes += frame.size
                        audioIndex++
                        nextAudio = audio.nextFrame()
                    }
                    if (chunkCount > 0) {
                        aTables.chunkOffsets.add(chunkOffset)
                        aTables.chunkCounts.add(chunkCount)
                    }
                }
                reportProgress()
            }

            val sps = video.sps ?: throw FastMuxUnsupported("no SPS")
            val pps = video.pps ?: throw FastMuxUnsupported("no PPS")
            if (sps.size < 4) throw FastMuxUnsupported("short SPS")

            // Verification, same strength as the slow path.
            val videoSpan90 = if (vTables.samples > 0) {
                vTables.maxPts - vTables.minPts
            } else {
                0L
            }
            val audioSpanSamples = if (aTables.samples > 1) {
                (aTables.samples - 1) * 1024L
            } else {
                0L
            }
            val videoSpanUs = videoSpan90 * 1_000_000L / 90_000L
            val audioSpanUs = audioSpanSamples * 1_000_000L / sampleRate
            val firstVideoUs = vTables.minPts * 1_000_000L / 90_000L
            val firstAudioUs = aTables.minPts * 1_000_000L / sampleRate
            require(vTables.samples > 0) { "No video samples muxed" }
            require(aTables.samples > 0) { "No audio samples muxed" }
            require(kotlin.math.abs(firstAudioUs - firstVideoUs) <= 2_000_000L) {
                "Audio starts at ${firstAudioUs}us, video at ${firstVideoUs}us"
            }
            require(videoSpanUs <= 10_000_000L || audioSpanUs * 2 >= videoSpanUs) {
                "Audio too short: ${audioSpanUs / 1_000_000}s vs " +
                    "video ${videoSpanUs / 1_000_000}s " +
                    "(${aTables.samples} audio / ${vTables.samples} video samples)"
            }

            // Durations in track timescales (last sample + its delta).
            fun trackDuration(t: TrackTables, lastDelta: Long): Long {
                if (t.samples == 0) return 0
                // MP4 DTS is implicit: stts deltas cumulate from 0, so
                // media duration is relative to the first sample DTS.
                return t.dts.a[t.samples - 1] - t.dts.a[0] + lastDelta
            }
            // Edit-list alignment (what ffmpeg writes): presentation
            // time = implicit DTS + ctts - elst media_time, delayed by
            // an empty edit when a track starts after the other.
            val originUs = minOf(firstVideoUs, firstAudioUs)
            val videoDelayMs = (firstVideoUs - originUs) / 1000L
            val audioDelayMs = (firstAudioUs - originUs) / 1000L
            var videoMediaTime90 = Long.MAX_VALUE
            for (i in 0 until vTables.samples) {
                val pts = vTables.dts.a[i] - vTables.dts.a[0] +
                    vTables.ctts.a[i]
                if (pts < videoMediaTime90) videoMediaTime90 = pts
            }
            if (videoMediaTime90 == Long.MAX_VALUE) videoMediaTime90 = 0L
            val videoLastDelta = if (vTables.samples > 1) {
                vTables.dts.a[vTables.samples - 1] -
                    vTables.dts.a[vTables.samples - 2]
            } else {
                3_600L
            }
            val videoDuration90 = trackDuration(vTables, videoLastDelta)
            val audioDurationSamples = trackDuration(aTables, 1024L)
            val movieDurationMs = maxOf(
                videoDelayMs + videoDuration90 * 1000L / 90_000L,
                audioDelayMs + audioDurationSamples * 1000L / sampleRate
            )
            val audioBytesTotal = aTables.sizes.a
                .take(aTables.samples).sumOf { it.toLong() }
            val audioBitrate = if (audioSpanUs > 0) {
                (audioBytesTotal * 8 * 1_000_000L / audioSpanUs)
                    .coerceIn(1_000L, 10_000_000L)
            } else {
                128_000L
            }
            val asc = synthesizeAsc(sampleRate, channels, profile)

            fun BoxWriter.stblVideo() {
                fullBox("stsd", 0, 0) {
                    u32(1)
                    box("avc1") {
                        zeros(6)
                        u16(1) // data reference index
                        u16(0) // version
                        u16(0) // revision
                        u32(0) // vendor
                        u32(0) // temporal quality
                        u32(0) // spatial quality
                        u16(width)
                        u16(height)
                        u32(0x00480000) // 72 dpi horizontal
                        u32(0x00480000) // 72 dpi vertical
                        u32(0)
                        u16(1) // frame count
                        zeros(32) // compressor name
                        u16(0x0018) // depth
                        u16(0xFFFF) // pre-defined
                        box("avcC") {
                            u8(1)
                            u8(sps[1].toInt())
                            u8(sps[2].toInt())
                            u8(sps[3].toInt())
                            u8(0xFF) // 6 bits reserved + lengthSizeMinusOne=3
                            u8(0xE1) // 3 bits reserved + 1 SPS
                            u16(sps.size)
                            bytes(sps)
                            u8(1) // 1 PPS
                            u16(pps.size)
                            bytes(pps)
                        }
                    }
                }
                sttsBox(vTables)
                if ((0 until vTables.samples).any { vTables.ctts.a[it] != 0 }) {
                    val offsets = LongArray(vTables.samples) {
                        vTables.ctts.a[it].toLong()
                    }
                    fullBox("ctts", 0, 0) {
                        val runs = runLength(offsets, vTables.samples)
                        u32(runs.size.toLong())
                        for ((count, offset) in runs) {
                            u32(count.toLong())
                            u32(offset)
                        }
                    }
                }
                if (vTables.keyFrames.size in 1 until vTables.samples) {
                    fullBox("stss", 0, 0) {
                        u32(vTables.keyFrames.size.toLong())
                        for (i in 0 until vTables.keyFrames.size) {
                            u32(vTables.keyFrames.a[i].toLong())
                        }
                    }
                }
                stscStszStco(vTables)
            }
            fun BoxWriter.stblAudio() {
                fullBox("stsd", 0, 0) {
                    u32(1)
                    box("mp4a") {
                        zeros(6)
                        u16(1)
                        zeros(8) // version/revision/vendor
                        u16(channels)
                        u16(16) // sample size
                        u16(0) // pre-defined
                        u16(0) // reserved
                        u32(sampleRate.toLong() shl 16)
                        box("esds") {
                            u32(0) // version/flags
                            // ES_Descriptor
                            u8(0x03)
                            writeDescriptorLength(3 + 2 + 13 + 2 + asc.size + 3)
                            u16(2) // ES_ID
                            u8(0) // flags
                            // DecoderConfigDescriptor
                            u8(0x04)
                            writeDescriptorLength(13 + 2 + asc.size)
                            u8(0x40) // MPEG-4 AAC
                            u8(0x15) // audio stream, upstream flag 0
                            u8(0)
                            u16(0) // bufferSizeDB (3 bytes total)
                            u32(audioBitrate) // max bitrate
                            u32(audioBitrate) // avg bitrate
                            // DecoderSpecificInfo (AudioSpecificConfig)
                            u8(0x05)
                            writeDescriptorLength(asc.size)
                            bytes(asc)
                            // SLConfigDescriptor
                            u8(0x06)
                            writeDescriptorLength(1)
                            u8(0x02)
                        }
                    }
                }
                sttsBox(aTables)
                stscStszStco(aTables)
            }

            val moov = BoxWriter()
            moov.box("moov") {
                fullBox("mvhd", 0, 0) {
                    u32(0) // creation
                    u32(0) // modification
                    u32(1000) // timescale
                    u32(movieDurationMs)
                    u32(0x00010000) // rate 1.0
                    u16(0x0100) // volume 1.0
                    u16(0)
                    u32(0)
                    u32(0)
                    // identity matrix
                    u32(0x00010000); u32(0); u32(0)
                    u32(0); u32(0x00010000); u32(0)
                    u32(0); u32(0); u32(0x40000000)
                    zeros(24) // pre-defined
                    u32(3) // next track id
                }
                // Video track
                box("trak") {
                    fullBox("tkhd", 0, 7) {
                        u32(0); u32(0)
                        u32(1) // track id
                        u32(0)
                        u32(videoDelayMs + videoDuration90 * 1000L / 90_000L)
                        u32(0); u32(0)
                        u16(0) // layer
                        u16(0) // alternate group
                        u16(0) // volume
                        u16(0)
                        u32(0x00010000); u32(0); u32(0)
                        u32(0); u32(0x00010000); u32(0)
                        u32(0); u32(0); u32(0x40000000)
                        u32(width.toLong() shl 16)
                        u32(height.toLong() shl 16)
                    }
                    edts(videoDelayMs, videoDuration90 * 1000L / 90_000L,
                        videoMediaTime90)
                    box("mdia") {
                        fullBox("mdhd", 0, 0) {
                            u32(0); u32(0)
                            u32(90_000)
                            u32(videoDuration90)
                            u16(0x55C4) // 'und'
                            u16(0)
                        }
                        fullBox("hdlr", 0, 0) {
                            u32(0)
                            fourcc("vide")
                            u32(0); u32(0); u32(0)
                            bytes("VideoHandler\u0000".toByteArray(Charsets.US_ASCII))
                        }
                        box("minf") {
                            fullBox("vmhd", 0, 1) {
                                u16(0)
                                u16(0); u16(0); u16(0)
                            }
                            dinf()
                            box("stbl") { stblVideo() }
                        }
                    }
                }
                // Audio track
                box("trak") {
                    fullBox("tkhd", 0, 7) {
                        u32(0); u32(0)
                        u32(2)
                        u32(0)
                        u32(audioDelayMs + audioDurationSamples * 1000L / sampleRate)
                        u32(0); u32(0)
                        u16(0)
                        u16(1) // alternate group
                        u16(0x0100) // volume 1.0
                        u16(0)
                        u32(0x00010000); u32(0); u32(0)
                        u32(0); u32(0x00010000); u32(0)
                        u32(0); u32(0); u32(0x40000000)
                        u32(0)
                        u32(0)
                    }
                    edts(audioDelayMs,
                        audioDurationSamples * 1000L / sampleRate, 0L)
                    box("mdia") {
                        fullBox("mdhd", 0, 0) {
                            u32(0); u32(0)
                            u32(sampleRate.toLong())
                            u32(audioDurationSamples)
                            u16(0x55C4)
                            u16(0)
                        }
                        fullBox("hdlr", 0, 0) {
                            u32(0)
                            fourcc("soun")
                            u32(0); u32(0); u32(0)
                            bytes("SoundHandler\u0000".toByteArray(Charsets.US_ASCII))
                        }
                        box("minf") {
                            fullBox("smhd", 0, 0) {
                                u16(0) // balance
                                u16(0)
                            }
                            dinf()
                            box("stbl") { stblAudio() }
                        }
                    }
                }
            }
            val mdatSize = written - mdatStart
            writeBytes(moov.out.toByteArray())
            out.flush()
            out.close()
            output = null
            // Patch mdat largesize.
            RandomAccessFile(outputPath, "rw").use { raf ->
                raf.seek(mdatStart + 8)
                val size = mdatSize
                for (shift in 56 downTo 0 step 8) {
                    raf.write(((size shr shift) and 0xFF).toInt())
                }
            }
            onProgress?.invoke(100)
            return mapOf(
                "success" to true,
                "videoSamples" to vTables.samples,
                "audioSamples" to aTables.samples,
                "hasAudioTrack" to true,
                "videoDurationUs" to videoSpanUs,
                "audioDurationUs" to audioSpanUs,
                "firstVideoUs" to firstVideoUs,
                "firstAudioUs" to firstAudioUs,
                "audioSampleRate" to sampleRate,
                "audioChannels" to channels,
                "adtsStripped" to aTables.samples,
                "videoPtsFallback" to false,
                "fastMux" to true,
                "error" to null
            )
        } finally {
            try {
                output?.close()
            } catch (_: Exception) {
            }
            video.close()
            audio.close()
        }
    }

    private fun BoxWriter.writeDescriptorLength(length: Int) {
        // MPEG-4 descriptor length: 7 bits per byte, MSB = continue.
        var remaining = length
        val stack = mutableListOf<Int>()
        do {
            stack.add(remaining and 0x7F)
            remaining = remaining shr 7
        } while (remaining > 0)
        for (i in stack.size - 1 downTo 0) {
            u8(stack[i] or if (i > 0) 0x80 else 0)
        }
    }

    private fun BoxWriter.edts(
        delayMs: Long,
        durationMs: Long,
        mediaTime: Long
    ) {
        box("edts") {
            fullBox("elst", 0, 0) {
                u32(if (delayMs > 0) 2 else 1)
                if (delayMs > 0) {
                    u32(delayMs)
                    u32(-1L) // empty edit: delay this track
                    u16(1) // rate integer
                    u16(0)
                }
                u32(durationMs)
                u32(mediaTime)
                u16(1)
                u16(0)
            }
        }
    }

    private fun BoxWriter.dinf() {
        box("dinf") {
            fullBox("dref", 0, 0) {
                u32(1)
                fullBox("url ", 0, 1) {}
            }
        }
    }

    private fun BoxWriter.sttsBox(t: TrackTables) {
        val deltas = LongArray(t.samples)
        for (i in 0 until t.samples) {
            deltas[i] = when {
                i + 1 < t.samples -> t.dts.a[i + 1] - t.dts.a[i]
                t.samples > 1 -> deltas[i - 1]
                else -> 1L
            }
        }
        fullBox("stts", 0, 0) {
            val runs = runLength(deltas, t.samples)
            u32(runs.size.toLong())
            for ((count, delta) in runs) {
                u32(count.toLong())
                u32(delta)
            }
        }
    }

    private fun BoxWriter.stscStszStco(t: TrackTables) {
        fullBox("stsc", 0, 0) {
            // Run-length over samples-per-chunk.
            val entries = mutableListOf<Pair<Int, Int>>()
            var i = 0
            while (i < t.chunkCounts.size) {
                var j = i + 1
                while (j < t.chunkCounts.size &&
                    t.chunkCounts.a[j] == t.chunkCounts.a[i]
                ) {
                    j++
                }
                entries.add((i + 1) to t.chunkCounts.a[i])
                i = j
            }
            u32(entries.size.toLong())
            for ((firstChunk, perChunk) in entries) {
                u32(firstChunk.toLong())
                u32(perChunk.toLong())
                u32(1) // sample description index
            }
        }
        fullBox("stsz", 0, 0) {
            u32(0) // sample size (variable)
            u32(t.samples.toLong())
            for (i in 0 until t.samples) u32(t.sizes.a[i].toLong())
        }
        val useCo64 = (0 until t.chunkOffsets.size).any {
            t.chunkOffsets.a[it] > 0xFFFF_FFFFL
        }
        if (useCo64) {
            fullBox("co64", 0, 0) {
                u32(t.chunkOffsets.size.toLong())
                for (i in 0 until t.chunkOffsets.size) u64(t.chunkOffsets.a[i])
            }
        } else {
            fullBox("stco", 0, 0) {
                u32(t.chunkOffsets.size.toLong())
                for (i in 0 until t.chunkOffsets.size) u32(t.chunkOffsets.a[i])
            }
        }
    }

    private fun synthesizeAsc(
        sampleRate: Int,
        channels: Int,
        profile: Int
    ): ByteArray {
        val rates = intArrayOf(
            96000, 88200, 64000, 48000, 44100, 32000,
            24000, 22050, 16000, 12000, 11025, 8000, 7350
        )
        var rateIndex = rates.indexOf(sampleRate)
        if (rateIndex < 0) rateIndex = 4
        val channelConfig = channels.coerceIn(1, 7)
        val value = (profile shl 11) or (rateIndex shl 7) or
            (channelConfig shl 3)
        return byteArrayOf(
            (value shr 8).toByte(),
            (value and 0xFF).toByte()
        )
    }
}
// FASTMUX-END

    /**
     * Mux the video track of [videoPath] and the audio track of [audioPath]
     * into a single MP4 at [outputPath]. Inputs may be MPEG-TS (HLS parts),
     * raw ADTS (separate HLS audio renditions are often .aac segments) or
     * MP4/M4A (adaptive parts). Returns a detailed result map; throws with
     * a reason on failure (caller deletes the partial output).
     *
     * Why v1.4.6 completed a silent movie (track + samples verified, no
     * sound) and what this version does about each candidate cause:
     *  - ADTS-framed samples: an extractor can hand over AAC samples still
     *    carrying ADTS headers (format is-adts=1). MP4 AAC samples must be
     *    raw access units; ADTS bytes inside MP4 are undecodable for
     *    strict players. Samples that parse as an exact-cover ADTS chain
     *    are split per frame with headers stripped.
     *  - Dirty audio format: the extractor format is not passed through.
     *    A clean format is built (mime/rate/channels/bitrate) with a
     *    validated 2-byte AudioSpecificConfig csd-0 — extracted from an
     *    ESDS blob when that is what csd-0 holds, synthesized from rate /
     *    channels otherwise — and is-adts forced to 0.
     *  - Clock offsets: separately downloaded renditions can carry very
     *    different PTS clocks (video TS at 10.03 s, raw-ADTS audio at 0, a
     *    TS audio clock far ahead). A common origin then parks audio far
     *    from 0 and the player renders silence. Origins agree within 2 s
     *    -> common origin (sync preserved); otherwise each track aligns
     *    to its own first timestamp. Interleaving compares normalized
     *    times, and per-track timestamps stay strictly monotonic.
     *  - Verification beyond counting: audio span must cover at least
     *    half the video span (video over 10 s), first audio PTS must land
     *    within 2 s of first video PTS, and the output's first audio
     *    sample must not be ADTS-framed. Failure throws with the exact
     *    numbers so Dart retries the audio once, then fails visibly and
     *    resumably instead of completing silent.
     *
     * Speed: one reusable 4 MB direct buffer (grown only if a single
     * sample exceeds it). Muxing rewrites the whole file sample-by-sample
     * — for a ~1 GB movie that is the long finalize pause; Dart shows a
     * "Merging audio…" phase.
     */
    /**
     * Per-track timestamp state. [stepUs] is one sample's duration
     * (1024/sampleRate for AAC audio, 1 for video where only strict
     * monotonicity matters) and [expectedSpan] marks audio, whose span
     * can also be derived from the sample count.
     *
     * False-failure audit (v1.4.7 "Audio merge failed" with the detail
     * truncated away): a raw-ADTS audio extractor may report sampleTime
     * -1 or the same PTS for every frame. The old code then stamped each
     * frame lastUs+1, so the audio span collapsed to microseconds and
     * the span check failed a perfectly good audio track ("Audio too
     * short: 0s vs video …"). Missing/duplicate audio PTS now advances
     * by one AAC frame duration instead, which also writes correct
     * timestamps into the MP4 rather than bunching every frame at the
     * end. A raw PTS jump backwards over 1 s or forwards over 10 s
     * between consecutive samples is a segment-concatenation clock
     * discontinuity, not a real gap: the origin rebases so the track
     * continues from lastUs+step instead of resetting/bunching.
     * normalized() is idempotent for a repeated peek at the same raw
     * PTS (the interleave loop peeks both tracks every iteration):
     * rebasing recomputes the same origin until record() advances
     * lastRawUs.
     */
    private class MuxTrackState(
        var originUs: Long?,
        val stepUs: Long,
        val expectedSpan: Boolean = false,
        // Video: samples arrive in decode order and B-frame PTS steps
        // backwards a few frames after each P/I frame. Those deltas
        // must survive exactly (MediaMuxer supports B-frames since
        // Android Nougat / API 24, our minSdk); clamping to lastUs+1
        // bunched every B-frame onto the P-frame timestamp and the
        // picture advanced in GOP bursts — perceived as low FPS /
        // stutter. Audio keeps the monotonic clamp (duplicate/missing
        // PTS from raw-ADTS extractors).
        var preservePts: Boolean = false
    ) {
        var lastUs = -1L
        var lastRawUs = -1L
        var firstWrittenUs = -1L
        var lastWrittenUs = -1L
        var minWrittenUs = -1L
        var maxWrittenUs = -1L
        var samples = 0
        var rebases = 0
        var ptsFallback = false

        /** Normalized presentation time for a raw extractor timestamp. */
        fun normalized(rawUs: Long): Long {
            if (rawUs < 0L) return if (lastUs < 0L) 0L else lastUs + stepUs
            if (samples > 0 && lastRawUs >= 0L) {
                val deltaRaw = rawUs - lastRawUs
                if (deltaRaw < -1_000_000L || deltaRaw > 10_000_000L) {
                    val continueUs =
                        if (preservePts) maxWrittenUs else lastUs
                    val rebased = rawUs - (continueUs + stepUs)
                    if (originUs != rebased) {
                        originUs = rebased
                        rebases++
                    }
                }
            }
            val origin = originUs ?: (rawUs - MUX_PTS_SHIFT_US)
                .also { originUs = it }
            var timeUs = maxOf(0L, rawUs - origin)
            if (!preservePts && timeUs <= lastUs) timeUs = lastUs + stepUs
            return timeUs
        }

        fun record(timeUs: Long, rawUs: Long) {
            if (firstWrittenUs < 0L) firstWrittenUs = timeUs
            if (minWrittenUs < 0L || timeUs < minWrittenUs) {
                minWrittenUs = timeUs
            }
            if (timeUs > maxWrittenUs) maxWrittenUs = timeUs
            lastWrittenUs = timeUs
            lastUs = timeUs
            if (rawUs >= 0L) lastRawUs = rawUs
            samples++
        }

        val spanUs: Long
            get() {
                if (firstWrittenUs < 0L) return 0L
                val written = if (minWrittenUs >= 0L) {
                    maxOf(0L, maxWrittenUs - minWrittenUs)
                } else {
                    0L
                }
                // Audio span from sample count as a floor: N AAC frames
                // are (N-1) frame durations of audio even if extractor
                // timestamps were missing/duplicated.
                val expected = if (expectedSpan && samples > 1) {
                    (samples - 1) * stepUs
                } else {
                    0L
                }
                return maxOf(written, expected)
            }
    }

    /**
     * Frame-by-frame reader for a raw ADTS audio part, skipping ID3v2
     * tags wherever they appear. Separate HLS audio renditions are
     * commonly ADTS segments each prefixed with an ID3 tag; concatenated
     * into one part file, Android's AAC MediaExtractor stops at the
     * first internal ID3 tag — v1.4.7 extracted 133 frames (~3 s) of a
     * 212 s video and the span check (correctly) failed the merge.
     * Scanning the part directly extracts every frame, including from
     * parts downloaded by older versions, so resume does not need to
     * re-download the audio. Timestamps are synthesized by the caller
     * (one AAC frame duration per frame), which is exact for ADTS.
     */
    private class AdtsAudioReader(private val paths: List<String>) {
        constructor(path: String) : this(listOf(path))
        // Buffered sequential scan (v1.4.9 merge speed): the old reader
        // did a seek + two reads + a fresh ByteArray for every AAC
        // frame (~340k frames for a 2 h movie). This one streams the
        // part through a 1 MB window and parses frames in place by
        // their declared lengths, so syscalls drop by orders of
        // magnitude and the only per-frame allocation is the payload
        // copy the muxer needs anyway.
        private var input: BufferedInputStream? = null
        private val fileLength = paths.sumOf { File(it).length() }
        var sampleRate = 0
            private set
        var channels = 0
            private set
        var profile = 2 // AudioObjectType, AAC LC default
            private set
        private var pending: ByteArray? = null
        private var scanned = false

        // Sliding window over the file; [windowStart] is the absolute
        // offset of window[0], [pos] the parse cursor inside it.
        private var window = ByteArray(1024 * 1024)
        private var windowStart = 0L
        private var windowLen = 0
        private var pos = 0
        private var eof = false

        /** Absolute offset of the parse cursor (merge progress). */
        val bytesConsumed: Long get() = windowStart + pos

        private fun open() {
            if (input == null) {
                input = BufferedInputStream(
                    SequenceInputStream(
                        Collections.enumeration(
                            paths.map { FileInputStream(it) }
                        )
                    ),
                    256 * 1024
                )
            }
        }

        /** Ensure at least [need] bytes are in the window from [pos],
         *  compacting/refilling as required. Returns bytes available. */
        private fun ensure(need: Int): Int {
            if (windowLen - pos >= need) return windowLen - pos
            if (need > window.size) {
                val bigger = ByteArray(need)
                System.arraycopy(window, pos, bigger, 0, windowLen - pos)
                window = bigger
                windowLen -= pos
                windowStart += pos
                pos = 0
            } else if (pos > 0) {
                System.arraycopy(window, pos, window, 0, windowLen - pos)
                windowLen -= pos
                windowStart += pos
                pos = 0
            }
            open()
            while (windowLen < need && !eof) {
                val read = input!!.read(window, windowLen, window.size - windowLen)
                if (read < 0) {
                    eof = true
                } else {
                    windowLen += read
                }
            }
            return windowLen - pos
        }

        /** True when the part is ADTS/ID3 audio (not TS, not MP4/M4A). */
        fun probe(): Boolean {
            if (fileLength < 7) return false
            if (ensure(12) < 7) return false
            if (window[pos] == 0x47.toByte()) return false // MPEG-TS sync
            if (windowLen - pos >= 8 && window[pos + 4] == 'f'.code.toByte() &&
                window[pos + 5] == 't'.code.toByte() &&
                window[pos + 6] == 'y'.code.toByte()
            ) {
                return false // MP4/M4A: extractor path
            }
            pending = readNextFrame()
            scanned = true
            return pending != null
        }

        /** Next raw AAC access unit (ADTS header stripped), or null. */
        fun nextFrame(): ByteArray? {
            if (!scanned) {
                if (!probe()) return null
            }
            val frame = pending
            pending = readNextFrame()
            return frame
        }

        fun close() {
            try {
                input?.close()
            } catch (_: Exception) {
            }
            input = null
        }

        private fun readNextFrame(): ByteArray? {
            var resyncBudget = 1_000_000L
            while (true) {
                val available = ensure(10)
                if (available < 7) return null
                // ID3v2 tag: skip header + syncsafe size (+ footer).
                if (available >= 10 &&
                    window[pos] == 'I'.code.toByte() &&
                    window[pos + 1] == 'D'.code.toByte() &&
                    window[pos + 2] == '3'.code.toByte()
                ) {
                    if ((window[pos + 6].toInt() or window[pos + 7].toInt() or
                            window[pos + 8].toInt() or window[pos + 9].toInt())
                        and 0x80 != 0
                    ) {
                        // Not a valid syncsafe size: resync below.
                        pos++
                        if (--resyncBudget < 0) return null
                        continue
                    }
                    val size = ((window[pos + 6].toInt() and 0x7F) shl 21) or
                        ((window[pos + 7].toInt() and 0x7F) shl 14) or
                        ((window[pos + 8].toInt() and 0x7F) shl 7) or
                        (window[pos + 9].toInt() and 0x7F)
                    val footer =
                        if (window[pos + 5].toInt() and 0x10 != 0) 10 else 0
                    var skip = 10 + size + footer
                    while (skip > 0) {
                        val available = ensure(minOf(skip, window.size))
                        if (available <= 0) return null
                        val step = minOf(skip, available)
                        pos += step
                        skip -= step
                    }
                    continue
                }
                val b0 = window[pos].toInt() and 0xFF
                val b1 = window[pos + 1].toInt() and 0xFF
                val sfIndex = (window[pos + 2].toInt() shr 2) and 0x0F
                val channelConfig = ((window[pos + 2].toInt() and 0x01) shl 2) or
                    ((window[pos + 3].toInt() shr 6) and 0x03)
                val frameLength = (((window[pos + 3].toInt() and 0x03) shl 11) or
                    ((window[pos + 4].toInt() and 0xFF) shl 3) or
                    ((window[pos + 5].toInt() shr 5) and 0x07))
                val headerSize = if (b1 and 0x01 == 1) 7 else 9
                if (b0 != 0xFF || (b1 and 0xF6) != 0xF0 ||
                    sfIndex >= AAC_SAMPLE_RATES.size ||
                    frameLength <= headerSize ||
                    windowStart + pos + frameLength > fileLength
                ) {
                    // Garbage / false sync: advance one byte and resync.
                    pos++
                    if (--resyncBudget < 0) return null
                    continue
                }
                if (ensure(frameLength) < frameLength) return null
                if (sampleRate == 0) {
                    sampleRate = AAC_SAMPLE_RATES[sfIndex]
                    channels = if (channelConfig in 1..7) channelConfig else 2
                    profile = ((window[pos + 2].toInt() shr 6) and 0x03) + 1
                }
                val payload = ByteArray(frameLength - headerSize)
                System.arraycopy(
                    window, pos + headerSize, payload, 0, payload.size
                )
                pos += frameLength
                return payload
            }
        }
    }


    /**
     * Probe a finished MP4: both tracks present, sane audio format,
     * first audio sample raw AAC (not ADTS-framed). Throws with the
     * exact reason; returns (hasVideo, hasAudio).
     */
    private fun verifyMuxOutput(outputPath: String): Pair<Boolean, Boolean> {
    // Verify the output container: both tracks, sane audio format,
    // and a first audio sample that is raw AAC, not ADTS-framed.
    var hasAudioTrack = false
    var hasVideoTrack = false
    val probe = MediaExtractor()
    try {
        probe.setDataSource(outputPath)
        val probeAudio = selectTrack(probe, "audio/")
        hasAudioTrack = probeAudio >= 0
        hasVideoTrack = selectTrack(probe, "video/") >= 0
        if (hasAudioTrack) {
            val format = probe.getTrackFormat(probeAudio)
            val rate = if (format.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            } else {
                0
            }
            val channels =
                if (format.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                    format.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                } else {
                    0
                }
            require(rate > 0 && channels > 0) {
                "Muxed audio format invalid: ${rate}Hz ${channels}ch"
            }
            probe.selectTrack(probeAudio)
            // Large enough to hold a whole AAC access unit, so the
            // ADTS check below is exact-cover, not a truncated-head
            // guess that could false-positive on raw AAC.
            val probeBuffer = ByteBuffer.allocateDirect(256 * 1024)
            val size = probe.readSampleData(probeBuffer, 0)
            require(size > 0) { "Muxed audio track has no readable sample" }
            val head = ByteArray(minOf(size, 256 * 1024))
            probeBuffer.position(0)
            probeBuffer.get(head)
            require(adtsFrameChain(head, size) == null) {
                "Muxed audio sample is still ADTS-framed"
            }
        }
    } finally {
        try {
            probe.release()
        } catch (_: Exception) {
        }
    }
    require(hasVideoTrack) { "Muxed file has no video track" }
    require(hasAudioTrack) { "Muxed file has no audio track" }
        return hasVideoTrack to hasAudioTrack
    }

    /**
     * Mux entry point: try the fast stream-copy muxer first (H.264 TS
     * video parts + ADTS audio parts, segment files read directly so
     * no concat copy pass), fall back to the proven MediaExtractor ->
     * MediaMuxer path on any doubt. Verification failures from the
     * fast path (audio too short etc.) propagate with exact numbers;
     * only [FastMuxUnsupported] and a failed output probe fall back.
     */
    private fun muxMp4(
        videoPath: String,
        audioPath: String,
        outputPath: String,
        videoParts: List<String>,
        audioParts: List<String>,
        onProgress: ((Int) -> Unit)? = null
    ): Map<String, Any?> {
        val fastResult = tryFastMux(
            videoParts, audioParts, outputPath, onProgress
        )
        if (fastResult != null) return fastResult
        // Slow path needs single files: concatenate segment parts
        // (buffered) into temp files, removed afterwards.
        var slowVideo = videoPath
        var slowAudio = audioPath
        val temps = mutableListOf<File>()
        try {
            if (videoParts.size > 1 ||
                (videoParts.size == 1 && videoParts[0] != videoPath)
            ) {
                slowVideo = "$outputPath.video.part"
                concatParts(videoParts, slowVideo)
                temps.add(File(slowVideo))
            }
            if (audioParts.size > 1 ||
                (audioParts.size == 1 && audioParts[0] != audioPath)
            ) {
                slowAudio = "$outputPath.audio.part"
                concatParts(audioParts, slowAudio)
                temps.add(File(slowAudio))
            }
            return muxMp4Slow(slowVideo, slowAudio, outputPath, onProgress)
        } finally {
            temps.forEach {
                try {
                    it.delete()
                } catch (_: Exception) {
                }
            }
        }
    }

    private fun concatParts(parts: List<String>, dest: String) {
        BufferedOutputStream(FileOutputStream(dest), 1024 * 1024).use { out ->
            val buffer = ByteArray(1024 * 1024)
            for (part in parts) {
                FileInputStream(part).use { input ->
                    while (true) {
                        val read = input.read(buffer)
                        if (read < 0) break
                        out.write(buffer, 0, read)
                    }
                }
            }
        }
    }

    /** Fast mux attempt; null means "use the slow path". */
    private fun tryFastMux(
        videoParts: List<String>,
        audioParts: List<String>,
        outputPath: String,
        onProgress: ((Int) -> Unit)?
    ): Map<String, Any?>? {
        // Eligibility: TS video (sync byte at packet boundaries),
        // H.264 with known dimensions and no rotation (rotation would
        // need a tkhd matrix; the slow path handles it).
        val firstVideo = videoParts.firstOrNull { File(it).length() > 0 }
            ?: return null
        try {
            FileInputStream(firstVideo).use { input ->
                val head = ByteArray(377)
                var read = 0
                while (read < head.size) {
                    val n = input.read(head, read, head.size - read)
                    if (n < 0) break
                    read += n
                }
                if (read < 189 || head[0] != 0x47.toByte() ||
                    head[188] != 0x47.toByte()
                ) {
                    return null
                }
            }
        } catch (_: Exception) {
            return null
        }
        var width = 0
        var height = 0
        val probe = MediaExtractor()
        try {
            probe.setDataSource(firstVideo)
            val track = selectTrack(probe, "video/")
            if (track < 0) return null
            val format = probe.getTrackFormat(track)
            if (format.getString(MediaFormat.KEY_MIME) !=
                MediaFormat.MIMETYPE_VIDEO_AVC
            ) {
                return null
            }
            if (format.containsKey(MediaFormat.KEY_ROTATION) &&
                format.getInteger(MediaFormat.KEY_ROTATION) != 0
            ) {
                return null
            }
            width = format.getInteger(MediaFormat.KEY_WIDTH)
            height = format.getInteger(MediaFormat.KEY_HEIGHT)
        } catch (_: Exception) {
            return null
        } finally {
            try {
                probe.release()
            } catch (_: Exception) {
            }
        }
        if (width <= 0 || height <= 0) return null
        val result = try {
            FastMp4Muxer(
                videoParts, audioParts, outputPath, width, height, onProgress
            ).mux()
        } catch (e: FastMuxUnsupported) {
            try {
                File(outputPath).delete()
            } catch (_: Exception) {
            }
            return null
        }
        // Same output probe as the slow path; a probe failure means
        // the fast output cannot be trusted, so redo it slowly.
        try {
            verifyMuxOutput(outputPath)
        } catch (_: Exception) {
            try {
                File(outputPath).delete()
            } catch (_: Exception) {
            }
            return null
        }
        return result
    }

    private fun muxMp4Slow(
        videoPath: String,
        audioPath: String,
        outputPath: String,
        onProgress: ((Int) -> Unit)? = null
    ): Map<String, Any?> {
        val videoExtractor = MediaExtractor()
        val audioExtractor = MediaExtractor()
        var muxer: MediaMuxer? = null
        var muxerStarted = false
        var adtsStripped = 0
        var audioSampleRate = 0
        var audioChannels = 0
        // Origins decided after peeking both first timestamps; per-track
        // alignment when the rendition clocks disagree by over 2 s.
        // States are built once the audio format (hence AAC frame
        // duration) is known.
        lateinit var videoState: MuxTrackState
        lateinit var audioState: MuxTrackState
        // Raw ADTS/ID3 audio parts are scanned frame-by-frame (the AAC
        // extractor stops at internal ID3 tags); TS/MP4 parts keep the
        // extractor path.
        var adtsReader: AdtsAudioReader? = null
        try {
            videoExtractor.setDataSource(videoPath)
            val videoTrack = selectTrack(videoExtractor, "video/")
            require(videoTrack >= 0) { "No video track in video part" }
            videoExtractor.selectTrack(videoTrack)
            val videoFormat = videoExtractor.getTrackFormat(videoTrack)
            val reader = AdtsAudioReader(audioPath)
            val audioFormat: MediaFormat
            if (reader.probe()) {
                adtsReader = reader
                audioFormat = MediaFormat.createAudioFormat(
                    MediaFormat.MIMETYPE_AUDIO_AAC,
                    reader.sampleRate,
                    reader.channels
                )
                val asc = synthesizeAudioSpecificConfig(
                    reader.sampleRate,
                    reader.channels,
                    reader.profile
                )
                audioFormat.setByteBuffer("csd-0", ByteBuffer.wrap(asc))
                audioFormat.setInteger(MediaFormat.KEY_IS_ADTS, 0)
                audioFormat.setInteger(MediaFormat.KEY_AAC_PROFILE, reader.profile)
            } else {
                reader.close()
                audioExtractor.setDataSource(audioPath)
                val audioTrack = selectTrack(audioExtractor, "audio/")
                require(audioTrack >= 0) { "No audio track in audio part" }
                audioExtractor.selectTrack(audioTrack)
                audioFormat = cleanAudioFormat(
                    audioExtractor.getTrackFormat(audioTrack)
                )
            }
            audioSampleRate = audioFormat.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            audioChannels = audioFormat.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
            val videoFps = if (
                videoFormat.containsKey(MediaFormat.KEY_FRAME_RATE)
            ) {
                try {
                    videoFormat.getInteger(MediaFormat.KEY_FRAME_RATE)
                } catch (_: Exception) {
                    0
                }
            } else {
                0
            }
            videoState = MuxTrackState(
                null,
                stepUs = if (videoFps > 0) 1_000_000L / videoFps else 33_333L,
                preservePts = true
            )
            audioState = MuxTrackState(
                null,
                stepUs = if (audioSampleRate > 0) {
                    1024L * 1_000_000L / audioSampleRate
                } else {
                    1L
                },
                expectedSpan = audioSampleRate > 0
            )

            val firstVideo = videoExtractor.sampleTime
            // ADTS scan path synthesizes audio timestamps from 0.
            val firstAudio = if (adtsReader != null) 0L
            else audioExtractor.sampleTime
            if (adtsReader == null && firstVideo >= 0L && firstAudio >= 0L &&
                kotlin.math.abs(firstVideo - firstAudio) <= 2_000_000L
            ) {
                val origin = minOf(firstVideo, firstAudio) - MUX_PTS_SHIFT_US
                videoState.originUs = origin
                audioState.originUs = origin
            } else {
                // Different clocks (or unknown first PTS): align each
                // track to its own start; null origin is set lazily from
                // the first real sample timestamp. Both origins carry
                // the same B-frame headroom shift, so sync is unchanged
                // and no B-frame PTS clamps at 0.
                if (firstVideo >= 0L) {
                    videoState.originUs = firstVideo - MUX_PTS_SHIFT_US
                }
                if (firstAudio >= 0L) {
                    audioState.originUs = firstAudio - MUX_PTS_SHIFT_US
                }
            }

            muxer = MediaMuxer(outputPath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            try {
                if (videoFormat.containsKey(MediaFormat.KEY_ROTATION)) {
                    muxer.setOrientationHint(
                        videoFormat.getInteger(MediaFormat.KEY_ROTATION)
                    )
                }
            } catch (_: Exception) {
            }
            val muxVideoTrack = muxer.addTrack(videoFormat)
            val muxAudioTrack = muxer.addTrack(audioFormat)
            muxer.start()
            muxerStarted = true

            var buffer = ByteBuffer.allocateDirect(4 * 1024 * 1024)
            val info = MediaCodec.BufferInfo()

            var videoDone = false
            var audioDone = false
            // Merge progress: video written-span vs container duration
            // (90%) + audio consumed (10%), reported on percent change
            // so a big-file merge shows movement instead of looking
            // stuck. Checked every 512 samples to keep overhead nil.
            val audioPartBytes = File(audioPath).length()
            val videoDurationUs = if (
                videoFormat.containsKey(MediaFormat.KEY_DURATION)
            ) {
                try {
                    videoFormat.getLong(MediaFormat.KEY_DURATION)
                } catch (_: Exception) {
                    0L
                }
            } else {
                0L
            }
            var lastProgressPercent = -1
            var samplesSinceProgress = 0
            fun reportProgress() {
                if (onProgress == null) return
                if (++samplesSinceProgress < 512) return
                samplesSinceProgress = 0
                val videoFraction = if (videoDurationUs > 0) {
                    (videoState.maxWrittenUs.toDouble() / videoDurationUs)
                        .coerceIn(0.0, 1.0)
                } else {
                    0.0
                }
                val audioFraction = if (adtsReader != null) {
                    (adtsReader.bytesConsumed.toDouble() /
                        maxOf(1L, audioPartBytes)).coerceIn(0.0, 1.0)
                } else if (videoDurationUs > 0) {
                    (audioState.maxWrittenUs.toDouble() / videoDurationUs)
                        .coerceIn(0.0, 1.0)
                } else {
                    videoFraction
                }
                val percent = ((videoFraction * 0.9 + audioFraction * 0.1) *
                    100).toInt().coerceIn(0, 99)
                if (percent != lastProgressPercent) {
                    lastProgressPercent = percent
                    onProgress(percent)
                }
            }
            var nextAdtsFrame: ByteArray? = null
            while (!videoDone || !audioDone) {
                // EOS is sampleSize < 0, NOT sampleTime < 0: an extractor
                // may report -1 PTS for every sample (raw ADTS), and the
                // old loop then never copied that track at all.
                val videoAvail = !videoDone && videoExtractor.sampleSize >= 0L
                if (!videoAvail) videoDone = true
                val audioAvail: Boolean
                val audioTime: Long
                if (adtsReader != null) {
                    if (!audioDone && nextAdtsFrame == null) {
                        nextAdtsFrame = adtsReader.nextFrame()
                        if (nextAdtsFrame == null) audioDone = true
                    }
                    audioAvail = nextAdtsFrame != null
                    audioTime = if (audioAvail) {
                        MUX_PTS_SHIFT_US + audioState.samples * audioState.stepUs
                    } else {
                        Long.MAX_VALUE
                    }
                } else {
                    audioAvail = !audioDone && audioExtractor.sampleSize >= 0L
                    if (!audioAvail) audioDone = true
                    audioTime = if (audioAvail) {
                        audioState.normalized(audioExtractor.sampleTime)
                    } else {
                        Long.MAX_VALUE
                    }
                }
                if (!videoAvail && !audioAvail) break
                // Interleave by normalized time so chunks stay in sync
                // even when the rendition clocks differ.
                val videoTime = if (videoAvail) {
                    videoState.normalized(videoExtractor.sampleTime)
                } else {
                    Long.MAX_VALUE
                }
                if (videoAvail && (!audioAvail || videoTime <= audioTime)) {
                    if (videoExtractor.sampleSize > buffer.capacity()) {
                        buffer = ByteBuffer.allocateDirect(
                            videoExtractor.sampleSize.toInt()
                        )
                    }
                    if (!copySample(
                            videoExtractor, muxer, muxVideoTrack, buffer, info,
                            videoState, audioSampleRate = 0
                        )
                    ) {
                        videoDone = true
                    }
                } else if (audioAvail && adtsReader != null) {
                    val frame = nextAdtsFrame!!
                    nextAdtsFrame = null
                    if (frame.size > buffer.capacity()) {
                        buffer = ByteBuffer.allocateDirect(frame.size)
                    }
                    buffer.clear()
                    buffer.put(frame)
                    buffer.position(0)
                    info.offset = 0
                    info.size = frame.size
                    info.presentationTimeUs = audioTime
                    info.flags = MediaCodec.BUFFER_FLAG_KEY_FRAME
                    muxer.writeSampleData(muxAudioTrack, buffer, info)
                    audioState.record(audioTime, -1L)
                    adtsStripped++
                } else if (audioAvail) {
                    if (audioExtractor.sampleSize > buffer.capacity()) {
                        buffer = ByteBuffer.allocateDirect(
                            audioExtractor.sampleSize.toInt()
                        )
                    }
                    val strippedBefore = adtsStripped
                    val copied = copySample(
                        audioExtractor, muxer, muxAudioTrack, buffer, info,
                        audioState, audioSampleRate = audioSampleRate,
                        onAdtsStripped = { adtsStripped += it }
                    )
                    if (!copied) {
                        audioDone = true
                        adtsStripped = strippedBefore
                    }
                } else {
                    break
                }
                reportProgress()
            }
            onProgress?.invoke(100)
            require(videoState.samples > 0) { "No video samples muxed" }
            require(audioState.samples > 0) { "No audio samples muxed" }
            require(
                kotlin.math.abs(
                    audioState.minWrittenUs - videoState.minWrittenUs
                ) <= 2_000_000L
            ) {
                "Audio starts at ${audioState.minWrittenUs}us, video at " +
                    "${videoState.minWrittenUs}us"
            }
            require(
                videoState.spanUs <= 10_000_000L ||
                    audioState.spanUs * 2 >= videoState.spanUs
            ) {
                "Audio too short: ${audioState.spanUs / 1_000_000}s vs " +
                    "video ${videoState.spanUs / 1_000_000}s " +
                    "(${audioState.samples} audio / " +
                    "${videoState.samples} video samples, " +
                    "rebases a${audioState.rebases}/v${videoState.rebases})"
            }
            muxer.stop()
            muxerStarted = false
        } finally {
            if (muxer != null) {
                if (muxerStarted) {
                    try {
                        muxer.stop()
                    } catch (_: Exception) {
                    }
                }
                try {
                    muxer.release()
                } catch (_: Exception) {
                }
            }
            try {
                videoExtractor.release()
            } catch (_: Exception) {
            }
            try {
                audioExtractor.release()
            } catch (_: Exception) {
            }
            adtsReader?.close()
        }
        val (hasVideoTrack, hasAudioTrack) = verifyMuxOutput(outputPath)
        return mapOf(
            "success" to true,
            "videoSamples" to videoState.samples,
            "audioSamples" to audioState.samples,
            "hasAudioTrack" to hasAudioTrack,
            "videoDurationUs" to videoState.spanUs,
            "audioDurationUs" to audioState.spanUs,
            "firstVideoUs" to videoState.minWrittenUs,
            "firstAudioUs" to audioState.minWrittenUs,
            "audioSampleRate" to audioSampleRate,
            "audioChannels" to audioChannels,
            "adtsStripped" to adtsStripped,
            "videoPtsFallback" to videoState.ptsFallback,
            "error" to null
        )
    }

    /**
     * Build the MP4 audio track format from scratch instead of passing the
     * extractor format through: keep mime/rate/channels/bitrate, force
     * is-adts=0, and set csd-0 to a validated AudioSpecificConfig. An
     * existing csd-0 is kept only when it already looks like an ASC
     * (2-5 bytes, object type 1-5/29); a longer ESDS blob has its
     * decoder-specific-info descriptor extracted; anything else is
     * synthesized from sample rate / channels (AAC LC).
     */
    private fun cleanAudioFormat(source: MediaFormat): MediaFormat {
        val mime = source.getString(MediaFormat.KEY_MIME)
            ?: MediaFormat.MIMETYPE_AUDIO_AAC
        val sampleRate = if (source.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
            source.getInteger(MediaFormat.KEY_SAMPLE_RATE)
        } else {
            44100
        }
        val channels = if (source.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
            source.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
        } else {
            2
        }
        val format = MediaFormat.createAudioFormat(mime, sampleRate, channels)
        if (source.containsKey(MediaFormat.KEY_BIT_RATE)) {
            try {
                format.setInteger(
                    MediaFormat.KEY_BIT_RATE,
                    source.getInteger(MediaFormat.KEY_BIT_RATE)
                )
            } catch (_: Exception) {
            }
        }
        if (mime == MediaFormat.MIMETYPE_AUDIO_AAC) {
            // Keep an extracted ASC only when its sampling-frequency
            // index and channel config agree with the track format
            // (SBR/HE-AAC core rate may be half the output rate); a
            // mismatched blob — e.g. a false 0x05 match inside an ESDS
            // — would decode as silence, so synthesize instead.
            val extracted = extractAudioSpecificConfig(source)
            val asc = if (extracted != null &&
                ascMatchesFormat(extracted, sampleRate, channels)
            ) {
                extracted
            } else {
                synthesizeAudioSpecificConfig(sampleRate, channels)
            }
            format.setByteBuffer("csd-0", ByteBuffer.wrap(asc))
            format.setInteger(MediaFormat.KEY_IS_ADTS, 0)
            format.setInteger(
                MediaFormat.KEY_AAC_PROFILE,
                (asc[0].toInt() shr 3) and 0x1F
            )
        }
        return format
    }

    private fun extractAudioSpecificConfig(source: MediaFormat): ByteArray? {
        if (!source.containsKey("csd-0")) return null
        val buffer = try {
            source.getByteBuffer("csd-0")
        } catch (_: Exception) {
            null
        } ?: return null
        val bytes = ByteArray(buffer.remaining())
        buffer.duplicate().get(bytes)
        if (bytes.size in 2..5) {
            val objectType = (bytes[0].toInt() shr 3) and 0x1F
            if (objectType in 1..5 || objectType == 29) return bytes
            return null
        }
        // ESDS blob: find the decoder-specific-info descriptor (tag 0x05)
        // and take its payload when it is a plausible ASC.
        var i = 0
        while (i + 2 < bytes.size) {
            if (bytes[i] == 0x05.toByte()) {
                val length = bytes[i + 1].toInt() and 0xFF
                if (length in 2..5 && i + 2 + length <= bytes.size) {
                    val asc = bytes.copyOfRange(i + 2, i + 2 + length)
                    val objectType = (asc[0].toInt() shr 3) and 0x1F
                    if (objectType in 1..5 || objectType == 29) return asc
                }
            }
            i++
        }
        return null
    }

    /** ASC sampling-frequency index / channel config vs track format. */
    private fun ascMatchesFormat(
        asc: ByteArray,
        sampleRate: Int,
        channels: Int
    ): Boolean {
        if (asc.size < 2) return false
        val rateIndex = ((asc[0].toInt() and 0x07) shl 1) or
            ((asc[1].toInt() shr 7) and 0x01)
        val ascChannels = (asc[1].toInt() shr 3) and 0x0F
        if (ascChannels != 0 && ascChannels != channels) return false
        if (rateIndex == 0x0F) return true // explicit rate follows
        if (rateIndex >= AAC_SAMPLE_RATES.size) return false
        val ascRate = AAC_SAMPLE_RATES[rateIndex]
        return ascRate == sampleRate || ascRate * 2 == sampleRate
    }

    private fun synthesizeAudioSpecificConfig(
        sampleRate: Int,
        channels: Int,
        profile: Int = 2 // AAC LC
    ): ByteArray {
        val sampleRateIndex = AAC_SAMPLE_RATES.indexOf(sampleRate)
        require(sampleRateIndex >= 0) { "Unsupported AAC sample rate $sampleRate" }
        require(channels in 1..7) { "Unsupported AAC channel count $channels" }
        return byteArrayOf(
            ((profile shl 3) or (sampleRateIndex shr 1)).toByte(),
            (((sampleRateIndex and 1) shl 7) or (channels shl 3)).toByte()
        )
    }

    private fun selectTrack(extractor: MediaExtractor, mimePrefix: String): Int {
        for (i in 0 until extractor.trackCount) {
            val mime = extractor.getTrackFormat(i).getString(MediaFormat.KEY_MIME)
            if (mime != null && mime.startsWith(mimePrefix)) return i
        }
        return -1
    }

    /**
     * Parse the first [size] bytes of [buffer] (or of [head] when given) as
     * an exact-cover chain of ADTS frames. Returns (offset, headerSize,
     * frameLength) triples, or null when the sample is not ADTS-framed.
     * Exact cover makes a false positive on raw AAC negligible.
     */
    private fun adtsFrameChain(
        head: ByteArray,
        sampleSize: Int
    ): List<Triple<Int, Int, Int>>? {
        if (sampleSize < 7 || head.size < minOf(sampleSize, 7)) return null
        // Only a sample fully visible in [head] can be proven exact-cover;
        // the probe path passes a truncated head with the real size, and
        // a single-frame sample is proven by its frame length alone.
        val frames = mutableListOf<Triple<Int, Int, Int>>()
        var offset = 0
        while (offset < sampleSize) {
            if (offset + 7 > head.size) {
                // Chain continues past the visible head. Only flag it
                // when at least two full frames already parsed inside
                // the head — a single sync-like raw AAC frame whose
                // length field happens to land past the head must not
                // false-positive the output probe.
                return if (frames.size >= 2 && offset < sampleSize) {
                    frames
                } else {
                    null
                }
            }
            val b0 = head[offset].toInt() and 0xFF
            val b1 = head[offset + 1].toInt() and 0xFF
            if (b0 != 0xFF || (b1 and 0xF6) != 0xF0) return null
            val headerSize = if (b1 and 0x01 == 1) 7 else 9
            val frameLength = (((head[offset + 3].toInt() and 0x03) shl 11) or
                ((head[offset + 4].toInt() and 0xFF) shl 3) or
                ((head[offset + 5].toInt() and 0xFF) shr 5))
            if (frameLength <= headerSize || offset + frameLength > sampleSize) {
                return null
            }
            frames.add(Triple(offset, headerSize, frameLength))
            offset += frameLength
        }
        return if (frames.isEmpty()) null else frames
    }

    /**
     * Copy one extractor sample to the muxer with normalized, strictly
     * monotonic timestamps. Audio samples ([audioSampleRate] > 0) that
     * are ADTS-framed are split into raw AAC frames, each stamped one
     * AAC frame duration (1024 samples) after the previous. Returns
     * false at end of stream. Write errors propagate (never swallowed).
     */
    private fun copySample(
        extractor: MediaExtractor,
        muxer: MediaMuxer,
        muxTrack: Int,
        buffer: ByteBuffer,
        info: MediaCodec.BufferInfo,
        state: MuxTrackState,
        audioSampleRate: Int,
        onAdtsStripped: ((Int) -> Unit)? = null
    ): Boolean {
        // Capture PTS before reading: sampleTime is only guaranteed to
        // describe the current sample until advance().
        val rawTimeUs = extractor.sampleTime
        buffer.clear()
        val size = extractor.readSampleData(buffer, 0)
        if (size < 0) return false
        val baseTimeUs = state.normalized(rawTimeUs)
        val flags = if (
            extractor.sampleFlags and MediaExtractor.SAMPLE_FLAG_SYNC != 0
        ) {
            MediaCodec.BUFFER_FLAG_KEY_FRAME
        } else {
            0
        }
        val frames = if (audioSampleRate > 0 && size >= 7 &&
            (buffer.get(0).toInt() and 0xFF) == 0xFF &&
            (buffer.get(1).toInt() and 0xF6) == 0xF0
        ) {
            // Only ADTS-looking samples pay for a full copy + chain parse;
            // raw AAC samples (the common MP4/M4A case) skip it.
            val head = ByteArray(size)
            buffer.position(0)
            buffer.get(head)
            adtsFrameChain(head, size)
        } else {
            null
        }
        if (frames == null) {
            info.offset = 0
            info.size = size
            info.presentationTimeUs = baseTimeUs
            info.flags = flags
            buffer.position(0)
            var writtenUs = baseTimeUs
            try {
                muxer.writeSampleData(muxTrack, buffer, info)
            } catch (e: IllegalArgumentException) {
                // A muxer that rejects B-frame (non-monotonic) PTS:
                // fall back to monotonic timestamps for the rest of
                // the track rather than failing the whole merge. The
                // result map flags it so a screenshot can show it.
                if (!state.preservePts) throw e
                state.preservePts = false
                state.ptsFallback = true
                writtenUs = maxOf(baseTimeUs, state.lastUs + state.stepUs)
                info.presentationTimeUs = writtenUs
                buffer.position(0)
                muxer.writeSampleData(muxTrack, buffer, info)
            }
            state.record(writtenUs, rawTimeUs)
        } else {
            val frameDurationUs = 1024L * 1_000_000L / audioSampleRate
            frames.forEachIndexed { index, (offset, headerSize, frameLength) ->
                var timeUs = baseTimeUs + index * frameDurationUs
                if (timeUs <= state.lastUs) timeUs = state.lastUs + frameDurationUs
                info.offset = offset + headerSize
                info.size = frameLength - headerSize
                info.presentationTimeUs = timeUs
                info.flags = flags
                // The chain parse above advanced the buffer position;
                // writeSampleData offsets are from the buffer start.
                buffer.position(0)
                muxer.writeSampleData(muxTrack, buffer, info)
                state.record(timeUs, rawTimeUs)
            }
            onAdtsStripped?.invoke(frames.size)
        }
        extractor.advance()
        return true
    }

    // -----------------------------------------------------------------
    // Publishing completed files to public Download/SSDM (v1.5.2)
    //
    // Completed files used to live only in the app-specific external
    // dir, which MediaStore does not index: galleries/other players
    // (incl. SS Player, listing MediaStore.Video) never saw them.
    // Now the finished file is stream-copied (256 KB buffer, never
    // loaded into memory — 5-6 GB safe) into MediaStore.Downloads
    // with RELATIVE_PATH Download/SSDM and the real MIME type.
    // Downloads is deliberate: MediaStore.Video rejects a Download/
    // relative path (only DCIM/Movies/Pictures), while a video/* row
    // inserted via Downloads still gets media_type=video, so
    // MediaStore.Video queries DO return it from Download/SSDM.
    // IS_PENDING keeps the half-copied file invisible to other apps
    // until the copy is verified complete. Any failure deletes the
    // partial public row/file and reports the exact error; Dart then
    // keeps the app-dir copy and the item stays Completed.
    // -----------------------------------------------------------------

    private fun runPublish(
        id: String?,
        path: String,
        fileName: String,
        mimeType: String,
        relativePath: String,
        result: MethodChannel.Result
    ) {
        Thread {
            val outcome: Map<String, Any?> = try {
                publishToDownloads(id, path, fileName, mimeType, relativePath)
            } catch (e: Exception) {
                mapOf(
                    "success" to false,
                    "error" to (e.message ?: e.javaClass.simpleName)
                )
            }
            runOnUiThread { result.success(outcome) }
        }.start()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != PUBLISH_PERMISSION_REQUEST) return
        val pending = pendingPublish ?: return
        pendingPublish = null
        if (grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        ) {
            runPublish(
                pending.id, pending.path, pending.fileName,
                pending.mimeType, pending.relativePath, pending.result
            )
        } else {
            pending.result.success(
                mapOf(
                    "success" to false,
                    "error" to "Storage permission denied; file kept " +
                        "in the app folder"
                )
            )
        }
    }

    /** Stream-copy [source] into [write], reporting percent progress
     * (throttled to whole-percent changes). Returns bytes copied. */
    private fun streamCopyWithProgress(
        source: File,
        write: (ByteArray, Int) -> Unit,
        onProgress: (Int) -> Unit
    ): Long {
        val total = source.length()
        var copied = 0L
        var lastPercent = -1
        val buffer = ByteArray(256 * 1024)
        BufferedInputStream(FileInputStream(source), 256 * 1024).use { input ->
            while (true) {
                val read = input.read(buffer)
                if (read < 0) break
                if (read == 0) continue
                write(buffer, read)
                copied += read
                if (total > 0) {
                    val percent = (copied * 100 / total).toInt()
                        .coerceIn(0, 100)
                    if (percent != lastPercent) {
                        lastPercent = percent
                        onProgress(percent)
                    }
                }
            }
        }
        onProgress(100)
        return copied
    }

    private fun publishProgress(id: String?, percent: Int) {
        runOnUiThread {
            systemChannel?.invokeMethod(
                "publishProgress",
                mapOf("id" to id, "percent" to percent)
            )
        }
    }

    private fun publishToDownloads(
        id: String?,
        path: String,
        fileName: String,
        mimeType: String,
        relativePath: String
    ): Map<String, Any?> {
        val source = File(path)
        if (!source.isFile || source.length() <= 0L) {
            return mapOf(
                "success" to false,
                "error" to "Completed file is missing from the app folder"
            )
        }
        return if (Build.VERSION.SDK_INT >= 29) {
            publishViaMediaStore(id, source, fileName, mimeType, relativePath)
        } else {
            publishViaPublicDir(id, source, fileName, mimeType, relativePath)
        }
    }

    private fun publishViaMediaStore(
        id: String?,
        source: File,
        fileName: String,
        mimeType: String,
        relativePath: String
    ): Map<String, Any?> {
        val resolver = contentResolver
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, fileName)
            put(MediaStore.MediaColumns.MIME_TYPE, mimeType)
            put(MediaStore.MediaColumns.RELATIVE_PATH, relativePath)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val uri = resolver.insert(
            MediaStore.Downloads.EXTERNAL_CONTENT_URI, values
        ) ?: return mapOf(
            "success" to false,
            "error" to "MediaStore refused the file (no URI)"
        )
        try {
            val output = resolver.openOutputStream(uri, "w")
                ?: throw IllegalStateException(
                    "Could not open the Downloads file for writing"
                )
            val copied = output.use { out ->
                streamCopyWithProgress(
                    source,
                    { buffer, count -> out.write(buffer, 0, count) }
                ) { percent -> publishProgress(id, percent) }
            }
            if (copied != source.length()) {
                throw IllegalStateException(
                    "Saved copy is incomplete ($copied of " +
                        "${source.length()} bytes)"
                )
            }
            val done = ContentValues().apply {
                put(MediaStore.MediaColumns.IS_PENDING, 0)
            }
            if (resolver.update(uri, done, null, null) <= 0) {
                throw IllegalStateException(
                    "MediaStore did not publish the finished file"
                )
            }
            // Read back the name MediaStore really used (it
            // de-duplicates collisions) and the recorded size.
            var actualName = fileName
            var actualRelative = relativePath
            var recordedSize = copied
            try {
                resolver.query(
                    uri,
                    arrayOf(
                        MediaStore.MediaColumns.DISPLAY_NAME,
                        MediaStore.MediaColumns.RELATIVE_PATH,
                        MediaStore.MediaColumns.SIZE
                    ),
                    null, null, null
                )?.use { cursor ->
                    if (cursor.moveToFirst()) {
                        cursor.getString(0)?.let { actualName = it }
                        cursor.getString(1)?.let {
                            actualRelative = it.trim('/')
                        }
                        val size = cursor.getLong(2)
                        if (size > 0) recordedSize = size
                    }
                }
            } catch (_: Exception) {
                // Read-back is best-effort; the copy already verified.
            }
            if (recordedSize != copied) {
                throw IllegalStateException(
                    "Saved copy size mismatch ($recordedSize of " +
                        "$copied bytes)"
                )
            }
            return mapOf(
                "success" to true,
                "uri" to uri.toString(),
                "fileName" to actualName,
                "displayPath" to "$actualRelative/$actualName",
                "sizeBytes" to copied
            )
        } catch (e: Exception) {
            // Never leave a half-copied public file behind.
            try {
                resolver.delete(uri, null, null)
            } catch (_: Exception) {
            }
            return mapOf(
                "success" to false,
                "error" to (e.message ?: e.javaClass.simpleName)
            )
        }
    }

    /** API <29: copy into the public Downloads/SSDM directory and let
     * MediaScanner index it, so media libraries see it too. */
    private fun publishViaPublicDir(
        id: String?,
        source: File,
        fileName: String,
        mimeType: String,
        relativePath: String
    ): Map<String, Any?> {
        @Suppress("DEPRECATION")
        val downloads = Environment.getExternalStoragePublicDirectory(
            Environment.DIRECTORY_DOWNLOADS
        )
        val sub = relativePath.removePrefix("Download/").trim('/')
            .ifEmpty { "SSDM" }
        val dir = File(downloads, sub)
        if (!dir.exists() && !dir.mkdirs()) {
            return mapOf(
                "success" to false,
                "error" to "Could not create ${dir.absolutePath}"
            )
        }
        var dest = File(dir, fileName)
        if (dest.exists()) {
            val dot = fileName.lastIndexOf('.')
            val stem = if (dot > 0) fileName.substring(0, dot) else fileName
            val ext = if (dot > 0) fileName.substring(dot) else ""
            var i = 1
            while (dest.exists()) {
                dest = File(dir, "$stem ($i)$ext")
                i++
            }
        }
        try {
            val copied = BufferedOutputStream(
                FileOutputStream(dest), 256 * 1024
            ).use { out ->
                streamCopyWithProgress(
                    source,
                    { buffer, count -> out.write(buffer, 0, count) }
                ) { percent -> publishProgress(id, percent) }
            }
            if (copied != source.length() || dest.length() != copied) {
                throw IllegalStateException(
                    "Saved copy is incomplete ($copied of " +
                        "${source.length()} bytes)"
                )
            }
            // Index it: without the scan, MediaStore.Video/Audio
            // queries on old Android would not list the file.
            val latch = CountDownLatch(1)
            var scannedUri: Uri? = null
            MediaScannerConnection.scanFile(
                this,
                arrayOf(dest.absolutePath),
                arrayOf(mimeType)
            ) { _, uri ->
                scannedUri = uri
                latch.countDown()
            }
            latch.await(15, TimeUnit.SECONDS)
            return mapOf(
                "success" to true,
                "uri" to (scannedUri ?: Uri.fromFile(dest)).toString(),
                "fileName" to dest.name,
                "displayPath" to dest.absolutePath,
                "sizeBytes" to copied
            )
        } catch (e: Exception) {
            try {
                dest.delete()
            } catch (_: Exception) {
            }
            return mapOf(
                "success" to false,
                "error" to (e.message ?: e.javaClass.simpleName)
            )
        }
    }

    /** Open a published file with the system chooser (any player,
     * SS Player included) through its content URI. */
    private fun openPublished(
        uriText: String?,
        mimeType: String?,
        title: String?
    ): Boolean {
        if (uriText.isNullOrEmpty()) return false
        return try {
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(
                    Uri.parse(uriText),
                    mimeType?.takeIf { it.isNotEmpty() } ?: "*/*"
                )
                addFlags(
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or
                        Intent.FLAG_ACTIVITY_NEW_TASK
                )
            }
            val chooser = Intent.createChooser(intent, title).apply {
                addFlags(
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or
                        Intent.FLAG_ACTIVITY_NEW_TASK
                )
            }
            startActivity(chooser)
            true
        } catch (e: Exception) {
            false
        }
    }

    private fun deletePublished(uriText: String?): Boolean {
        if (uriText.isNullOrEmpty()) return false
        return try {
            val uri = Uri.parse(uriText)
            if (uri.scheme == "file") {
                val file = File(uri.path ?: return false)
                val deleted = !file.exists() || file.delete()
                if (deleted) {
                    MediaScannerConnection.scanFile(
                        this, arrayOf(file.absolutePath), null, null
                    )
                }
                deleted
            } else {
                contentResolver.delete(uri, null, null) > 0
            }
        } catch (e: Exception) {
            false
        }
    }

    private fun publishedExists(uriText: String?): Boolean {
        if (uriText.isNullOrEmpty()) return false
        return try {
            val uri = Uri.parse(uriText)
            if (uri.scheme == "file") {
                File(uri.path ?: return false).isFile
            } else {
                contentResolver.openFileDescriptor(uri, "r")?.use { true }
                    ?: false
            }
        } catch (e: Exception) {
            false
        }
    }

    /** Streamed SHA-256 of a published file (content or file URI). */
    private fun sha256Uri(uriText: String?): String? {
        if (uriText.isNullOrEmpty()) return null
        return try {
            val uri = Uri.parse(uriText)
            val input = if (uri.scheme == "file") {
                FileInputStream(File(uri.path ?: return null))
            } else {
                contentResolver.openInputStream(uri) ?: return null
            }
            val digest = MessageDigest.getInstance("SHA-256")
            BufferedInputStream(input, 256 * 1024).use { stream ->
                val buffer = ByteArray(256 * 1024)
                while (true) {
                    val read = stream.read(buffer)
                    if (read < 0) break
                    if (read > 0) digest.update(buffer, 0, read)
                }
            }
            digest.digest().joinToString("") { "%02x".format(it) }
        } catch (e: Exception) {
            null
        }
    }

    private fun downloadServiceIntent(action: String, text: String, percent: Int): Intent {
        return Intent(this, DownloadService::class.java).apply {
            this.action = action
            putExtra(DownloadService.EXTRA_TEXT, text)
            putExtra(DownloadService.EXTRA_PERCENT, percent)
        }
    }

    private fun startDownloadService(text: String, percent: Int): Boolean {
        return try {
            val intent = downloadServiceIntent(
                DownloadService.ACTION_START, text, percent
            )
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(intent)
            } else {
                startService(intent)
            }
            true
        } catch (e: Exception) {
            false
        }
    }

    private fun updateDownloadService(text: String, percent: Int): Boolean {
        return try {
            // Plain startService is fine: the service is already foreground.
            startService(
                downloadServiceIntent(DownloadService.ACTION_UPDATE, text, percent)
            )
            true
        } catch (e: Exception) {
            false
        }
    }

    private fun stopDownloadService(): Boolean {
        return try {
            startService(
                downloadServiceIntent(DownloadService.ACTION_STOP, "", -1)
            )
            true
        } catch (e: Exception) {
            // Service may not be running; make sure it is stopped anyway.
            try {
                stopService(Intent(this, DownloadService::class.java))
            } catch (_: Exception) {
            }
            false
        }
    }

    /** Returns true if POST_NOTIFICATIONS is already granted (or not
     * required); otherwise fires the runtime request and returns false. */
    private fun requestNotificationPermission(): Boolean {
        if (Build.VERSION.SDK_INT < 33) return true
        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            return true
        }
        return try {
            requestPermissions(
                arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1001
            )
            false
        } catch (e: Exception) {
            false
        }
    }

    /** Available bytes on the filesystem holding [path], or -1 if unknown. */
    private fun freeSpaceBytes(path: String?): Long {
        if (path.isNullOrEmpty()) return -1L
        return try {
            StatFs(path).availableBytes
        } catch (e: Exception) {
            -1L
        }
    }

    private fun isWifiConnected(): Boolean {
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        val network = cm.activeNetwork ?: return false
        val caps = cm.getNetworkCapabilities(network) ?: return false
        return caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val text = extractSharedText(intent)
        if (text != null) {
            if (this is ShareActivity) activeShareActivity = this
            // Notify Dart side so it can open the popup immediately.
            // Not kept in sharedText: already delivered, so the
            // getSharedText fallback must not deliver it again.
            sharedText = null
            channel?.invokeMethod("onSharedText", text)
        }
    }

    private fun extractSharedText(intent: Intent?): String? {
        if (intent == null) return null
        if (intent.action == Intent.ACTION_SEND && intent.type == "text/plain") {
            return intent.getStringExtra(Intent.EXTRA_TEXT)
        }
        return null
    }
}

/**
 * Translucent share target: Share -> SSDM shows only the download
 * popup over the sharing app (never the main UI). Choosing a
 * quality starts the download in the background and returns.
 */
class ShareActivity : MainActivity() {
    // Transparent Flutter surface so the sharing app (e.g. YouTube)
    // stays visible behind the popup instead of a black screen.
    override fun getBackgroundMode(): BackgroundMode =
        BackgroundMode.transparent

    override fun getInitialRoute(): String {
        val text = intent?.getStringExtra(Intent.EXTRA_TEXT) ?: ""
        return "/share?text=" + Uri.encode(text)
    }
}

/**
 * Foreground service that keeps the process (and CPU, via a partial wake
 * lock) alive while downloads run in the background, so multi-GB downloads
 * are not killed when the app is swiped away or the screen turns off.
 * Note: Android 14+ limits dataSync foreground services to ~6 hours per
 * day; after that the system stops the service (downloads then rely on
 * resume). The download engine itself stays in Dart.
 */
class DownloadService : Service() {
    private var wakeLock: PowerManager.WakeLock? = null
    private var foreground = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val text = intent?.getStringExtra(EXTRA_TEXT) ?: "Downloading…"
        val percent = intent?.getIntExtra(EXTRA_PERCENT, -1) ?: -1
        when (intent?.action) {
            ACTION_STOP -> {
                stopForegroundCompat()
                stopSelf()
                return START_NOT_STICKY
            }
            ACTION_UPDATE -> {
                if (foreground) {
                    val nm = getSystemService(Context.NOTIFICATION_SERVICE)
                        as NotificationManager
                    nm.notify(NOTIFICATION_ID, buildNotification(text, percent))
                } else {
                    startForegroundCompat(text, percent)
                }
            }
            else -> startForegroundCompat(text, percent)
        }
        return START_STICKY
    }

    override fun onDestroy() {
        releaseWakeLock()
        foreground = false
        super.onDestroy()
    }

    // Android 15+: called when the dataSync foreground-service time budget
    // runs out; the service must stop promptly.
    override fun onTimeout(startId: Int, fgsType: Int) {
        stopForegroundCompat()
        stopSelf(startId)
    }

    private fun startForegroundCompat(text: String, percent: Int) {
        createChannel()
        acquireWakeLock()
        val notification = buildNotification(text, percent)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
        foreground = true
    }

    private fun stopForegroundCompat() {
        releaseWakeLock()
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                stopForeground(STOP_FOREGROUND_REMOVE)
            } else {
                @Suppress("DEPRECATION")
                stopForeground(true)
            }
        } catch (_: Exception) {
        }
        foreground = false
    }

    private fun createChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val nm = getSystemService(Context.NOTIFICATION_SERVICE)
            as NotificationManager
        if (nm.getNotificationChannel(CHANNEL_ID) == null) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                "Downloads",
                NotificationManager.IMPORTANCE_LOW
            )
            channel.description = "Download progress"
            channel.setShowBadge(false)
            nm.createNotificationChannel(channel)
        }
    }

    private fun buildNotification(text: String, percent: Int): Notification {
        val openIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or
                Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        var pendingFlags = PendingIntent.FLAG_UPDATE_CURRENT
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            pendingFlags = pendingFlags or PendingIntent.FLAG_IMMUTABLE
        }
        val pending = PendingIntent.getActivity(
            this, 0, openIntent, pendingFlags
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        builder
            .setContentTitle("SS Download Manager")
            .setContentText(text)
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setContentIntent(pending)
        if (percent in 0..100) {
            builder.setProgress(100, percent, false)
        } else {
            builder.setProgress(0, 0, true)
        }
        return builder.build()
    }

    private fun acquireWakeLock() {
        if (wakeLock?.isHeld == true) return
        try {
            val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock = pm.newWakeLock(
                PowerManager.PARTIAL_WAKE_LOCK,
                "SSDM:DownloadService"
            ).apply {
                setReferenceCounted(false)
                acquire()
            }
        } catch (_: Exception) {
        }
    }

    private fun releaseWakeLock() {
        try {
            if (wakeLock?.isHeld == true) wakeLock?.release()
        } catch (_: Exception) {
        }
        wakeLock = null
    }

    companion object {
        const val ACTION_START = "com.sajibsarder.ss_download_manager.START"
        const val ACTION_UPDATE = "com.sajibsarder.ss_download_manager.UPDATE"
        const val ACTION_STOP = "com.sajibsarder.ss_download_manager.STOP"
        const val EXTRA_TEXT = "text"
        const val EXTRA_PERCENT = "percent"
        private const val CHANNEL_ID = "downloads"
        private const val NOTIFICATION_ID = 48765
    }
}

/**
 * NewPipeExtractor [Downloader] backed by [HttpURLConnection].
 * Carries the user's captured YouTube cookies (when set) on
 * youtube/google hosts so bot-walled videos can be extracted as the
 * signed-in user. Cookie values are never logged.
 */
private class SsdmDownloader : Downloader() {
    @Volatile
    var cookies: String? = null

    override fun execute(request: Request): Response {
        val connection = URL(request.url()).openConnection() as HttpURLConnection
        try {
            connection.requestMethod = request.httpMethod()
            connection.connectTimeout = 30000
            connection.readTimeout = 30000
            connection.instanceFollowRedirects = true
            var hasUserAgent = false
            var hasCookie = false
            for ((name, values) in request.headers()) {
                if (name.equals("User-Agent", ignoreCase = true)) {
                    hasUserAgent = true
                }
                if (name.equals("Cookie", ignoreCase = true)) {
                    hasCookie = true
                }
                for (value in values) {
                    connection.addRequestProperty(name, value)
                }
            }
            if (!hasUserAgent) {
                connection.setRequestProperty(
                    "User-Agent",
                    "Mozilla/5.0 (Linux; Android 14; Pixel 8) " +
                        "AppleWebKit/537.36 (KHTML, like Gecko) " +
                        "Chrome/124.0 Mobile Safari/537.36"
                )
            }
            val sessionCookies = cookies
            val host = connection.url.host.lowercase()
            if (!hasCookie && sessionCookies != null &&
                (host.contains("youtube.com") || host.contains("google.com") ||
                    host.contains("googlevideo.com"))
            ) {
                connection.setRequestProperty("Cookie", sessionCookies)
            }
            val data = request.dataToSend()
            if (data != null && data.isNotEmpty()) {
                connection.doOutput = true
                connection.outputStream.use { it.write(data) }
            }
            val code = connection.responseCode
            val stream = try {
                connection.inputStream
            } catch (e: Exception) {
                connection.errorStream
            }
            val body = stream?.bufferedReader(Charsets.UTF_8)?.use {
                it.readText()
            } ?: ""
            val headers = HashMap<String, List<String>>()
            for ((name, values) in connection.headerFields) {
                if (name != null) headers[name] = values
            }
            return Response(
                code,
                connection.responseMessage ?: "",
                headers,
                body,
                connection.url.toString()
            )
        } finally {
            connection.disconnect()
        }
    }
}

private val ssdmDownloader = SsdmDownloader()
private var newPipeInitialized = false

/**
 * Extract YouTube streams with NewPipeExtractor. Returns a channel map
 * {title, duration, hlsUrl, videoStreams, audioStreams} or null on any
 * failure (caller falls back to InnerTube adaptive formats).
 */
private fun extractYouTube(url: String, cookies: String?): Map<String, Any?>? {
    ssdmDownloader.cookies = cookies
    synchronized(ssdmDownloader) {
        if (!newPipeInitialized) {
            NewPipe.init(ssdmDownloader)
            newPipeInitialized = true
        }
    }
    val extractor = ServiceList.YouTube.getStreamExtractor(url)
    extractor.fetchPage()

    fun videoMap(stream: VideoStream): Map<String, Any?> = mapOf(
        "url" to stream.url,
        "height" to stream.height,
        "bitrate" to stream.bitrate,
        "fps" to stream.fps,
        "format" to stream.format?.name,
        "codec" to stream.codec,
        "isVideoOnly" to stream.isVideoOnly,
        "resolution" to stream.resolution
    )

    fun audioMap(stream: AudioStream): Map<String, Any?> = mapOf(
        "url" to stream.url,
        "bitrate" to stream.averageBitrate,
        "format" to stream.format?.name,
        "codec" to stream.codec
    )

    val videos = LinkedHashMap<String, Map<String, Any?>>()
    for (stream in extractor.videoOnlyStreams) {
        val u = stream.url
        if (!u.isNullOrEmpty()) videos[u] = videoMap(stream)
    }
    for (stream in extractor.videoStreams) {
        val u = stream.url
        if (!u.isNullOrEmpty()) videos[u] = videoMap(stream)
    }
    val audios = extractor.audioStreams
        .filter { !it.url.isNullOrEmpty() }
        .map { audioMap(it) }
    val hlsUrl = try {
        extractor.hlsUrl
    } catch (e: Exception) {
        null
    }
    if (videos.isEmpty() && audios.isEmpty() && hlsUrl.isNullOrEmpty()) {
        return null
    }
    return mapOf(
        "title" to extractor.name,
        "duration" to extractor.length,
        "hlsUrl" to hlsUrl,
        "videoStreams" to videos.values.toList(),
        "audioStreams" to audios
    )

}

private val AAC_SAMPLE_RATES = intArrayOf(
    96000, 88200, 64000, 48000, 44100, 32000,
    24000, 22050, 16000, 12000, 11025, 8000, 7350
)
