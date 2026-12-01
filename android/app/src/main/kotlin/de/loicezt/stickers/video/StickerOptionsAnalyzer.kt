package de.loicezt.stickers.video

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Rect
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.util.Log
import java.io.File
import java.nio.ByteBuffer
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Native Android port of `WA-audio-stickers/extension/src/convert.js`'s Resolution × FPS
 * options map analyzer and independent-frame WebP encoder.
 *
 * Uses streaming decode + 32×32 fingerprints + <= 24 golden-ratio sample frames so even
 * 60-second clips analyze all 11 resolutions (512..64 px) without running out of memory.
 */
object StickerOptionsAnalyzer {
    private const val LOG_TAG = "StickerOptionsAnalyzer"

    const val MAX_STICKER_BYTES = 1_000_000
    const val SAFE_BYTES = 900_000
    const val Q_MIN = 15
    const val MAX_REC_FPS = 25

    val SIDES = listOf(512, 448, 384, 320, 256, 224, 192, 160, 128, 96, 64)
    val FPS_LIST = listOf(30, 25, 20, 15, 12, 10, 8, 6, 5)

    val Q_BY_SIDE = mapOf(
        512 to 75,
        448 to 70,
        384 to 65,
        320 to 60,
        256 to 55,
        224 to 55,
        192 to 50,
        160 to 50,
        128 to 45,
        96 to 45,
        64 to 40
    )

    private val FPS_SCORE = mapOf(
        30 to 101.0,
        25 to 100.5,
        20 to 100.0,
        15 to 80.0,
        12 to 55.0,
        10 to 40.0,
        8 to 25.0,
        6 to 12.0,
        5 to 5.0
    )

    fun score(side: Int, fps: Int): Double {
        val base = (FPS_SCORE[fps] ?: 0.0) + (40.0 * side) / 512.0
        val penalty = if (side < 192) (192 - side) / 3.0 else 0.0
        return base - penalty
    }

    fun captureFpsFor(durSec: Double): Int = when {
        durSec <= 10.0 -> 30
        durSec <= 20.0 -> 25
        durSec <= 40.0 -> 20
        durSec <= 80.0 -> 15
        else -> 12
    }

    data class PlannedSlot(val idx: Int, val durationMs: Int)

    fun planTimeline(nCaptured: Int, durSec: Double, fps: Int, captureFps: Int): List<PlannedSlot> {
        val totalMs = max(1, (durSec * 1000.0).roundToInt())
        val count = max(1, (durSec * fps).roundToInt())
        val out = ArrayList<PlannedSlot>(count)
        for (k in 0 until count) {
            val startMs = ((k * 1000.0) / fps).roundToInt()
            val endMs = if (k == count - 1) totalMs else min(totalMs, (((k + 1) * 1000.0) / fps).roundToInt())
            val idx = min(nCaptured - 1, ((k.toDouble() * captureFps) / fps).roundToInt()).coerceAtLeast(0)
            out.add(PlannedSlot(idx, max(8, endMs - startMs)))
        }
        return out
    }

    private fun fitIndices(capturedCount: Int, capDurSec: Double, durSec: Double, fps: Int, fitMode: String): IntArray {
        val n = max(1, (durSec * fps).roundToInt())
        if (n == capturedCount || capDurSec <= 0.0) {
            return IntArray(n) { it.coerceIn(0, max(0, capturedCount - 1)) }
        }
        return IntArray(n) { i ->
            val t = (i + 0.5) / fps
            val tv = if (fitMode == "repetir") (t % capDurSec) else min(t, capDurSec)
            floor(tv * fps).toInt().coerceIn(0, max(0, capturedCount - 1))
        }
    }

