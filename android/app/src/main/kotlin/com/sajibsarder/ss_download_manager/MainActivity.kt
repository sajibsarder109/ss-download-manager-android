package com.sajibsarder.ss_download_manager

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.os.StatFs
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
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.nio.ByteBuffer

class MainActivity : FlutterActivity() {
    private var sharedText: String? = null
    private var channel: MethodChannel? = null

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
                else -> result.notImplemented()
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "ssdm/system")
            .setMethodCallHandler { call, result ->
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
                    "muxMp4" -> {
                        val video = call.argument<String>("video")
                        val audio = call.argument<String>("audio")
                        val output = call.argument<String>("output")
                        if (video == null || audio == null || output == null) {
                            result.success(false)
                        } else {
                            // Muxing is file I/O + sample copying: keep it
                            // off the UI thread, answer back on it.
                            Thread {
                                val ok = try {
                                    muxMp4(video, audio, output)
                                    true
                                } catch (e: Exception) {
                                    try {
                                        File(output).delete()
                                    } catch (_: Exception) {
                                    }
                                    false
                                }
                                runOnUiThread { result.success(ok) }
                            }.start()
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    /**
     * Mux the video track of [videoPath] and the audio track of [audioPath]
     * into a single MP4 at [outputPath] (YouTube adaptive streams are
     * separate video-only + audio-only files). Throws on any failure; the
     * caller deletes the partial output and falls back to video-only.
     */
    private fun muxMp4(videoPath: String, audioPath: String, outputPath: String) {
        val videoExtractor = MediaExtractor()
        val audioExtractor = MediaExtractor()
        var muxer: MediaMuxer? = null
        var muxerStarted = false
        try {
            videoExtractor.setDataSource(videoPath)
            audioExtractor.setDataSource(audioPath)
            val videoTrack = selectTrack(videoExtractor, "video/")
            val audioTrack = selectTrack(audioExtractor, "audio/")
            require(videoTrack >= 0) { "No video track in $videoPath" }
            require(audioTrack >= 0) { "No audio track in $audioPath" }
            videoExtractor.selectTrack(videoTrack)
            audioExtractor.selectTrack(audioTrack)
            val videoFormat = videoExtractor.getTrackFormat(videoTrack)
            val audioFormat = audioExtractor.getTrackFormat(audioTrack)

            muxer = MediaMuxer(outputPath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            // Preserve portrait/landscape rotation when the source declares it.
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

            var bufferSize = 1024 * 1024
            for (format in listOf(videoFormat, audioFormat)) {
                try {
                    if (format.containsKey(MediaFormat.KEY_MAX_INPUT_SIZE)) {
                        bufferSize = maxOf(
                            bufferSize,
                            format.getInteger(MediaFormat.KEY_MAX_INPUT_SIZE)
                        )
                    }
                } catch (_: Exception) {
                }
            }
            val buffer = ByteBuffer.allocate(bufferSize)
            val info = MediaCodec.BufferInfo()

            // Copy samples interleaved by presentation time so the output
            // stays seekable and audio/video remain in sync.
            var videoDone = false
            var audioDone = false
            while (!videoDone || !audioDone) {
                val videoTime = if (videoDone) Long.MAX_VALUE else videoExtractor.sampleTime
                val audioTime = if (audioDone) Long.MAX_VALUE else audioExtractor.sampleTime
                if (videoTime < 0L && audioTime < 0L) break
                if (!videoDone && (audioDone || (videoTime >= 0L && videoTime <= audioTime))) {
                    videoDone = !copySample(videoExtractor, muxer, muxVideoTrack, buffer, info)
                } else {
                    audioDone = !copySample(audioExtractor, muxer, muxAudioTrack, buffer, info)
                }
            }
            // Stop outside the finally so a failure here propagates and the
            // caller falls back instead of keeping a possibly invalid MP4.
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
        }
    }

    private fun selectTrack(extractor: MediaExtractor, mimePrefix: String): Int {
        for (i in 0 until extractor.trackCount) {
            val mime = extractor.getTrackFormat(i).getString(MediaFormat.KEY_MIME)
            if (mime != null && mime.startsWith(mimePrefix)) return i
        }
        return -1
    }

    /** Copy one sample; returns false when the extractor is at end of stream. */
    private fun copySample(
        extractor: MediaExtractor,
        muxer: MediaMuxer,
        muxTrack: Int,
        buffer: ByteBuffer,
        info: MediaCodec.BufferInfo
    ): Boolean {
        buffer.clear()
        val size = extractor.readSampleData(buffer, 0)
        if (size < 0) return false
        info.offset = 0
        info.size = size
        val time = extractor.sampleTime
        info.presentationTimeUs = if (time < 0L) 0L else time
        info.flags = if (
            extractor.sampleFlags and MediaExtractor.SAMPLE_FLAG_SYNC != 0
        ) {
            MediaCodec.BUFFER_FLAG_KEY_FRAME
        } else {
            0
        }
        muxer.writeSampleData(muxTrack, buffer, info)
        extractor.advance()
        return true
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
            sharedText = text
            // Notify Dart side so it can open the Add dialog immediately.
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
