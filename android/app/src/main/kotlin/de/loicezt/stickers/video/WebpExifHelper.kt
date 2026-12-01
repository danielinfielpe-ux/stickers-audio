package de.loicezt.stickers.video

import android.util.Base64
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest
import java.util.UUID

/**
 * WebP container & WhatsApp EXIF helper ported directly from `WA-audio-stickers/extension/src/convert.js`:
 * - Parses RIFF/WEBP chunks
 * - Builds WhatsApp's big-endian TIFF EXIF block with tag 0x5741 ("WA") containing JSON metadata
 *   (`sticker-pack-id`, `sticker-pack-name`, `sticker-pack-publisher`, `emojis`, `sound-sha256`)
 * - Assembles animated WebP (`VP8X` + `ANIM` + `ANMF` frames + `EXIF`) from independent still WebP frames
 * - Wraps static WebP images into a 1-frame animated WebP with audio duration when sending sound stickers
 * - Retags an existing WebP file with fresh WhatsApp EXIF without re-encoding pixels
 */
object WebpExifHelper {

    data class Chunk(val fourcc: String, val data: ByteArray)

    data class EncodedFrame(
        val payload: ByteArray,
        val hasAlpha: Boolean,
        var durationMs: Int
    )

    fun sha256Base64(bytes: ByteArray): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
        return Base64.encodeToString(digest, Base64.NO_WRAP)
    }

    /**
     * Deterministic pack UUID for (packName, publisher) matching `WA-audio-stickers` `packIdFor`.
     */
    fun packIdFor(packName: String, publisher: String): String {
        val cleanName = packName.trim().take(128)
        val cleanPub = publisher.trim().take(128)
        if (cleanName.isEmpty() && cleanPub.isEmpty()) {
            return UUID.randomUUID().toString()
        }
        val hash = MessageDigest.getInstance("SHA-256")
            .digest("stickers-con-sonido|$cleanName|$cleanPub".toByteArray(Charsets.UTF_8))
        val hex = StringBuilder(32)
        for (i in 0 until 16) {
            hex.append(String.format("%02x", hash[i]))
        }
        val s = hex.toString()
        return "${s.substring(0, 8)}-${s.substring(8, 12)}-${s.substring(12, 16)}-${s.substring(16, 20)}-${s.substring(20, 32)}"
    }

    /**
     * Builds the big-endian TIFF EXIF block with tag 0x5741 ("WA") used by WhatsApp stickers.
     */
    fun buildWhatsAppExif(
        packName: String = "",
        publisher: String = "",
        emojis: List<String> = listOf("🔊"),
        soundSha256: String? = null
    ): ByteArray {
        val cleanName = packName.trim().take(128)
        val cleanPub = publisher.trim().take(128)
        val meta = JSONObject().apply {
            put("sticker-pack-id", packIdFor(cleanName, cleanPub))
            if (cleanName.isNotEmpty()) put("sticker-pack-name", cleanName)
            if (cleanPub.isNotEmpty()) put("sticker-pack-publisher", cleanPub)
            val emojiArr = JSONArray()
            if (emojis.isEmpty()) {
                emojiArr.put("🔊")
            } else {
                for (e in emojis.take(3)) emojiArr.put(e)
            }
            put("emojis", emojiArr)
            if (!soundSha256.isNullOrEmpty()) {
                put("sound-sha256", soundSha256)
            }
        }
        val jsonBytes = meta.toString().toByteArray(Charsets.UTF_8)
        val out = ByteArray(26 + jsonBytes.size)
        val bb = ByteBuffer.wrap(out).order(ByteOrder.BIG_ENDIAN)
        out[0] = 0x4D // 'M'
        out[1] = 0x4D // 'M'
        out[2] = 0x00
        out[3] = 0x2A
        bb.putInt(4, 8)               // IFD0 offset
        bb.putShort(8, 1)             // 1 entry
        bb.putShort(10, 0x5741)       // Tag "WA"
        bb.putShort(12, 7)            // Type UNDEFINED
        bb.putInt(14, jsonBytes.size) // Count
        bb.putInt(18, 26)             // Value offset
        bb.putInt(22, 0)              // Next IFD = 0
        System.arraycopy(jsonBytes, 0, out, 26, jsonBytes.size)
        return out
    }

    fun readChunks(bytes: ByteArray): List<Chunk> {
        if (bytes.size < 12 ||
            String(bytes, 0, 4, Charsets.US_ASCII) != "RIFF" ||
            String(bytes, 8, 4, Charsets.US_ASCII) != "WEBP"
        ) {
            throw IllegalArgumentException("Invalid WebP file")
        }
        val bb = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
        val chunks = ArrayList<Chunk>()
        var i = 12
        while (i + 8 <= bytes.size) {
            val fourcc = String(bytes, i, 4, Charsets.US_ASCII)
            val size = bb.getInt(i + 4)
            if (size < 0 || i + 8 + size > bytes.size) break
            val data = bytes.copyOfRange(i + 8, i + 8 + size)
            chunks.add(Chunk(fourcc, data))
            i += 8 + size + (size and 1)
        }
        return chunks
    }

    /**
     * Extracts image bitstream sub-chunks (`ALPH`, `VP8 `, `VP8L`) from a single-frame WebP file.
     */
    fun extractImagePayload(stillWebpBytes: ByteArray): Pair<ByteArray, Boolean> {
        val parts = readChunks(stillWebpBytes).filter {
            it.fourcc == "ALPH" || it.fourcc == "VP8 " || it.fourcc == "VP8L"
        }
        if (parts.none { it.fourcc == "VP8 " || it.fourcc == "VP8L" }) {
            throw IllegalArgumentException("WebP frame has no image data")
        }
        val baos = ByteArrayOutputStream()
        for (c in parts) {
            writeChunk(baos, c.fourcc, c.data)
        }
        val hasAlpha = parts.any { it.fourcc == "ALPH" || it.fourcc == "VP8L" }
        return baos.toByteArray() to hasAlpha
    }

    /**
     * Assembles independent frames into an infinitely looping animated WebP with optional EXIF.
     */
    fun buildAnimatedWebp(frames: List<EncodedFrame>, side: Int, exif: ByteArray?): ByteArray {
        require(frames.isNotEmpty()) { "Animated WebP requires at least one frame" }
        val anyAlpha = frames.any { it.hasAlpha }
        val vp8x = ByteArray(10)
        vp8x[0] = (0x02 or (if (anyAlpha) 0x10 else 0) or (if (exif != null) 0x08 else 0)).toByte()
        putU24(vp8x, 4, side - 1)
        putU24(vp8x, 7, side - 1)
        val anim = ByteArray(6) // transparent bg, loop=0 (infinite)

        val body = ByteArrayOutputStream()
        body.write("WEBP".toByteArray(Charsets.US_ASCII))
        writeChunk(body, "VP8X", vp8x)
        writeChunk(body, "ANIM", anim)

        for (f in frames) {
            val anmf = ByteArrayOutputStream(16 + f.payload.size)
            val hdr = ByteArray(16)
            putU24(hdr, 0, 0)
            putU24(hdr, 3, 0)
            putU24(hdr, 6, side - 1)
            putU24(hdr, 9, side - 1)
            putU24(hdr, 12, f.durationMs.coerceIn(1, 0xFFFFFF))
            hdr[15] = 0x02 // no blending (replace canvas), no dispose
            anmf.write(hdr)
            anmf.write(f.payload)
            writeChunk(body, "ANMF", anmf.toByteArray())
        }
        if (exif != null) {
            writeChunk(body, "EXIF", exif)
        }
        return wrapRiff(body.toByteArray())
    }

    /**
     * Wraps a static WebP into a 1-frame animated WebP lasting [durationMs] (matching
     * `WA-audio-stickers`, since WhatsApp plays sound stickers reliably on animated WebP).
     */
    fun wrapStillAsAnimatedWebp(stillWebpBytes: ByteArray, side: Int, durationMs: Int, exif: ByteArray?): ByteArray {
        val (payload, hasAlpha) = extractImagePayload(stillWebpBytes)
        val frame = EncodedFrame(payload, hasAlpha, durationMs.coerceIn(100, 0xFFFFFF))
        return buildAnimatedWebp(listOf(frame), side, exif)
    }

    /**
     * Replaces or appends the `EXIF` chunk of an existing WebP file without re-encoding image pixels.
     * If [forceAnimatedForSound] is true and the input is a static WebP, wraps it into a 1-frame
     * animated WebP lasting [durationMs] so WhatsApp clients play its sound track.
     */
    fun retagWebp(
        webpBytes: ByteArray,
        exif: ByteArray,
        forceAnimatedForSound: Boolean = false,
        durationMs: Int = 3000
    ): ByteArray {
        val chunks = readChunks(webpBytes).filter { it.fourcc != "EXIF" }.toMutableList()
        val hasAnim = chunks.any { it.fourcc == "ANIM" || it.fourcc == "ANMF" }
        val libWebP = LibWebP()
        val info = libWebP.nativeGetInfo(webpBytes)
        val width = info?.getOrNull(0) ?: 512
        val height = info?.getOrNull(1) ?: 512

        if (!hasAnim && forceAnimatedForSound && width == height) {
            return wrapStillAsAnimatedWebp(webpBytes, width, durationMs, exif)
        }

        val body = ByteArrayOutputStream()
        body.write("WEBP".toByteArray(Charsets.US_ASCII))

        val vp8xIdx = chunks.indexOfFirst { it.fourcc == "VP8X" }
        if (vp8xIdx >= 0) {
            val d = chunks[vp8xIdx].data.copyOf()
            if (d.isNotEmpty()) d[0] = (d[0].toInt() or 0x08).toByte()
            chunks[vp8xIdx] = Chunk("VP8X", d)
            for (c in chunks) writeChunk(body, c.fourcc, c.data)
        } else {
            // Simple VP8/VP8L file without VP8X header: prepend VP8X so EXIF is valid
            val hasAlpha = chunks.any { it.fourcc == "ALPH" || it.fourcc == "VP8L" }
            val vp8x = ByteArray(10)
            vp8x[0] = ((if (hasAlpha) 0x10 else 0) or 0x08).toByte()
            putU24(vp8x, 4, (width - 1).coerceAtLeast(0))
            putU24(vp8x, 7, (height - 1).coerceAtLeast(0))
            writeChunk(body, "VP8X", vp8x)
            for (c in chunks) writeChunk(body, c.fourcc, c.data)
        }
        writeChunk(body, "EXIF", exif)
        return wrapRiff(body.toByteArray())
    }

    private fun wrapRiff(webpBody: ByteArray): ByteArray {
        val out = ByteArray(8 + webpBody.size)
        out[0] = 'R'.code.toByte()
        out[1] = 'I'.code.toByte()
        out[2] = 'F'.code.toByte()
        out[3] = 'F'.code.toByte()
        ByteBuffer.wrap(out, 4, 4).order(ByteOrder.LITTLE_ENDIAN).putInt(webpBody.size)
        System.arraycopy(webpBody, 0, out, 8, webpBody.size)
        return out
    }

    private fun writeChunk(out: ByteArrayOutputStream, fourcc: String, data: ByteArray) {
        out.write(fourcc.toByteArray(Charsets.US_ASCII), 0, 4)
        val sizeBytes = ByteArray(4)
        ByteBuffer.wrap(sizeBytes).order(ByteOrder.LITTLE_ENDIAN).putInt(data.size)
        out.write(sizeBytes)
        out.write(data)
        if ((data.size and 1) != 0) {
            out.write(0)
        }
    }

    private fun putU24(arr: ByteArray, offset: Int, value: Int) {
        arr[offset] = (value and 0xFF).toByte()
        arr[offset + 1] = ((value ushr 8) and 0xFF).toByte()
        arr[offset + 2] = ((value ushr 16) and 0xFF).toByte()
    }
}