    /**
     * Analyzes [mediaFile] (MP4 video or animated WebP) and returns the full Resolution × FPS
     * options matrix + auto-recommended (`★`) cell + elapsed milliseconds.
     */
    @Synchronized
    fun analyze(
        mediaFile: File,
        overlayFile: File? = null,
        fitMode: String = "independiente",
        audioDurationMs: Long? = null,
        maxBytes: Int = MAX_STICKER_BYTES
    ): Map<String, Any?> {
        val t0 = System.currentTimeMillis()
        val safeBytes = (maxBytes * 0.9).toInt()
        val isWebp = mediaFile.name.lowercase().endsWith(".webp")
        val libWebP = LibWebP()

        val overlayBitmap = loadOverlayBitmap(overlayFile, libWebP)
        try {
            val vDurSec = max(0.1, probeMediaDurationSec(mediaFile, isWebp, libWebP))
            val audioDurSec = if (audioDurationMs != null && audioDurationMs >= 100L) audioDurationMs / 1000.0 else vDurSec
            val durSec = if (fitMode != "independiente" && audioDurationMs != null && audioDurationMs >= 100L) {
                audioDurSec
            } else {
                vDurSec
            }
            val capDurSec = min(vDurSec, durSec)
            val captureFps = captureFpsFor(durSec)

            // 1. Stream-capture lightweight 32x32 fingerprints + up to 24 full-res sample frames
            val fingerprints = ArrayList<ByteArray>()
            val uniqueSamples = ArrayList<Bitmap>() // Capped via reservoir/uniform sampling after first pass
            val maxSampleFrames = 24

            // Estimate expected frame count so we pick ~24 golden-ratio spaced bitmaps in a single pass
            val estimatedSlots = max(1, (capDurSec * captureFps).roundToInt())
            val sampleTargets = HashSet<Int>()
            val sampleCount = min(maxSampleFrames, estimatedSlots)
            for (i in 0 until sampleCount) {
                val frac = (i + ((i * 0.6180339887) % 1.0)) / sampleCount
                sampleTargets.add(min(estimatedSlots - 1, floor(frac * estimatedSlots).toInt()))
            }
            sampleTargets.add(0)

            var slotIdx = 0
            streamClipFrames(
                mediaFile = mediaFile,
                isWebp = isWebp,
                overlayBitmap = overlayBitmap,
                renderSide = 512,
                targetFps = captureFps,
                maxDurationSec = capDurSec,
                libWebP = libWebP,
                onFrame = { bmp ->
                    val fp = computeFingerprint32(bmp)
                    fingerprints.add(fp)
                    if (slotIdx in sampleTargets && uniqueSamples.size < maxSampleFrames) {
                        uniqueSamples.add(bmp.copy(Bitmap.Config.ARGB_8888, false))
                    }
                    slotIdx++
                }
            )

            if (fingerprints.isEmpty()) {
                throw IllegalStateException("Could not decode any frames from ${mediaFile.name}")
            }

            // Build fitted timeline of fingerprint indices covering full durSec
            val fitted = fitIndices(fingerprints.size, capDurSec, durSec, captureFps, fitMode)
            val fpsAllowed = FPS_LIST.filter { it <= captureFps }
            val distinctByFps = HashMap<Int, Int>()
            for (fps in fpsAllowed) {
                val plan = planTimeline(fitted.size, durSec, fps, captureFps)
                var d = 0
                var prevFp: ByteArray? = null
                for (slot in plan) {
                    val fp = fingerprints[fitted[slot.idx]]
                    if (prevFp == null || !fp.contentEquals(prevFp)) {
                        d++
                        prevFp = fp
                    }
                }
                distinctByFps[fps] = max(1, d)
            }

            // 2. Measure average encoded frame bytes at each resolution for [Q_BY_SIDE, 35, Q_MIN]
            val sampleBytes = HashMap<Int, Map<Int, Double>>()
            for (side in SIDES) {
                val qNormal = Q_BY_SIDE[side] ?: 50
                val qs = listOf(qNormal, 35, Q_MIN).distinct()
                val scaledRgba = uniqueSamples.map { scaleBitmapToRgba(it, side) }
                val qMap = HashMap<Int, Double>()
                for (q in qs) {
                    val cfg = makeConfig(q.toFloat())
                    var sum = 0L
                    var valid = 0
                    for (rgba in scaledRgba) {
                        val enc = libWebP.nativeEncodeStill(rgba, side, side, cfg)
                        if (enc != null) {
                            val (payload, _) = WebpExifHelper.extractImagePayload(enc)
                            sum += payload.size
                            valid++
                        }
                    }
                    qMap[q] = if (valid > 0) sum.toDouble() / valid else 8000.0
                }
                sampleBytes[side] = qMap
            }

            uniqueSamples.forEach { it.recycle() }

            // 3. Build cells matrix (SIDES x FPS_LIST)
            val overhead = 32.0 // ANMF header + chunk overhead
            val cells = ArrayList<Map<String, Any?>>(SIDES.size * FPS_LIST.size)

            data class CellObj(
                val side: Int,
                val fps: Int,
                val est: Int,
                val estMin: Int,
                val estado: String,
                val scoreVal: Double
            )
            val cellObjs = ArrayList<CellObj>()

            for (side in SIDES) {
                val qMap = sampleBytes[side]
                val qNormal = Q_BY_SIDE[side] ?: 50
                for (fps in FPS_LIST) {
                    val distinct = distinctByFps[fps]
                    if (qMap == null || distinct == null) {
                        cells.add(mapOf("side" to side, "fps" to fps, "estado" to "fuera"))
                        continue
                    }
                    val est = (((qMap[qNormal] ?: 0.0) + overhead) * distinct + 400.0).roundToInt()
                    val estMin = (((qMap[Q_MIN] ?: 0.0) + overhead) * distinct + 400.0).roundToInt()
                    val estado = when {
                        est <= safeBytes -> "ok"
                        estMin <= safeBytes -> "baja"
                        else -> "no"
                    }
                    val sc = score(side, fps)
                    val obj = CellObj(side, fps, est, estMin, estado, sc)
                    cellObjs.add(obj)
                    cells.add(
                        mapOf(
                            "side" to side,
                            "fps" to fps,
                            "est" to est,
                            "estMin" to estMin,
                            "estado" to estado,
                            "score" to sc
                        )
                    )
                }
            }

            fun pick(st: String, maxFps: Int = Int.MAX_VALUE): CellObj? =
                cellObjs.filter { it.estado == st && it.fps <= maxFps }.maxByOrNull { it.scoreVal }

            val auto = pick("ok", MAX_REC_FPS) ?: pick("baja", MAX_REC_FPS) ?: pick("ok") ?: pick("baja")
            val elapsedMs = System.currentTimeMillis() - t0

            Log.i(
                LOG_TAG,
                "Analyzed ${mediaFile.name} (${"%.1f".format(durSec)}s) in ${elapsedMs}ms -> " +
                    "auto=${auto?.side}px @ ${auto?.fps}fps (${auto?.estado}, ~${(auto?.est ?: 0) / 1000}KB)"
            )

            return mapOf(
                "durationMs" to (durSec * 1000.0).roundToInt(),
                "captureFps" to captureFps,
                "elapsedMs" to elapsedMs,
                "cells" to cells,
                "auto" to auto?.let {
                    mapOf(
                        "side" to it.side,
                        "fps" to it.fps,
                        "est" to it.est,
                        "estMin" to it.estMin,
                        "estado" to it.estado,
                        "score" to it.scoreVal
                    )
                }
            )
        } finally {
            overlayBitmap?.recycle()
        }
    }

