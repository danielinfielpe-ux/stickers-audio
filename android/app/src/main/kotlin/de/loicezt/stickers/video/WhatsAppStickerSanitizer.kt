package de.loicezt.stickers.video

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Rect
import android.util.Log
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import kotlin.math.max
import kotlin.math.min

/**
 * Validates and, when needed, creates WhatsApp-pack-compliant copies of stickers and the tray icon.
 *
 * WhatsApp's Android third-party pack importer (`ENABLE_STICKER_PACK`) strictly enforces:
 * - Static stickers: 512x512, 1 frame, <= 100 KB
 * - Animated stickers: 512x512, >= 2 frames, every frame >= 8 ms, total duration <= 10,000 ms, <= 500 KB
 * - Tray icon: 96x96 PNG, <= 50 KB
 *
 * Original full-length stickers (e.g. 15s-60s sound stickers) are never modified; sanitized copies
 * are written into [waReadyDir] so WhatsApp's ContentProvider can serve them cleanly.
 */
object WhatsAppStickerSanitizer {
    private const val LOG_TAG = "WASanitizer"
    private const val STICKER_DIM = 512
    private const val TRAY_DIM = 96
    private const val MAX_STATIC_BYTES = 100_000
    private const val MAX_ANIMATED_BYTES = 500_000
    private const val MAX_TRAY_BYTES = 50_000
    private const val MAX_WA_ANIM_DURATION_MS = 9_900
    private const val TARGET_TRIM_DURATION_MS = 9_200
    private const val MIN_WA_FRAME_MS = 10

    data class PrepareResult(
        val trayPath: String,
        val stickerPaths: List<String>,
        val repairedCount: Int,
        val trimmedOver10s: Boolean
    ) {
        fun toMap(): Map<String, Any> = mapOf(
            "trayPath" to trayPath,
            "stickerPaths" to stickerPaths,
            "repairedCount" to repairedCount,
            "trimmedOver10s" to trimmedOver10s
        )
    }

    @Synchronized
    fun preparePack(
        traySourceFile: File,
        trayOutputFile: File,
        stickerFiles: List<File>,
        waReadyDir: File,
        animated: Boolean
    ): PrepareResult {
        waReadyDir.mkdirs()
        // Clear stale sanitized files from previous exports
        waReadyDir.listFiles()?.forEach { it.delete() }

        buildTrayIcon(traySourceFile, trayOutputFile)

        val resultPaths = ArrayList<String>(stickerFiles.size)
        var repairedCount = 0
        var trimmedOver10s = false

        for ((index, file) in stickerFiles.withIndex()) {
            val outFile = File(waReadyDir, "wa_$index.webp")
            val (finalPath, wasRepaired, wasTrimmed) = sanitizeSticker(file, outFile, animated)
            resultPaths.add(finalPath)
            if (wasRepaired) repairedCount++
            if (wasTrimmed) trimmedOver10s = true
        }

        return PrepareResult(
            trayPath = trayOutputFile.absolutePath,
            stickerPaths = resultPaths,
            repairedCount = repairedCount,
            trimmedOver10s = trimmedOver10s
        )
    }

    private fun buildTrayIcon(sourceFile: File, outputFile: File) {
        val rawBmp = decodeFirstFrameBitmap(sourceFile)
            ?: throw IllegalStateException("Could not decode tray icon from ${sourceFile.name}")
        try {
            val trayBmp = Bitmap.createBitmap(TRAY_DIM, TRAY_DIM, Bitmap.Config.ARGB_8888)
            try {
                val canvas = Canvas(trayBmp)
                val scale = min(TRAY_DIM.toFloat() / rawBmp.width, TRAY_DIM.toFloat() / rawBmp.height)
                val dstW = max(1, (rawBmp.width * scale).toInt())
                val dstH = max(1, (rawBmp.height * scale).toInt())
                val left = (TRAY_DIM - dstW) / 2
                val top = (TRAY_DIM - dstH) / 2
                canvas.drawBitmap(
                    rawBmp,
                    null,
                    Rect(left, top, left + dstW, top + dstH),
                    Paint(Paint.FILTER_BITMAP_FLAG)
                )
                val baos = ByteArrayOutputStream()
                trayBmp.compress(Bitmap.CompressFormat.PNG, 100, baos)
                var pngBytes = baos.toByteArray()
                if (pngBytes.size > MAX_TRAY_BYTES) {
                    // Fallback: draw slightly smaller to ensure PNG is strictly <= 50 KB
                    val small = Bitmap.createScaledBitmap(trayBmp, 72, 72, true)
                    val baos2 = ByteArrayOutputStream()
                    small.compress(Bitmap.CompressFormat.PNG, 100, baos2)
                    small.recycle()
                    pngBytes = baos2.toByteArray()
                }
                outputFile.parentFile?.mkdirs()
                outputFile.writeBytes(pngBytes)
            } finally {
                trayBmp.recycle()
            }
        } finally {
            rawBmp.recycle()
        }
    }

