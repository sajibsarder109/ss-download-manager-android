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
                                    muxMp4(video, audio, output)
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
    }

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
    private class MuxTrackState(var originUs: Long?) {
        var lastUs = -1L
        var firstWrittenUs = -1L
        var lastWrittenUs = -1L
        var samples = 0

        /** Normalized presentation time for a raw extractor timestamp. */
        fun normalized(rawUs: Long): Long {
            if (rawUs < 0L) return if (lastUs < 0L) 0L else lastUs + 1L
            val origin = originUs ?: rawUs.also { originUs = it }
            var timeUs = maxOf(0L, rawUs - origin)
            if (timeUs <= lastUs) timeUs = lastUs + 1L
            return timeUs
        }

        fun record(timeUs: Long) {
            if (firstWrittenUs < 0L) firstWrittenUs = timeUs
            lastWrittenUs = timeUs
            lastUs = timeUs
            samples++
        }

        val spanUs: Long
            get() = if (firstWrittenUs < 0L) 0L
            else maxOf(0L, lastWrittenUs - firstWrittenUs)
    }

    private fun muxMp4(
        videoPath: String,
        audioPath: String,
        outputPath: String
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
        val videoState = MuxTrackState(null)
        val audioState = MuxTrackState(null)
        try {
            videoExtractor.setDataSource(videoPath)
            audioExtractor.setDataSource(audioPath)
            val videoTrack = selectTrack(videoExtractor, "video/")
            val audioTrack = selectTrack(audioExtractor, "audio/")
            require(videoTrack >= 0) { "No video track in video part" }
            require(audioTrack >= 0) { "No audio track in audio part" }
            videoExtractor.selectTrack(videoTrack)
            audioExtractor.selectTrack(audioTrack)
            val videoFormat = videoExtractor.getTrackFormat(videoTrack)
            val rawAudioFormat = audioExtractor.getTrackFormat(audioTrack)
            val audioFormat = cleanAudioFormat(rawAudioFormat)
            audioSampleRate = audioFormat.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            audioChannels = audioFormat.getInteger(MediaFormat.KEY_CHANNEL_COUNT)

            val firstVideo = videoExtractor.sampleTime
            val firstAudio = audioExtractor.sampleTime
            if (firstVideo >= 0L && firstAudio >= 0L &&
                kotlin.math.abs(firstVideo - firstAudio) <= 2_000_000L
            ) {
                val origin = minOf(firstVideo, firstAudio)
                videoState.originUs = origin
                audioState.originUs = origin
            } else {
                // Different clocks (or unknown first PTS): align each
                // track to its own start; null origin is set lazily from
                // the first real sample timestamp.
                if (firstVideo >= 0L) videoState.originUs = firstVideo
                if (firstAudio >= 0L) audioState.originUs = firstAudio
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
            while (!videoDone || !audioDone) {
                val videoRaw = if (videoDone) -1L else videoExtractor.sampleTime
                val audioRaw = if (audioDone) -1L else audioExtractor.sampleTime
                if (videoRaw < 0L && audioRaw < 0L) break
                // Interleave by normalized time so chunks stay in sync
                // even when the rendition clocks differ.
                val videoTime = if (videoDone || videoRaw < 0L) Long.MAX_VALUE
                else videoState.normalized(videoRaw)
                val audioTime = if (audioDone || audioRaw < 0L) Long.MAX_VALUE
                else audioState.normalized(audioRaw)
                if (!videoDone && videoRaw >= 0L &&
                    (audioDone || audioRaw < 0L || videoTime <= audioTime)
                ) {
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
                } else if (!audioDone && audioRaw >= 0L) {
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
            }
            require(videoState.samples > 0) { "No video samples muxed" }
            require(audioState.samples > 0) { "No audio samples muxed" }
            require(
                kotlin.math.abs(
                    audioState.firstWrittenUs - videoState.firstWrittenUs
                ) <= 2_000_000L
            ) {
                "Audio starts at ${audioState.firstWrittenUs}us, video at " +
                    "${videoState.firstWrittenUs}us"
            }
            require(
                videoState.spanUs <= 10_000_000L ||
                    audioState.spanUs * 2 >= videoState.spanUs
            ) {
                "Audio too short: ${audioState.spanUs / 1_000_000}s vs " +
                    "video ${videoState.spanUs / 1_000_000}s " +
                    "(${audioState.samples} audio samples)"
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
        }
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
                val probeBuffer = ByteBuffer.allocateDirect(64 * 1024)
                val size = probe.readSampleData(probeBuffer, 0)
                require(size > 0) { "Muxed audio track has no readable sample" }
                val head = ByteArray(minOf(size, 8192))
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
        return mapOf(
            "success" to true,
            "videoSamples" to videoState.samples,
            "audioSamples" to audioState.samples,
            "hasAudioTrack" to hasAudioTrack,
            "videoDurationUs" to videoState.spanUs,
            "audioDurationUs" to audioState.spanUs,
            "firstVideoUs" to videoState.firstWrittenUs,
            "firstAudioUs" to audioState.firstWrittenUs,
            "audioSampleRate" to audioSampleRate,
            "audioChannels" to audioChannels,
            "adtsStripped" to adtsStripped,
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
            val asc = extractAudioSpecificConfig(source)
                ?: synthesizeAudioSpecificConfig(sampleRate, channels)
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

    private fun synthesizeAudioSpecificConfig(
        sampleRate: Int,
        channels: Int
    ): ByteArray {
        val sampleRateIndex = AAC_SAMPLE_RATES.indexOf(sampleRate)
        require(sampleRateIndex >= 0) { "Unsupported AAC sample rate $sampleRate" }
        require(channels in 1..7) { "Unsupported AAC channel count $channels" }
        val profile = 2 // AAC LC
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
                return if (frames.isNotEmpty() && offset < sampleSize) {
                    // Chain continues past the visible head: still ADTS.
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
        buffer.clear()
        val size = extractor.readSampleData(buffer, 0)
        if (size < 0) return false
        val baseTimeUs = state.normalized(extractor.sampleTime)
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
            muxer.writeSampleData(muxTrack, buffer, info)
            state.record(baseTimeUs)
        } else {
            val frameDurationUs = 1024L * 1_000_000L / audioSampleRate
            frames.forEachIndexed { index, (offset, headerSize, frameLength) ->
                var timeUs = baseTimeUs + index * frameDurationUs
                if (timeUs <= state.lastUs) timeUs = state.lastUs + 1L
                info.offset = offset + headerSize
                info.size = frameLength - headerSize
                info.presentationTimeUs = timeUs
                info.flags = flags
                muxer.writeSampleData(muxTrack, buffer, info)
                state.record(timeUs)
            }
            onAdtsStripped?.invoke(frames.size)
        }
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

private val AAC_SAMPLE_RATES = intArrayOf(
    96000, 88200, 64000, 48000, 44100, 32000,
    24000, 22050, 16000, 12000, 11025, 8000, 7350
)