    /**
     * Encodes [mediaFile] (MP4 video or animated WebP) at the chosen ([side], [fps]),
     * stepping quality down from `Q_BY_SIDE[side]` to `Q_MIN` until `<= maxBytes` (1 MB),
     * deduplicating consecutive identical frames, applying `syncMs` to frame 0, and writing
     * WhatsApp's `0x5741` EXIF chunk (including `sound-sha256` when audio is attached).
     */
    @Synchronized
    fun encodeWithOption(
        mediaFile: File,
        overlayFile: File?,
        outputFile: File,
        side: Int,
        fps: Int,
        fitMode: String = "independiente",
        audioDurationMs: Long? = null,
        syncMs: Int = 0,
        maxBytes: Int = MAX_STICKER_BYTES,
        packName: String = "",
        publisher: String = "",
        emojis: List<String> = listOf("🔊"),
        soundSha256: String? = null
    ): Map<String, Any?> {
        val safeSide = side.coerceIn(64, 512)
        val safeFps = fps.coerceIn(2, 30)
        val safeSyncMs = syncMs.coerceIn(0, 1000)
        val isWebp = mediaFile.name.lowercase().endsWith(".webp")
        val libWebP = LibWebP()
        val overlayBitmap = loadOverlayBitmap(overlayFile, libWebP)

        try {
            val vDurSec = max(0.1, probeMediaDurationSec(mediaFile, isWebp, libWebP))
            val audioDurSec = if (audioDurationMs != null && audioDurationMs >= 100L) audioDurationMs / 1000.0 else vDurSec
            val durSec = if (fitMode != "independiente" && audioDurationMs != null && audioDurationMs >= 100L) {
                audioDurSec
            } else {
                vDurSec
            }
            val capDurSec = min(vDurSec, durSec)

            // Decode once at exact safeSide and safeFps (memory-bounded: e.g. 256px * 256px * 4 = 256KB/frame)
            data class RawFrame(val rgba: ByteArray, val fp: ByteArray)
            val captured = ArrayList<RawFrame>()
            streamClipFrames(
                mediaFile = mediaFile,
                isWebp = isWebp,
                overlayBitmap = overlayBitmap,
                renderSide = safeSide,
                targetFps = safeFps,
                maxDurationSec = capDurSec,
                libWebP = libWebP,
                onFrame = { bmp ->
                    val fp = computeFingerprint32(bmp)
                    val prev = captured.lastOrNull()
                    if (prev != null && prev.fp.contentEquals(fp)) {
                        // Reuse identical frame buffer reference to save RAM & encoding time!
                        captured.add(prev)
                    } else {
                        val rgba = ByteArray(safeSide * safeSide * 4)
                        bmp.copyPixelsToBuffer(ByteBuffer.wrap(rgba))
                        captured.add(RawFrame(rgba, fp))
                    }
                }
            )
            if (captured.isEmpty()) {
                throw IllegalStateException("No frames decoded for encoding")
            }

            val fitted = fitIndices(captured.size, capDurSec, durSec, safeFps, fitMode)
            val plan = planTimeline(fitted.size, durSec, safeFps, safeFps)

            val exif = WebpExifHelper.buildWhatsAppExif(
                packName = packName,
                publisher = publisher,
                emojis = emojis,
                soundSha256 = soundSha256
            )

            // Build quality descent list matching convert.js: Q_BY_SIDE[side] down by 10 to Q_MIN (15), plus fallback 8, 2
            val qStart = Q_BY_SIDE[safeSide] ?: 55
            val qList = ArrayList<Int>()
            var q = qStart
            while (q >= Q_MIN) {
                qList.add(q)
                q -= 10
            }
            if (qList.last() > Q_MIN) qList.add(Q_MIN)
            qList.add(8)
            qList.add(2)

            var bestBytes: ByteArray? = null
            var bestQuality = qStart
            var bestFrames = 0

            for (quality in qList) {
                val cfg = makeConfig(quality.toFloat())
                val encodedCache = HashMap<RawFrame, Pair<ByteArray, Boolean>>()
                val outFrames = ArrayList<WebpExifHelper.EncodedFrame>()
                var prevRaw: RawFrame? = null

                for (slot in plan) {
                    val rf = captured[fitted[slot.idx]]
                    val prevOut = outFrames.lastOrNull()
                    if (prevOut != null && prevRaw != null && (rf === prevRaw || rf.fp.contentEquals(prevRaw.fp))) {
                        prevOut.durationMs += slot.durationMs
                        continue
                    }
                    val encPair = encodedCache.getOrPut(rf) {
                        val still = libWebP.nativeEncodeStill(rf.rgba, safeSide, safeSide, cfg)
                            ?: throw IllegalStateException("WebP frame encode failed at q=$quality")
                        WebpExifHelper.extractImagePayload(still)
                    }
                    prevRaw = rf
                    if (prevOut != null && prevOut.payload.contentEquals(encPair.first)) {
                        prevOut.durationMs += slot.durationMs
                    } else {
                        outFrames.add(WebpExifHelper.EncodedFrame(encPair.first, encPair.second, slot.durationMs))
                    }
                }

                if (outFrames.isEmpty()) continue
                if (safeSyncMs > 0) {
                    outFrames[0].durationMs += safeSyncMs
                }

                val webpBytes = WebpExifHelper.buildAnimatedWebp(outFrames, safeSide, exif)
                bestBytes = webpBytes
                bestQuality = quality
                bestFrames = outFrames.size
                Log.i(LOG_TAG, "Encoded ${safeSide}px @ ${safeFps}fps q=$quality -> ${webpBytes.size} bytes (${outFrames.size} frames)")
                if (webpBytes.size <= maxBytes) break
            }

            val finalBytes = bestBytes ?: throw IllegalStateException("WebP encoding produced no output")
            if (finalBytes.size > maxBytes) {
                throw IllegalStateException("Sticker exceeds ${maxBytes / 1000} KB (${finalBytes.size / 1000} KB)")
            }
            outputFile.parentFile?.mkdirs()
            outputFile.writeBytes(finalBytes)

            return mapOf(
                "outputPath" to outputFile.absolutePath,
                "sizeBytes" to finalBytes.size,
                "side" to safeSide,
                "fps" to safeFps,
                "quality" to bestQuality,
                "frames" to bestFrames,
                "durationMs" to (durSec * 1000.0).roundToInt()
            )
        } finally {
            overlayBitmap?.recycle()
        }
    }

