package de.loicezt.stickers.audio

import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.min
import kotlin.random.Random

/**
 * Pure-Kotlin RFC 3533 + RFC 7845 Ogg/Opus container writer ported directly from
 * `WA-audio-stickers/extension/src/convert.js` (`oggCrc`, `oggPage`, `buildOggOpus`).
 *
 * Bypasses Android's inconsistent `MediaMuxer(MUXER_OUTPUT_OGG)` so generated `.ogg`
 * tracks always carry clean `OpusHead` + `OpusTags` headers, accurate pre-skip &
 * granule positions, and standard 20 ms Opus framing compatible with WhatsApp.
 */
object OggOpusWriter {

    private const val VENDOR_NAME = "StickersApp"

    private val CRC_TABLE: IntArray = IntArray(256) { i ->
        var r = i shl 24
        for (j in 0 until 8) {
            r = if ((r and 0x80000000.toInt()) != 0) {
                (r shl 1) xor 0x04C11DB7
            } else {
                r shl 1
            }
        }
        r
    }

    fun oggCrc(bytes: ByteArray): Int {
        var c = 0
        for (b in bytes) {
            c = (c shl 8) xor CRC_TABLE[((c ushr 24) xor (b.toInt() and 0xFF)) and 0xFF]
        }
        return c
    }

    fun oggPage(
        headerType: Int,
        granule: Long,
        serial: Int,
        seq: Int,
        packets: List<ByteArray>
    ): ByteArray {
        val lacing = ArrayList<Int>(packets.size + 4)
        var dataLen = 0
        for (p in packets) {
            dataLen += p.size
            var rem = p.size
            while (rem >= 255) {
                lacing.add(255)
                rem -= 255
            }
            lacing.add(rem)
        }
        require(lacing.size <= 255) { "Ogg page lacing exceeded 255 segments (${lacing.size})" }

        val page = ByteArray(27 + lacing.size + dataLen)
        val bb = ByteBuffer.wrap(page).order(ByteOrder.LITTLE_ENDIAN)
        page[0] = 'O'.code.toByte()
        page[1] = 'g'.code.toByte()
        page[2] = 'g'.code.toByte()
        page[3] = 'S'.code.toByte()
        page[4] = 0 // capture version
        page[5] = headerType.toByte()
        bb.putLong(6, granule)
        bb.putInt(14, serial)
        bb.putInt(18, seq)
        bb.putInt(22, 0) // CRC placeholder
        page[26] = lacing.size.toByte()
        for (i in lacing.indices) {
            page[27 + i] = lacing[i].toByte()
        }
        var offset = 27 + lacing.size
        for (p in packets) {
            System.arraycopy(p, 0, page, offset, p.size)
            offset += p.size
        }
        bb.putInt(22, oggCrc(page))
        return page
    }

    /**
     * Wraps raw 20 ms Opus [packets] (960 samples/channel at 48 kHz) into a standard
     * RFC 7845 Ogg/Opus byte array.
     */
    fun buildOggOpus(
        packets: List<ByteArray>,
        preSkip: Int = 312,
        totalSamples: Int,
        channels: Int = 1,
        sampleRate: Int = 48_000
    ): ByteArray {
        require(packets.isNotEmpty()) { "Opus stream requires at least one packet" }
        val serial = Random.nextInt()

        val head = ByteArray(19)
        "OpusHead".toByteArray(Charsets.US_ASCII).copyInto(head, 0)
        head[8] = 1 // RFC 7845 version 1
        head[9] = channels.toByte()
        ByteBuffer.wrap(head, 10, 2).order(ByteOrder.LITTLE_ENDIAN).putShort(preSkip.coerceIn(0, 65535).toShort())
        ByteBuffer.wrap(head, 12, 4).order(ByteOrder.LITTLE_ENDIAN).putInt(sampleRate)
        // output gain (offset 16..17) = 0, channel mapping family (offset 18) = 0

        val vendorBytes = VENDOR_NAME.toByteArray(Charsets.UTF_8)
        val tags = ByteArray(8 + 4 + vendorBytes.size + 4)
        "OpusTags".toByteArray(Charsets.US_ASCII).copyInto(tags, 0)
        ByteBuffer.wrap(tags, 8, 4).order(ByteOrder.LITTLE_ENDIAN).putInt(vendorBytes.size)
        vendorBytes.copyInto(tags, 12)
        // user comment list length = 0

        val out = ByteArrayOutputStream(packets.sumOf { it.size + 4 } + 256)
        out.write(oggPage(0x02, 0L, serial, 0, listOf(head)))
        out.write(oggPage(0x00, 0L, serial, 1, listOf(tags)))

        val safePreSkip = preSkip.coerceAtLeast(0).toLong()
        val finalGranule = safePreSkip + totalSamples.coerceAtLeast(1).toLong()
        var seq = 2
        var idx = 0
        var emittedPackets = 0

        while (idx < packets.size) {
            val pagePackets = ArrayList<ByteArray>(50)
            var segCount = 0
            while (idx < packets.size && pagePackets.size < 50) {
                val p = packets[idx]
                val neededSegs = (p.size / 255) + 1
                if (segCount + neededSegs > 255 && pagePackets.isNotEmpty()) break
                pagePackets.add(p)
                segCount += neededSegs
                idx++
            }
            emittedPackets += pagePackets.size
            val isLast = (idx >= packets.size)
            val granule = if (isLast) {
                finalGranule
            } else {
                min(finalGranule, safePreSkip + emittedPackets.toLong() * 960L)
            }
            out.write(oggPage(if (isLast) 0x04 else 0x00, granule, serial, seq++, pagePackets))
        }

        return out.toByteArray()
    }

    /**
     * Checks whether [bytes] was already encoded by our clean RFC 7845 writer
     * (starts with `"OggS"`, contains `"OpusHead"` in page 0 and `"StickersApp"` in page 1).
     */
    fun isCleanStickersAppOgg(bytes: ByteArray): Boolean {
        if (bytes.size < 96) return false
        if (bytes[0] != 'O'.code.toByte() ||
            bytes[1] != 'g'.code.toByte() ||
            bytes[2] != 'g'.code.toByte() ||
            bytes[3] != 'S'.code.toByte()
        ) {
            return false
        }
        val headerWindow = String(bytes, 0, min(bytes.size, 256), Charsets.ISO_8859_1)
        return headerWindow.contains("OpusHead") && headerWindow.contains(VENDOR_NAME)
    }
}
