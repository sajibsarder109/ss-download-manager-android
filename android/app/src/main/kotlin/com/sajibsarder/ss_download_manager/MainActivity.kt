package com.sajibsarder.ss_download_manager

import android.content.Context
import android.content.Intent
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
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