    private fun probeMediaDurationSec(file: File, isWebp: Boolean, libWebP: LibWebP): Double {
        if (isWebp) {
            val bytes = file.readBytes()
            val handle = libWebP.nativeAnimDecoderCreate(bytes)
            if (handle == 0L) return 1.0
            try {
                val info = libWebP.nativeAnimDecoderInfo(handle) ?: return 1.0
                val buf = ByteBuffer.allocateDirect(info[0] * info[1] * 4)
                var lastTs = 0
                while (true) {
                    buf.clear()
                    val ts = libWebP.nativeAnimDecoderNext(handle, buf)
                    if (ts < 0) break
                    lastTs = ts
                }
                return max(0.1, lastTs / 1000.0)
            } finally {
                libWebP.nativeAnimDecoderDestroy(handle)
            }
        }
        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(file.absolutePath)
            for (i in 0 until extractor.trackCount) {
                val fmt = extractor.getTrackFormat(i)
                if (fmt.getString(MediaFormat.KEY_MIME)?.startsWith("video/") == true &&
                    fmt.containsKey(MediaFormat.KEY_DURATION)
                ) {
                    return max(0.1, fmt.getLong(MediaFormat.KEY_DURATION) / 1_000_000.0)
                }
            }
            return 1.0
        } finally {
            try {
                extractor.release()
            } catch (_: Exception) {
            }
        }
    }

    private fun streamClipFrames(
        mediaFile: File,
        isWebp: Boolean,
        overlayBitmap: Bitmap?,
        renderSide: Int,
        targetFps: Int,
        maxDurationSec: Double,
        libWebP: LibWebP,
        onFrame: (Bitmap) -> Unit
    ) {
        if (isWebp) {
            streamAnimatedWebpFrames(mediaFile, overlayBitmap, renderSide, targetFps, maxDurationSec, libWebP, onFrame)
            return
        }
        streamVideoFrames(mediaFile, overlayBitmap, renderSide, targetFps, maxDurationSec, onFrame)
    }

    private fun streamAnimatedWebpFrames(
        file: File,
        overlayBitmap: Bitmap?,
        renderSide: Int,
        targetFps: Int,
        maxDurationSec: Double,
        libWebP: LibWebP,
        onFrame: (Bitmap) -> Unit
    ) {
        val bytes = file.readBytes()
        val handle = libWebP.nativeAnimDecoderCreate(bytes)
        if (handle == 0L) return
        try {
            val info = libWebP.nativeAnimDecoderInfo(handle) ?: return
            val w = info[0]
            val h = info[1]
            val buf = ByteBuffer.allocateDirect(w * h * 4)
            val srcBmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
            val outBmp = Bitmap.createBitmap(renderSide, renderSide, Bitmap.Config.ARGB_8888)
            val canvas = Canvas(outBmp)
            val paint = Paint(Paint.FILTER_BITMAP_FLAG)
            val dstRect = Rect(0, 0, renderSide, renderSide)
            val maxMs = (maxDurationSec * 1000.0).roundToInt()
            val stepMs = max(1, (1000.0 / targetFps).roundToInt())
            var nextTargetMs = 0
            try {
                while (true) {
                    buf.clear()
                    val endMs = libWebP.nativeAnimDecoderNext(handle, buf)
                    if (endMs < 0) break
                    buf.rewind()
                    srcBmp.copyPixelsFromBuffer(buf)
                    while (nextTargetMs < endMs && nextTargetMs <= maxMs) {
                        outBmp.eraseColor(0)
                        canvas.drawBitmap(srcBmp, null, dstRect, paint)
                        if (overlayBitmap != null) {
                            canvas.drawBitmap(overlayBitmap, null, dstRect, paint)
                        }
                        onFrame(outBmp)
                        nextTargetMs += stepMs
                    }
                    if (nextTargetMs > maxMs) break
                }
            } finally {
                srcBmp.recycle()
                outBmp.recycle()
            }
        } finally {
            libWebP.nativeAnimDecoderDestroy(handle)
        }
    }

    private fun streamVideoFrames(
        videoFile: File,
        overlayBitmap: Bitmap?,
        renderSide: Int,
        targetFps: Int,
        maxDurationSec: Double,
        onFrame: (Bitmap) -> Unit
    ) {
        val extractor = MediaExtractor()
        var decoder: MediaCodec? = null
        val glProcessor = OverlayGL()
        val blankOverlay = overlayBitmap ?: Bitmap.createBitmap(4, 4, Bitmap.Config.ARGB_8888)
        val outBmp = Bitmap.createBitmap(renderSide, renderSide, Bitmap.Config.ARGB_8888)
        try {
            extractor.setDataSource(videoFile.absolutePath)
            val videoTrackIndex = (0 until extractor.trackCount).indexOfFirst {
                extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME)?.startsWith("video/") == true
            }
            if (videoTrackIndex < 0) throw IllegalStateException("No video track found")
            val inputFormat = extractor.getTrackFormat(videoTrackIndex)
            extractor.selectTrack(videoTrackIndex)

            val videoW = inputFormat.getInteger(MediaFormat.KEY_WIDTH)
            val videoH = inputFormat.getInteger(MediaFormat.KEY_HEIGHT)
            glProcessor.setup(renderSide, renderSide, videoW, videoH)

            decoder = MediaCodec.createDecoderByType(inputFormat.getString(MediaFormat.KEY_MIME)!!)
            decoder.configure(inputFormat, glProcessor.decoderInputSurface, null, 0)
            decoder.start()

            val info = MediaCodec.BufferInfo()
            val readback = ByteBuffer.allocateDirect(renderSide * renderSide * 4)
            var inputDone = false
            var outputDone = false
            var firstPtsUs = -1L
            var lastEmittedPtsUs = -1L
            val frameIntervalUs = 1_000_000L / max(1, targetFps)
            val maxPtsUs = (maxDurationSec * 1_000_000.0).toLong()

            while (!outputDone) {
                if (!inputDone) {
                    val inIdx = decoder.dequeueInputBuffer(10_000L)
                    if (inIdx >= 0) {
                        val sz = extractor.readSampleData(decoder.getInputBuffer(inIdx)!!, 0)
                        if (sz < 0) {
                            decoder.queueInputBuffer(inIdx, 0, 0, 0L, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            inputDone = true
                        } else {
                            decoder.queueInputBuffer(inIdx, 0, sz, extractor.sampleTime, 0)
                            extractor.advance()
                        }
                    }
                }

                val outIdx = decoder.dequeueOutputBuffer(info, 10_000L)
                if (outIdx >= 0) {
                    if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) {
                        outputDone = true
                    }
                    var render = info.size > 0
                    if (render) {
                        if (firstPtsUs < 0L) firstPtsUs = info.presentationTimeUs
                        val relUs = info.presentationTimeUs - firstPtsUs
                        if (relUs > maxPtsUs + frameIntervalUs) {
                            render = false
                            outputDone = true
                        } else if (lastEmittedPtsUs != -1L && relUs - lastEmittedPtsUs < frameIntervalUs - 2000L) {
                            render = false
                        } else {
                            lastEmittedPtsUs = relUs
                        }
                    }
                    decoder.releaseOutputBuffer(outIdx, render)
                    if (render) {
                        try {
                            glProcessor.awaitNewFrame()
                            glProcessor.drawFrame(blankOverlay)
                            glProcessor.readPixels(readback)
                            readback.rewind()
                            outBmp.copyPixelsFromBuffer(readback)
                            onFrame(outBmp)
                        } catch (e: Exception) {
                            Log.w(LOG_TAG, "Frame capture skipped: ${e.message}")
                        }
                    }
                }
            }
        } finally {
            outBmp.recycle()
            if (overlayBitmap == null) blankOverlay.recycle()
            try { extractor.release() } catch (_: Exception) {}
            try { decoder?.stop(); decoder?.release() } catch (_: Exception) {}
            try { glProcessor.release() } catch (_: Exception) {}
        }
    }

    private fun loadOverlayBitmap(overlayFile: File?, libWebP: LibWebP): Bitmap? {
        if (overlayFile == null || !overlayFile.exists()) return null
        val bytes = overlayFile.readBytes()
        val info = libWebP.nativeGetInfo(bytes) ?: return null
        val w = info[0]
        val h = info[1]
        val buf = ByteBuffer.allocateDirect(w * h * 4)
        if (!libWebP.nativeDecode(bytes, buf, w * 4)) return null
        buf.rewind()
        val bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        bmp.copyPixelsFromBuffer(buf)
        return bmp
    }

    private fun computeFingerprint32(bmp: Bitmap): ByteArray {
        val small = Bitmap.createScaledBitmap(bmp, 32, 32, true)
        val pixels = IntArray(32 * 32)
        small.getPixels(pixels, 0, 32, 0, 0, 32, 32)
        small.recycle()
        val out = ByteArray(32 * 32 * 3)
        for (i in pixels.indices) {
            val c = pixels[i]
            // Quantize slightly (>> 2) so minor encoder/decoder noise still deduplicates cleanly
            out[i * 3] = (((c shr 16) and 0xFF) and 0xFC).toByte()
            out[i * 3 + 1] = (((c shr 8) and 0xFF) and 0xFC).toByte()
            out[i * 3 + 2] = ((c and 0xFF) and 0xFC).toByte()
        }
        return out
    }

    private fun scaleBitmapToRgba(src: Bitmap, side: Int): ByteArray {
        val bmp = if (src.width == side && src.height == side) src else Bitmap.createScaledBitmap(src, side, side, true)
        val out = ByteArray(side * side * 4)
        bmp.copyPixelsToBuffer(ByteBuffer.wrap(out))
        if (bmp !== src) bmp.recycle()
        return out
    }

    private fun makeConfig(quality: Float): WebPConfig = WebPConfig(
        lossless = false,
        quality = quality,
        method = 4,
        imageHint = null,
        targetSize = null,
        targetPSNR = null,
        segments = null,
        snsStrength = null,
        filterStrength = null,
        filterSharpness = null,
        filterType = null,
        autofilter = null,
        alphaCompression = 1,
        alphaFiltering = null,
        alphaQuality = null,
        pass = null,
        showCompressed = null,
        preprocessing = null,
        partitions = null,
        partitionLimit = null,
        emulateJpegSize = null,
        threadLevel = null,
        lowMemory = null,
        nearLossless = null,
        exact = null
    )
}