    private fun decodeFirstFrameBitmap(file: File): Bitmap? {
        val bytes = file.readBytes()
        if (bytes.size >= 12 &&
            String(bytes, 0, 4) == "RIFF" &&
            String(bytes, 8, 4) == "WEBP"
        ) {
            val libWebP = LibWebP()
            val handle = libWebP.nativeAnimDecoderCreate(bytes)
            if (handle != 0L) {
                try {
                    val info = libWebP.nativeAnimDecoderInfo(handle)
                    if (info != null && info[0] > 0 && info[1] > 0) {
                        val w = info[0]
                        val h = info[1]
                        val buf = ByteBuffer.allocateDirect(w * h * 4)
                        val ts = libWebP.nativeAnimDecoderNext(handle, buf)
                        if (ts >= 0) {
                            buf.rewind()
                            val bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
                            bmp.copyPixelsFromBuffer(buf)
                            return bmp
                        }
                    }
                } finally {
                    libWebP.nativeAnimDecoderDestroy(handle)
                }
            }
        }
        return BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
    }

    private data class DecodedFrame(val rgba: ByteArray, val startMs: Int, val durationMs: Int)

    private fun sanitizeSticker(
        sourceFile: File,
        outFile: File,
        animated: Boolean
    ): Triple<String, Boolean, Boolean> {
        val bytes = sourceFile.readBytes()
        val libWebP = LibWebP()
        val handle = libWebP.nativeAnimDecoderCreate(bytes)
        if (handle == 0L) {
            Log.w(LOG_TAG, "Could not open ${sourceFile.name} with WebPAnimDecoder, passing as-is")
            return Triple(sourceFile.absolutePath, false, false)
        }

        var canvasW = 0
        var canvasH = 0
        var frameCount = 0
        var totalDurationMs = 0
        var minFrameDurationMs = Int.MAX_VALUE
        val frames = ArrayList<DecodedFrame>()

        try {
            val info = libWebP.nativeAnimDecoderInfo(handle)
                ?: return Triple(sourceFile.absolutePath, false, false)
            canvasW = info[0]
            canvasH = info[1]
            frameCount = info[2]

            val buf = ByteBuffer.allocateDirect(canvasW * canvasH * 4)
            var prevEndMs = 0
            while (true) {
                buf.clear()
                val endMs = libWebP.nativeAnimDecoderNext(handle, buf)
                if (endMs < 0) break
                val dur = endMs - prevEndMs
                if (dur < minFrameDurationMs) minFrameDurationMs = dur
                val copy = ByteArray(canvasW * canvasH * 4)
                buf.rewind()
                buf.get(copy)
                frames.add(DecodedFrame(copy, prevEndMs, dur))
                prevEndMs = endMs
            }
            totalDurationMs = prevEndMs
        } finally {
            libWebP.nativeAnimDecoderDestroy(handle)
        }

        val isDimensionsValid = canvasW == STICKER_DIM && canvasH == STICKER_DIM
        val isSizeValid = bytes.size <= (if (animated) MAX_ANIMATED_BYTES else MAX_STATIC_BYTES)
        val isFrameStructureValid = if (animated) {
            frameCount >= 2 &&
                frames.size >= 2 &&
                minFrameDurationMs >= MIN_WA_FRAME_MS &&
                totalDurationMs in 100..MAX_WA_ANIM_DURATION_MS
        } else {
            frameCount == 1
        }

        if (isDimensionsValid && isSizeValid && isFrameStructureValid) {
            return Triple(sourceFile.absolutePath, false, false)
        }

        Log.i(
            LOG_TAG,
            "Sanitizing ${sourceFile.name} for WhatsApp: ${canvasW}x$canvasH, ${bytes.size}B, " +
                "frames=$frameCount, dur=${totalDurationMs}ms, minFrame=${minFrameDurationMs}ms, animated=$animated"
        )

        if (!animated) {
            val firstRgba = fitFrameTo512Rgba(frames.first().rgba, canvasW, canvasH)
            val encoded = encodeStaticUnderLimit(libWebP, firstRgba)
            outFile.writeBytes(encoded)
            return Triple(outFile.absolutePath, true, false)
        }

        // Animated sticker repair / trim to <= 9.6s for WhatsApp pack compatibility
        val wasTrimmed = totalDurationMs > MAX_WA_ANIM_DURATION_MS
        val selectedFrames = ArrayList<DecodedFrame>()
        var accMs = 0
        for (f in frames) {
            val safeDur = f.durationMs.coerceIn(16, 2000)
            if (selectedFrames.isNotEmpty() && accMs + safeDur > TARGET_TRIM_DURATION_MS) {
                break
            }
            selectedFrames.add(DecodedFrame(fitFrameTo512Rgba(f.rgba, canvasW, canvasH), accMs, safeDur))
            accMs += safeDur
        }

        if (selectedFrames.isEmpty()) {
            return Triple(sourceFile.absolutePath, false, false)
        }
        if (selectedFrames.size == 1) {
            // WhatsApp animated packs require at least 2 frames
            val only = selectedFrames.first()
            selectedFrames.clear()
            selectedFrames.add(DecodedFrame(only.rgba, 0, 500))
            selectedFrames.add(DecodedFrame(only.rgba, 500, 500))
        }

        val encoded = encodeAnimatedUnderLimit(libWebP, selectedFrames)
        outFile.writeBytes(encoded)
        return Triple(outFile.absolutePath, true, wasTrimmed)
    }

