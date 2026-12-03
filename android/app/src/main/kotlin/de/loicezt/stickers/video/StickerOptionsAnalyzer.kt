package de.loicezt.stickers.video

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Rect
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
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

    private data class SampleCache(
        val key: String,
        val sampleBytes: Map<Int, Map<Int, Double>>
    )

    @Volatile
    private var lastSampleCache: SampleCache? = null

    private fun mediaCacheKey(file: File): String =
        "${file.absolutePath}|${file.length()}|${file.lastModified()}"

    private fun sampleAvg(sampleBytes: Map<Int, Map<Int, Double>>, side: Int, q: Int): Double {
        val m = sampleBytes[side] ?: return 0.0
        m[q]?.let { return it }
        val qs = m.keys.sorted()
        if (qs.isEmpty()) return 0.0
        if (q <= qs.first()) return m[qs.first()] ?: 0.0
        if (q >= qs.last()) return m[qs.last()] ?: 0.0
        for (i in 0 until qs.size - 1) {
            val q0 = qs[i]
            val q1 = qs[i + 1]
            if (q in q0..q1) {
                val t = (q - q0).toDouble() / max(1, q1 - q0).toDouble()
                val v0 = m[q0] ?: 0.0
                val v1 = m[q1] ?: 0.0
                return v0 + t * (v1 - v0)
            }
        }
        return 0.0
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

            // 1. Stream-capture lightweight 32x32 fingerprints + up to 24 distinct golden-ratio sample frames
            val fingerprints = ArrayList<ByteArray>()
            val uniqueSamples = ArrayList<Bitmap>()
            val maxSampleFrames = 24

            val estimatedSlots = max(1, (capDurSec * captureFps).roundToInt())
            val sampleCount = min(maxSampleFrames, estimatedSlots)
            val targetSlots = ArrayList<Int>(sampleCount).apply {
                add(0)
                for (i in 1 until sampleCount) {
                    val frac = (i + ((i * 0.6180339887) % 1.0)) / sampleCount
                    add(min(estimatedSlots - 1, floor(frac * estimatedSlots).toInt()))
                }
            }.distinct().sorted()

            var nextTargetIdx = 0
            var prevSampleFp: ByteArray? = null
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
                    val isDistinct = prevSampleFp == null || !fp.contentEquals(prevSampleFp)
                    if (isDistinct) {
                        prevSampleFp = fp
                        if (uniqueSamples.size < maxSampleFrames &&
                            (uniqueSamples.isEmpty() ||
                                (nextTargetIdx < targetSlots.size && slotIdx >= targetSlots[nextTargetIdx]))
                        ) {
                            uniqueSamples.add(bmp.copy(Bitmap.Config.ARGB_8888, false))
                            while (nextTargetIdx < targetSlots.size && targetSlots[nextTargetIdx] <= slotIdx) {
                                nextTargetIdx++
                            }
                        }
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
            lastSampleCache = SampleCache(mediaCacheKey(mediaFile), sampleBytes)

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

            val q512 = sampleBytes[512]
            Log.i(
                LOG_TAG,
                "Analyzed ${mediaFile.name} (${"%.1f".format(durSec)}s) in ${elapsedMs}ms: " +
                    "captured=${fingerprints.size}, samples=${uniqueSamples.size}, distinct=$distinctByFps, " +
                    "avg512(q75=${q512?.get(75)?.roundToInt() ?: 0},q15=${q512?.get(15)?.roundToInt() ?: 0}) -> " +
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
     * Encodes [mediaFile] (MP4 video or animated WebP) at the chosen ([side], [fps]) in a
     * streaming low-RAM pass, stepping quality down from `Q_BY_SIDE[side]` to `Q_MIN` (plus
     * fallbacks 8, 2) until `<= maxBytes` (1 MB), deduplicating consecutive identical frames,
     * applying `syncMs` to frame 0, and writing WhatsApp's `0x5741` EXIF chunk.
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
        soundSha256: String? = null,
        cornerRoundness: Double = 0.0,
        initialQuality: Int? = null,
        minimumQuality: Int = 2,
        highQuality: Boolean = false
    ): Map<String, Any?> {
        val safeSide = side.coerceIn(64, 512)
        val auraMask = AuraCornerMask(safeSide, cornerRoundness)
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

            val exif = WebpExifHelper.buildWhatsAppExif(
                packName = packName,
                publisher = publisher,
                emojis = emojis,
                soundSha256 = soundSha256
            )

            // Build quality descent list matching convert.js: Q_BY_SIDE[side] down by 10 to Q_MIN (15), plus fallback 8, 2
            val qStart = (initialQuality ?: Q_BY_SIDE[safeSide] ?: 55).coerceIn(2, 100)
            val floor = minimumQuality.coerceIn(2, qStart)
            val qList = ArrayList<Int>()
            var q = qStart
            while (q > floor) {
                qList.add(q)
                q -= 10
            }
            qList.add(floor)

            data class EncodedSlot(val payload: ByteArray, val hasAlpha: Boolean, val fp: ByteArray)

            val cache = lastSampleCache
            val cachedSampleBytes = if (cache != null && cache.key == mediaCacheKey(mediaFile)) {
                cache.sampleBytes
            } else {
                null
            }

            // Single reusable RGBA buffer keeps peak RAM under ~5 MB regardless of duration/FPS
            val rgba = ByteArray(safeSide * safeSide * 4)
            val rgbaWrap = ByteBuffer.wrap(rgba)
            val totalExpectedSlots = max(1, (capDurSec * safeFps).roundToInt())

            var bestBytes: ByteArray? = null
            var bestQuality = qStart
            var bestFrames = 0
            var lastFailedQ: Int? = null
            var lastProjectedBytes: Int? = null

            for (i in qList.indices) {
                val quality = qList[i]
                val isLastAttempt = (i == qList.lastIndex)

                if (!isLastAttempt && lastFailedQ != null && lastProjectedBytes != null && cachedSampleBytes != null) {
                    val curEst = sampleAvg(cachedSampleBytes, safeSide, quality)
                    val prevEst = sampleAvg(cachedSampleBytes, safeSide, lastFailedQ!!)
                    if (prevEst > 0.0 && curEst > 0.0) {
                        val ratio = curEst / prevEst
                        val predicted = (lastProjectedBytes!! * ratio).roundToInt()
                        if (predicted > maxBytes * 0.98) {
                            Log.i(LOG_TAG, "Skipping q=$quality (${safeSide}px @ ${safeFps}fps, predicted ~${predicted}B)")
                            continue
                        }
                    }
                }

                val cfg = makeConfig(quality.toFloat(), highQuality)
                val capturedSlots = ArrayList<EncodedSlot>()
                var prevFp: ByteArray? = null
                var prevSlot: EncodedSlot? = null
                var runningBytes = 400
                var aborted = false
                val canEarlyAbort = !isLastAttempt && (fitMode == "independiente" || durSec <= capDurSec + 0.05)

                streamClipFrames(
                    mediaFile = mediaFile,
                    isWebp = isWebp,
                    overlayBitmap = overlayBitmap,
                    renderSide = safeSide,
                    targetFps = safeFps,
                    maxDurationSec = capDurSec,
                    libWebP = libWebP,
                    shouldAbort = { aborted },
                    onFrame = { bmp ->
                        if (aborted) return@streamClipFrames
                        val fp = computeFingerprint32(bmp)
                        val last = prevSlot
                        if (last != null && prevFp != null && fp.contentEquals(prevFp)) {
                            capturedSlots.add(last)
                        } else {
                            rgbaWrap.clear()
                            bmp.copyPixelsToBuffer(rgbaWrap)
                            auraMask.apply(rgbaWrap)
                            val still = libWebP.nativeEncodeStill(rgba, safeSide, safeSide, cfg)
                                ?: throw IllegalStateException("WebP frame encode failed at q=$quality")
                            val (payload, hasAlpha) = WebpExifHelper.extractImagePayload(still)
                            val slot = EncodedSlot(payload, hasAlpha, fp)
                            capturedSlots.add(slot)
                            prevSlot = slot
                            prevFp = fp
                            runningBytes += payload.size + 32
                            if (canEarlyAbort && runningBytes > maxBytes) {
                                aborted = true
                            }
                        }
                    }
                )

                if (aborted) {
                    val frac = max(0.05, capturedSlots.size.toDouble() / totalExpectedSlots.toDouble())
                    lastProjectedBytes = (runningBytes / frac).roundToInt()
                    lastFailedQ = quality
                    Log.i(
                        LOG_TAG,
                        "Aborted ${safeSide}px @ ${safeFps}fps q=$quality early at slot ${capturedSlots.size}/$totalExpectedSlots " +
                            "(${runningBytes}B, projected ~${lastProjectedBytes}B)"
                    )
                    continue
                }

                if (capturedSlots.isEmpty()) {
                    if (isLastAttempt) {
                        throw IllegalStateException("No frames decoded for encoding")
                    }
                    continue
                }

                val fitted = fitIndices(capturedSlots.size, capDurSec, durSec, safeFps, fitMode)
                val plan = planTimeline(fitted.size, durSec, safeFps, safeFps)
                val outFrames = ArrayList<WebpExifHelper.EncodedFrame>()
                var prevOutSlot: EncodedSlot? = null

                for (slot in plan) {
                    val cur = capturedSlots[fitted[slot.idx]]
                    val prevOut = outFrames.lastOrNull()
                    if (prevOut != null && prevOutSlot != null &&
                        (cur === prevOutSlot || cur.fp.contentEquals(prevOutSlot.fp) || cur.payload.contentEquals(prevOut.payload))
                    ) {
                        prevOut.durationMs += slot.durationMs
                    } else {
                        prevOutSlot = cur
                        outFrames.add(WebpExifHelper.EncodedFrame(cur.payload, cur.hasAlpha, slot.durationMs))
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

                lastFailedQ = quality
                lastProjectedBytes = webpBytes.size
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
                    val durUs = fmt.getLong(MediaFormat.KEY_DURATION)
                    if (durUs > 0L) {
                        return max(0.1, durUs / 1_000_000.0)
                    }
                }
            }
        } catch (_: Exception) {
        } finally {
            try {
                extractor.release()
            } catch (_: Exception) {
            }
        }
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(file.absolutePath)
            val ms = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 1000L
            max(0.1, ms / 1000.0)
        } catch (_: Exception) {
            1.0
        } finally {
            try {
                retriever.release()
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
        shouldAbort: () -> Boolean = { false },
        onFrame: (Bitmap) -> Unit
    ) {
        if (isWebp) {
            streamAnimatedWebpFrames(
                file = mediaFile,
                overlayBitmap = overlayBitmap,
                renderSide = renderSide,
                targetFps = targetFps,
                maxDurationSec = maxDurationSec,
                libWebP = libWebP,
                shouldAbort = shouldAbort,
                onFrame = onFrame
            )
            return
        }
        streamVideoFrames(
            videoFile = mediaFile,
            overlayBitmap = overlayBitmap,
            renderSide = renderSide,
            targetFps = targetFps,
            maxDurationSec = maxDurationSec,
            shouldAbort = shouldAbort,
            onFrame = onFrame
        )
    }

    private fun streamAnimatedWebpFrames(
        file: File,
        overlayBitmap: Bitmap?,
        renderSide: Int,
        targetFps: Int,
        maxDurationSec: Double,
        libWebP: LibWebP,
        shouldAbort: () -> Boolean = { false },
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
                while (!shouldAbort()) {
                    buf.clear()
                    val endMs = libWebP.nativeAnimDecoderNext(handle, buf)
                    if (endMs < 0) break
                    buf.rewind()
                    srcBmp.copyPixelsFromBuffer(buf)
                    while (!shouldAbort() && nextTargetMs < endMs && nextTargetMs <= maxMs) {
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
        shouldAbort: () -> Boolean = { false },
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
            var slotIdx = 0
            val frameIntervalUs = 1_000_000.0 / max(1, targetFps)
            val maxSlots = max(1, (maxDurationSec * targetFps).roundToInt())
            val maxPtsUs = (maxDurationSec * 1_000_000.0).toLong()

            while (!outputDone && !shouldAbort()) {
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
                    var relUs = 0L
                    if (render) {
                        if (firstPtsUs < 0L) firstPtsUs = info.presentationTimeUs
                        relUs = max(0L, info.presentationTimeUs - firstPtsUs)
                        if (slotIdx >= maxSlots || relUs > maxPtsUs + frameIntervalUs.toLong()) {
                            render = false
                            outputDone = true
                        } else if (slotIdx > 0 && relUs < (slotIdx * frameIntervalUs).toLong() - 2000L) {
                            render = false
                        }
                    }
                    decoder.releaseOutputBuffer(outIdx, render)
                    if (render && !shouldAbort()) {
                        try {
                            glProcessor.awaitNewFrame()
                            glProcessor.drawFrame(blankOverlay)
                            readback.clear()
                            glProcessor.readPixels(readback)
                            readback.rewind()
                            outBmp.copyPixelsFromBuffer(readback)
                            onFrame(outBmp)
                            slotIdx++
                            while (!shouldAbort() &&
                                slotIdx < maxSlots &&
                                relUs >= (slotIdx * frameIntervalUs).toLong() + (frameIntervalUs / 2.0).toLong()
                            ) {
                                onFrame(outBmp)
                                slotIdx++
                            }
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
        val out = ByteArray(32 * 32 * 4)
        small.copyPixelsToBuffer(ByteBuffer.wrap(out))
        small.recycle()
        return out
    }

    private fun scaleBitmapToRgba(src: Bitmap, side: Int): ByteArray {
        val bmp = if (src.width == side && src.height == side) src else Bitmap.createScaledBitmap(src, side, side, true)
        val out = ByteArray(side * side * 4)
        bmp.copyPixelsToBuffer(ByteBuffer.wrap(out))
        if (bmp !== src) bmp.recycle()
        return out
    }

    private fun makeConfig(quality: Float, highQuality: Boolean = false): WebPConfig = WebPConfig(
        lossless = false,
        quality = quality,
        method = if (highQuality) 6 else 4,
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
        alphaQuality = if (highQuality) 100 else null,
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