    private fun fitFrameTo512Rgba(srcRgba: ByteArray, w: Int, h: Int): ByteArray {
        if (w == STICKER_DIM && h == STICKER_DIM) return srcRgba
        val srcBmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        srcBmp.copyPixelsFromBuffer(ByteBuffer.wrap(srcRgba))
        val dstBmp = Bitmap.createBitmap(STICKER_DIM, STICKER_DIM, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(dstBmp)
        val scale = min(STICKER_DIM.toFloat() / w, STICKER_DIM.toFloat() / h)
        val dstW = max(1, (w * scale).toInt())
        val dstH = max(1, (h * scale).toInt())
        val left = (STICKER_DIM - dstW) / 2
        val top = (STICKER_DIM - dstH) / 2
        canvas.drawBitmap(srcBmp, null, Rect(left, top, left + dstW, top + dstH), Paint(Paint.FILTER_BITMAP_FLAG))
        val out = ByteArray(STICKER_DIM * STICKER_DIM * 4)
        dstBmp.copyPixelsToBuffer(ByteBuffer.wrap(out))
        srcBmp.recycle()
        dstBmp.recycle()
        return out
    }

    private fun encodeStaticUnderLimit(libWebP: LibWebP, rgba: ByteArray): ByteArray {
        val qualities = listOf(80f, 60f, 40f, 25f, 12f, 5f)
        var last: ByteArray? = null
        for (q in qualities) {
            val cfg = makeConfig(q)
            val bytes = libWebP.nativeEncodeStill(rgba, STICKER_DIM, STICKER_DIM, cfg)
            if (bytes != null) {
                last = bytes
                if (bytes.size <= MAX_STATIC_BYTES) return bytes
            }
        }
        return last ?: throw IllegalStateException("Failed to encode static sticker under 100 KB")
    }

    private fun encodeAnimatedUnderLimit(libWebP: LibWebP, frames: List<DecodedFrame>): ByteArray {
        val attempts = listOf(
            Pair(1, 55f),
            Pair(1, 35f),
            Pair(1, 20f),
            Pair(2, 20f),
            Pair(2, 10f),
            Pair(3, 8f),
            Pair(4, 4f)
        )
        val directBuf = ByteBuffer.allocateDirect(STICKER_DIM * STICKER_DIM * 4)
        var last: ByteArray? = null

        for ((step, q) in attempts) {
            val sampled = ArrayList<DecodedFrame>()
            var idx = 0
            var ts = 0
            while (idx < frames.size) {
                var dur = 0
                for (k in idx until min(idx + step, frames.size)) {
                    dur += frames[k].durationMs
                }
                dur = dur.coerceIn(16, 2000)
                if (sampled.isNotEmpty() && ts + dur * 2 > MAX_WA_ANIM_DURATION_MS) break
                sampled.add(DecodedFrame(frames[idx].rgba, ts, dur))
                ts += dur
                idx += step
            }
            if (sampled.size < 2 && frames.size >= 2) {
                sampled.clear()
                sampled.add(DecodedFrame(frames.first().rgba, 0, 250))
                sampled.add(DecodedFrame(frames.last().rgba, 250, 250))
            }

            if (!libWebP.nativeInitEncoder(STICKER_DIM, STICKER_DIM, makeConfig(q))) {
                continue
            }
            val encoded = try {
                for (f in sampled) {
                    directBuf.clear()
                    directBuf.put(f.rgba)
                    directBuf.rewind()
                    libWebP.nativeAddFrame(directBuf, f.startMs)
                }
                libWebP.nativeReleaseEncoder()
            } catch (e: Exception) {
                try {
                    libWebP.nativeReleaseEncoder()
                } catch (_: Exception) {
                }
                throw e
            }
            if (encoded != null) {
                last = encoded
                if (encoded.size <= MAX_ANIMATED_BYTES) return encoded
            }
        }
        return last ?: throw IllegalStateException("Failed to sanitize animated sticker for WhatsApp")
    }

    /**
     * Prepares a WebP sticker for direct WhatsApp sound-sticker delivery (protobuf field 26).
     * Unlike third-party sticker packs, direct sound stickers support up to 60s, require <= 500 KB,
     * and work best as animated WebP (>= 2 frames) matching the audio length.
     *
     * If [sourceFile] is already an animated WebP <= 500 KB, it is returned untouched.
     * If [sourceFile] is a static 1-frame WebP, it is wrapped into a tiny 2-frame animated WebP
     * spanning [durationMs] so WhatsApp plays the full attached audio cleanly.
     */
    @Synchronized
    fun prepareForSoundBridge(sourceFile: File, outFile: File, durationMs: Int): String {
        val bytes = sourceFile.readBytes()
        val libWebP = LibWebP()
        val handle = libWebP.nativeAnimDecoderCreate(bytes)
        if (handle == 0L) return sourceFile.absolutePath

        var canvasW = 0
        var canvasH = 0
        var frameCount = 0
        var firstRgba: ByteArray? = null
        try {
            val info = libWebP.nativeAnimDecoderInfo(handle) ?: return sourceFile.absolutePath
            canvasW = info[0]
            canvasH = info[1]
            frameCount = info[2]
            if (frameCount >= 2 && canvasW == STICKER_DIM && canvasH == STICKER_DIM && bytes.size <= MAX_ANIMATED_BYTES) {
                return sourceFile.absolutePath
            }
            if (frameCount <= 1) {
                val buf = ByteBuffer.allocateDirect(canvasW * canvasH * 4)
                if (libWebP.nativeAnimDecoderNext(handle, buf) >= 0) {
                    buf.rewind()
                    firstRgba = ByteArray(canvasW * canvasH * 4).also { buf.get(it) }
                }
            }
        } finally {
            libWebP.nativeAnimDecoderDestroy(handle)
        }

        if (firstRgba == null) {
            return sourceFile.absolutePath
        }

        val fitted = fitFrameTo512Rgba(firstRgba, canvasW, canvasH)
        val totalMs = durationMs.coerceIn(500, 60_000)
        val halfMs = max(100, totalMs / 2)
        val directBuf = ByteBuffer.allocateDirect(STICKER_DIM * STICKER_DIM * 4)
        for (q in listOf(75f, 55f, 35f, 20f)) {
            if (!libWebP.nativeInitEncoder(STICKER_DIM, STICKER_DIM, makeConfig(q))) continue
            val encoded = try {
                directBuf.clear(); directBuf.put(fitted); directBuf.rewind()
                libWebP.nativeAddFrame(directBuf, 0)
                directBuf.clear(); directBuf.put(fitted); directBuf.rewind()
                libWebP.nativeAddFrame(directBuf, halfMs)
                libWebP.nativeReleaseEncoder()
            } catch (e: Exception) {
                try {
                    libWebP.nativeReleaseEncoder()
                } catch (_: Exception) {
                }
                throw e
            }
            if (encoded != null && encoded.size <= MAX_ANIMATED_BYTES) {
                outFile.parentFile?.mkdirs()
                outFile.writeBytes(encoded)
                return outFile.absolutePath
            }
        }
        return sourceFile.absolutePath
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
