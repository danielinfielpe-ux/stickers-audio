package de.loicezt.stickers.audio

import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.media.MediaMuxer
import android.os.Build
import android.util.Log
import de.loicezt.stickers.video.WebpExifHelper
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Local Android audio engine for sound stickers (up to 60 seconds):
 * - Probes audio tracks in audio or video files (MP3, WAV, M4A, AAC, OGG, MP4, MOV, MKV, WebM)
 * - Computes streaming waveforms for UI trimming and 64-bar WhatsApp/bundle waveforms
 * - Extracts, trims, resamples to 48 kHz mono, pads/clips to exact duration, and encodes
 *   to Ogg/Opus (API 29+) with automatic AAC/M4A fallback on older or constrained devices.
 */
object AudioEngine {
    private const val LOG_TAG = "AudioEngine"

    const val MIN_AUDIO_MS = 100L
    const val MAX_AUDIO_MS = 60_000L
    const val TARGET_SAMPLE_RATE = 48_000
    const val DEFAULT_OPUS_KBPS = 32
    const val EXPORT_WAVEFORM_BARS = 64
    const val PREVIEW_WAVEFORM_BARS = 128

    data class AudioProbeResult(
        val hasAudio: Boolean,
        val durationMs: Long = 0L,
        val sampleRate: Int = 0,
        val channels: Int = 0,
        val mimeType: String? = null
    ) {
        fun toMap(): Map<String, Any?> = mapOf(
            "hasAudio" to hasAudio,
            "durationMs" to durationMs,
            "sampleRate" to sampleRate,
            "channels" to channels,
            "mimeType" to mimeType
        )
    }

    data class EncodedAudioResult(
        val outputPath: String,
        val mimeType: String,
        val extension: String,
        val durationMs: Long,
        val waveform: List<Int>,
        val sizeBytes: Long,
        val soundSha256: String,
        val channels: Int = 1,
        val bitrateKbps: Int = DEFAULT_OPUS_KBPS
    ) {
        fun toMap(): Map<String, Any?> = mapOf(
            "outputPath" to outputPath,
            "mimeType" to mimeType,
            "extension" to extension,
            "durationMs" to durationMs,
            "waveform" to waveform,
            "sizeBytes" to sizeBytes,
            "soundSha256" to soundSha256,
            "channels" to channels,
            "bitrateKbps" to bitrateKbps
        )
    }

    fun probeAudio(file: File): AudioProbeResult {
        if (!file.exists()) return AudioProbeResult(hasAudio = false)
        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(file.absolutePath)
            val audioTrackIndex = findAudioTrack(extractor)
            if (audioTrackIndex < 0) return AudioProbeResult(hasAudio = false)

            val format = extractor.getTrackFormat(audioTrackIndex)
            val mime = format.getString(MediaFormat.KEY_MIME)
            val sampleRate = if (format.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            } else {
                TARGET_SAMPLE_RATE
            }
            val channels = if (format.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                format.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
            } else {
                1
            }
            var durationMs = if (format.containsKey(MediaFormat.KEY_DURATION)) {
                format.getLong(MediaFormat.KEY_DURATION) / 1000L
            } else {
                0L
            }
            if (durationMs <= 0L) {
                val retriever = MediaMetadataRetriever()
                try {
                    retriever.setDataSource(file.absolutePath)
                    durationMs = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
                        ?.toLongOrNull() ?: 0L
                } catch (_: Exception) {
                } finally {
                    try {
                        retriever.release()
                    } catch (_: Exception) {
                    }
                }
            }
            return AudioProbeResult(
                hasAudio = true,
                durationMs = max(0L, durationMs),
                sampleRate = sampleRate,
                channels = channels,
                mimeType = mime
            )
        } catch (e: Exception) {
            Log.w(LOG_TAG, "probeAudio failed for ${file.name}: ${e.message}")
            return AudioProbeResult(hasAudio = false)
        } finally {
            try {
                extractor.release()
            } catch (_: Exception) {
            }
        }
    }

    /**
     * Streams decoded mono audio directly into [bars] amplitude buckets so even long files
     * (e.g. 3 minutes) do not allocate large PCM buffers in memory.
     */
    fun analyzeWaveform(file: File, bars: Int = PREVIEW_WAVEFORM_BARS): Map<String, Any?> {
        val probe = probeAudio(file)
        if (!probe.hasAudio || probe.durationMs <= 0L) {
            return mapOf(
                "durationMs" to probe.durationMs,
                "waveform" to List(bars) { 0 }
            )
        }

        val safeBars = bars.coerceIn(16, 1024)
        val sums = DoubleArray(safeBars)
        val counts = LongArray(safeBars)
        val durationUs = max(1L, probe.durationMs * 1000L)

        streamDecodedMonoSamples(
            file = file,
            startMs = 0L,
            endMs = min(probe.durationMs, 300_000L), // Cap preview scan at 5 minutes
            onChunk = { samples, count, sampleRate, chunkStartUs ->
                val usPerSample = 1_000_000.0 / max(1, sampleRate)
                for (i in 0 until count) {
                    val sampleTimeUs = chunkStartUs + (i * usPerSample).toLong()
                    val bar = ((sampleTimeUs.toDouble() / durationUs.toDouble()) * safeBars)
                        .toInt()
                        .coerceIn(0, safeBars - 1)
                    sums[bar] += abs(samples[i].toInt())
                    counts[bar]++
                }
            }
        )

        val levels = DoubleArray(safeBars) { i ->
            if (counts[i] > 0L) sums[i] / counts[i] else 0.0
        }
        val peak = levels.maxOrNull()?.takeIf { it > 0.0 } ?: 1.0
        val normalized = levels.map { ((it / peak) * 100.0).roundToInt().coerceIn(0, 100) }

        return mapOf(
            "durationMs" to probe.durationMs,
            "waveform" to normalized
        )
    }

    /**
     * Decodes `[startMs, endMs]` from [file] to mono PCM 16-bit resampled to [targetSampleRate],
     * padded with silence or trimmed to exact `expectedDurationMs` length.
     */
    fun decodeToExactMonoPcm(
        file: File,
        startMs: Long,
        endMs: Long,
        targetSampleRate: Int = TARGET_SAMPLE_RATE,
        leadMs: Long = 0L
    ): ShortArray {
        val clampedStart = max(0L, startMs)
        val clampedEnd = max(clampedStart + MIN_AUDIO_MS, min(endMs, clampedStart + MAX_AUDIO_MS))
        val targetDurationMs = (clampedEnd - clampedStart).coerceIn(MIN_AUDIO_MS, MAX_AUDIO_MS)
        val expectedSamples = ((targetDurationMs * targetSampleRate) / 1000L).toInt().coerceAtLeast(1)

        val decodeStart = clampedStart + max(0L, leadMs)
        val decodeEnd = clampedEnd + max(0L, leadMs)

        val collected = ArrayList<ShortArray>()
        var totalDecoded = 0
        var srcSampleRate = targetSampleRate

        streamDecodedMonoSamples(
            file = file,
            startMs = decodeStart,
            endMs = decodeEnd,
            onChunk = { samples, count, sr, _ ->
                srcSampleRate = sr
                if (count > 0) {
                    val copy = samples.copyOf(count)
                    collected.add(copy)
                    totalDecoded += count
                }
            }
        )

        if (totalDecoded == 0) {
            return ShortArray(expectedSamples)
        }

        // Flatten decoded samples at srcSampleRate
        val rawMono = ShortArray(totalDecoded)
        var offset = 0
        for (chunk in collected) {
            chunk.copyInto(rawMono, offset)
            offset += chunk.size
        }

        // Linear resample to targetSampleRate and fit exactly into expectedSamples (pad/trim)
        val out = ShortArray(expectedSamples)
        if (srcSampleRate == targetSampleRate) {
            val toCopy = min(rawMono.size, expectedSamples)
            rawMono.copyInto(out, 0, 0, toCopy)
            return out
        }

        val ratio = srcSampleRate.toDouble() / targetSampleRate.toDouble()
        val maxSrcIdx = rawMono.size - 1
        for (i in 0 until expectedSamples) {
            val srcPos = i * ratio
            val idx = floor(srcPos).toInt()
            if (idx >= rawMono.size) break
            val frac = srcPos - idx
            val s0 = rawMono[idx].toDouble()
            val s1 = rawMono[min(idx + 1, maxSrcIdx)].toDouble()
            val interp = s0 + (s1 - s0) * frac
            out[i] = interp.roundToInt().coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt()).toShort()
        }
        return out
    }

    /**
     * Computes a [bars]-point waveform scaled 0..100 from mono 16-bit PCM
     * (matching WhatsApp / whatsapp-sound-sticker-bot waveform format).
     */
    fun computeWaveformFromMonoPcm(pcm: ShortArray, bars: Int = EXPORT_WAVEFORM_BARS): List<Int> {
        if (pcm.isEmpty()) return List(bars) { 0 }
        val perBar = max(1, pcm.size / bars)
        val levels = DoubleArray(bars)
        for (bar in 0 until bars) {
            val from = bar * perBar
            if (from >= pcm.size) break
            val to = min(pcm.size, from + perBar)
            var sum = 0.0
            for (i in from until to) {
                sum += abs(pcm[i].toInt())
            }
            levels[bar] = if (to > from) sum / (to - from) else 0.0
        }
        val peak = levels.maxOrNull()?.takeIf { it > 0.0 } ?: 1.0
        return levels.map { ((it / peak) * 100.0).roundToInt().coerceIn(0, 100) }
    }

    /**
     * Extracts `[startMs, endMs]` (up to 60 seconds) from [inputFile], resamples to 48 kHz
     * (mono or stereo), applies optional short edge fade to avoid clicks, computes the 64-bar
     * waveform, and encodes to Ogg/Opus (`outputBaseNoExt.ogg`) on API 29+ with automatic AAC
     * (`outputBaseNoExt.m4a`) fallback.
     */
    fun extractAndEncodeAudio(
        inputFile: File,
        outputBaseNoExt: File,
        startMs: Long,
        endMs: Long,
        bitrateKbps: Int = DEFAULT_OPUS_KBPS,
        leadMs: Long = 0L,
        stereo: Boolean = false,
        fadeMs: Int = 0,
        gain: Double = 1.0
    ): EncodedAudioResult {
        val clampedStart = max(0L, startMs)
        val clampedEnd = max(clampedStart + MIN_AUDIO_MS, min(endMs, clampedStart + MAX_AUDIO_MS))
        val durationMs = (clampedEnd - clampedStart).coerceIn(MIN_AUDIO_MS, MAX_AUDIO_MS)
        val durSec = max(0.1, durationMs / 1000.0)

        val probe = probeAudio(inputFile)
        val actualChannels = if (stereo && probe.channels >= 2) 2 else 1

        // Adaptive bitrate plan matching WA-audio-stickers (keeps audio <= 1 MB)
        val minBr = if (actualChannels == 2) 24_000 else 12_000
        val maxBr = if (actualChannels == 2) 64_000 else max(32_000, bitrateKbps * 1000)
        val plannedBitrateBps = ((0.9 * 1_000_000.0 * 8.0) / durSec).toInt().coerceIn(minBr, maxBr)

        val pcmInterleaved = decodeToExactInterleavedPcm(
            file = inputFile,
            startMs = clampedStart,
            endMs = clampedEnd,
            targetSampleRate = TARGET_SAMPLE_RATE,
            targetChannels = actualChannels,
            leadMs = leadMs,
            fadeMs = fadeMs
        )
        val boost = gain.coerceIn(0.0, 5.0)
        if (boost != 1.0) {
            for (i in pcmInterleaved.indices) {
                val x = pcmInterleaved[i] * boost / 32768.0
                val m = kotlin.math.abs(x)
                val limited = if (boost <= 1.0 || m <= 0.85) m
                    else 0.85 + 0.149 * (1.0 - kotlin.math.exp(-(m - 0.85) / 0.149))
                pcmInterleaved[i] = ((if (x < 0) -limited else limited) * 32768.0)
                    .roundToInt().coerceIn(-32768, 32767).toShort()
            }
        }
        val monoForWaveform = if (actualChannels == 1) {
            pcmInterleaved
        } else {
            ShortArray(pcmInterleaved.size / 2) { i ->
                ((pcmInterleaved[i * 2].toInt() + pcmInterleaved[i * 2 + 1].toInt()) / 2).toShort()
            }
        }
        val waveform = computeWaveformFromMonoPcm(monoForWaveform, EXPORT_WAVEFORM_BARS)

        // Try Ogg/Opus first on Android 10+ (API 29+)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val oggFile = File("${outputBaseNoExt.absolutePath}.ogg")
            try {
                encodePcmToOggOpus(
                    pcm = pcmInterleaved,
                    outputFile = oggFile,
                    sampleRate = TARGET_SAMPLE_RATE,
                    channels = actualChannels,
                    bitrateBps = plannedBitrateBps
                )
                if (oggFile.exists() && oggFile.length() > 0L) {
                    val bytes = oggFile.readBytes()
                    return EncodedAudioResult(
                        outputPath = oggFile.absolutePath,
                        mimeType = "audio/ogg; codecs=opus",
                        extension = "ogg",
                        durationMs = durationMs,
                        waveform = waveform,
                        sizeBytes = bytes.size.toLong(),
                        soundSha256 = WebpExifHelper.sha256Base64(bytes),
                        channels = actualChannels,
                        bitrateKbps = plannedBitrateBps / 1000
                    )
                }
            } catch (e: Exception) {
                Log.w(LOG_TAG, "Ogg/Opus encoding unavailable, falling back to AAC M4A: ${e.message}")
                oggFile.delete()
            }
        }

        // Fallback: AAC-LC 48 kHz in M4A container (supported on all Android versions)
        val m4aFile = File("${outputBaseNoExt.absolutePath}.m4a")
        val aacBps = max(if (actualChannels == 2) 64_000 else 48_000, plannedBitrateBps)
        encodePcmToAacM4a(pcmInterleaved, m4aFile, TARGET_SAMPLE_RATE, aacBps, actualChannels)
        val m4aBytes = m4aFile.readBytes()
        return EncodedAudioResult(
            outputPath = m4aFile.absolutePath,
            mimeType = "audio/mp4",
            extension = "m4a",
            durationMs = durationMs,
            waveform = waveform,
            sizeBytes = m4aBytes.size.toLong(),
            soundSha256 = WebpExifHelper.sha256Base64(m4aBytes),
            channels = actualChannels,
            bitrateKbps = aacBps / 1000
        )
    }

    /**
     * Ensures [sourceAudioFile] uses our clean RFC 7845 Ogg/Opus framing (and <= 1 MB).
     * Legacy clips encoded earlier with Android `MediaMuxer(MUXER_OUTPUT_OGG)` are
     * automatically re-encoded into a fresh valid `.ogg` (or `.m4a` fallback).
     */
    fun ensureCleanWhatsAppAudio(sourceAudioFile: File, outputBaseNoExt: File): File {
        if (sourceAudioFile.exists() && sourceAudioFile.length() in 96L..1_000_000L) {
            val headLen = min(sourceAudioFile.length().toInt(), 512)
            val headBytes = ByteArray(headLen)
            sourceAudioFile.inputStream().use { it.read(headBytes) }
            if (OggOpusWriter.isCleanStickersAppOgg(headBytes)) {
                return sourceAudioFile
            }
        }
        val probe = probeAudio(sourceAudioFile)
        val durMs = if (probe.hasAudio && probe.durationMs > 0L) {
            probe.durationMs.coerceIn(MIN_AUDIO_MS, MAX_AUDIO_MS)
        } else {
            3000L
        }
        val reencoded = extractAndEncodeAudio(
            inputFile = sourceAudioFile,
            outputBaseNoExt = outputBaseNoExt,
            startMs = 0L,
            endMs = durMs,
            stereo = probe.channels >= 2
        )
        return File(reencoded.outputPath)
    }

    private fun decodeToExactInterleavedPcm(
        file: File,
        startMs: Long,
        endMs: Long,
        targetSampleRate: Int,
        targetChannels: Int,
        leadMs: Long,
        fadeMs: Int
    ): ShortArray {
        val clampedStart = max(0L, startMs)
        val clampedEnd = max(clampedStart + MIN_AUDIO_MS, min(endMs, clampedStart + MAX_AUDIO_MS))
        val targetDurationMs = (clampedEnd - clampedStart).coerceIn(MIN_AUDIO_MS, MAX_AUDIO_MS)
        val expectedFrames = ((targetDurationMs * targetSampleRate) / 1000L).toInt().coerceAtLeast(1)

        if (targetChannels == 1) {
            val mono = decodeToExactMonoPcm(file, clampedStart, clampedEnd, targetSampleRate, leadMs)
            applyEdgeFade(mono, 1, targetSampleRate, fadeMs)
            return mono
        }

        val decodeStart = clampedStart + max(0L, leadMs)
        val decodeEnd = clampedEnd + max(0L, leadMs)
        val collected = ArrayList<ShortArray>()
        var totalDecodedFrames = 0
        var srcSampleRate = targetSampleRate

        streamDecodedStereoSamples(
            file = file,
            startMs = decodeStart,
            endMs = decodeEnd,
            onChunk = { interleaved, frameCount, sr ->
                srcSampleRate = sr
                if (frameCount > 0) {
                    collected.add(interleaved.copyOf(frameCount * 2))
                    totalDecodedFrames += frameCount
                }
            }
        )

        val out = ShortArray(expectedFrames * 2)
        if (totalDecodedFrames == 0) return out

        val raw = ShortArray(totalDecodedFrames * 2)
        var off = 0
        for (chunk in collected) {
            chunk.copyInto(raw, off)
            off += chunk.size
        }

        if (srcSampleRate == targetSampleRate) {
            val toCopyFrames = min(totalDecodedFrames, expectedFrames)
            raw.copyInto(out, 0, 0, toCopyFrames * 2)
        } else {
            val ratio = srcSampleRate.toDouble() / targetSampleRate.toDouble()
            val maxSrcIdx = totalDecodedFrames - 1
            for (i in 0 until expectedFrames) {
                val srcPos = i * ratio
                val idx = floor(srcPos).toInt()
                if (idx >= totalDecodedFrames) break
                val frac = srcPos - idx
                val nextIdx = min(idx + 1, maxSrcIdx)
                for (ch in 0 until 2) {
                    val s0 = raw[idx * 2 + ch].toDouble()
                    val s1 = raw[nextIdx * 2 + ch].toDouble()
                    out[i * 2 + ch] = (s0 + (s1 - s0) * frac)
                        .roundToInt()
                        .coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt())
                        .toShort()
                }
            }
        }
        applyEdgeFade(out, 2, targetSampleRate, fadeMs)
        return out
    }

    private fun applyEdgeFade(pcm: ShortArray, channels: Int, sampleRate: Int, fadeMs: Int) {
        if (fadeMs <= 0) return
        val totalFrames = pcm.size / channels
        val fadeFrames = min(totalFrames / 2, ((fadeMs / 1000.0) * sampleRate).roundToInt())
        if (fadeFrames <= 0) return
        for (i in 0 until fadeFrames) {
            val gain = i.toDouble() / fadeFrames.toDouble()
            val endFrame = totalFrames - 1 - i
            for (ch in 0 until channels) {
                pcm[i * channels + ch] = (pcm[i * channels + ch] * gain).roundToInt().toShort()
                pcm[endFrame * channels + ch] = (pcm[endFrame * channels + ch] * gain).roundToInt().toShort()
            }
        }
    }

    private fun encodePcmToOggOpus(
        pcm: ShortArray,
        outputFile: File,
        sampleRate: Int,
        channels: Int = 1,
        bitrateBps: Int
    ) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.LOLLIPOP) {
            throw UnsupportedOperationException("Opus MediaCodec requires API 21+")
        }
        outputFile.parentFile?.mkdirs()
        if (outputFile.exists()) outputFile.delete()

        val format = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_OPUS, sampleRate, channels).apply {
            setInteger(MediaFormat.KEY_BIT_RATE, bitrateBps)
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 16384 * channels)
        }

        val frameSamples = 960 // Exact 20 ms Opus frame at 48 kHz
        val packets = ArrayList<ByteArray>()
        var preSkip = 312
        val totalFrames = pcm.size / channels
        var encoder: MediaCodec? = null

        try {
            encoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_OPUS)
            encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            encoder.start()

            val bufferInfo = MediaCodec.BufferInfo()
            var frameOffset = 0
            var inputDone = false
            var outputDone = false
            val pcmBytes = ByteArray(frameSamples * channels * 2)

            while (!outputDone) {
                if (!inputDone) {
                    val inIdx = encoder.dequeueInputBuffer(10_000L)
                    if (inIdx >= 0) {
                        val inBuf = encoder.getInputBuffer(inIdx)!!
                        inBuf.clear()
                        if (frameOffset >= totalFrames) {
                            val eosPtsUs = (frameOffset.toLong() * 1_000_000L) / sampleRate
                            encoder.queueInputBuffer(inIdx, 0, 0, eosPtsUs, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            inputDone = true
                        } else {
                            val availFrames = totalFrames - frameOffset
                            val copyFrames = min(frameSamples, availFrames)
                            val copySamples = copyFrames * channels
                            val totalChunkSamples = frameSamples * channels
                            val baseIdx = frameOffset * channels
                            for (i in 0 until copySamples) {
                                val s = pcm[baseIdx + i].toInt()
                                pcmBytes[i * 2] = (s and 0xFF).toByte()
                                pcmBytes[i * 2 + 1] = ((s shr 8) and 0xFF).toByte()
                            }
                            for (i in copySamples until totalChunkSamples) {
                                pcmBytes[i * 2] = 0
                                pcmBytes[i * 2 + 1] = 0
                            }
                            val byteLen = min(totalChunkSamples * 2, inBuf.capacity())
                            val ptsUs = (frameOffset.toLong() * 1_000_000L) / sampleRate
                            inBuf.put(pcmBytes, 0, byteLen)
                            encoder.queueInputBuffer(inIdx, 0, byteLen, ptsUs, 0)
                            frameOffset += copyFrames
                        }
                    }
                }

                val outIdx = encoder.dequeueOutputBuffer(bufferInfo, 10_000L)
                when {
                    outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        extractOpusPreSkip(encoder.outputFormat, sampleRate)?.let { preSkip = it }
                    }
                    outIdx >= 0 -> {
                        val outBuf = encoder.getOutputBuffer(outIdx)!!
                        if ((bufferInfo.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0) {
                            if (bufferInfo.size >= 12) {
                                val cfg = ByteArray(bufferInfo.size)
                                outBuf.position(bufferInfo.offset)
                                outBuf.get(cfg)
                                parseOpusHeadPreSkip(cfg)?.let { preSkip = it }
                            }
                        } else if (bufferInfo.size > 0) {
                            val pkt = ByteArray(bufferInfo.size)
                            outBuf.position(bufferInfo.offset)
                            outBuf.limit(bufferInfo.offset + bufferInfo.size)
                            outBuf.get(pkt)
                            packets.add(pkt)
                        }
                        encoder.releaseOutputBuffer(outIdx, false)
                        if ((bufferInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                            outputDone = true
                        }
                    }
                }
            }
        } finally {
            try {
                encoder?.stop()
            } catch (_: Exception) {
            }
            try {
                encoder?.release()
            } catch (_: Exception) {
            }
        }

        if (packets.isEmpty()) {
            throw IllegalStateException("Opus encoder produced no audio packets")
        }

        val oggBytes = OggOpusWriter.buildOggOpus(
            packets = packets,
            preSkip = preSkip,
            totalSamples = totalFrames,
            channels = channels,
            sampleRate = sampleRate
        )
        outputFile.writeBytes(oggBytes)
        validateAudioFile(outputFile)
    }

    private fun parseOpusHeadPreSkip(bytes: ByteArray): Int? {
        if (bytes.size < 12) return null
        if (String(bytes, 0, 8, Charsets.US_ASCII) != "OpusHead") return null
        return ByteBuffer.wrap(bytes, 10, 2).order(ByteOrder.LITTLE_ENDIAN).short.toInt() and 0xFFFF
    }

    private fun extractOpusPreSkip(fmt: MediaFormat, sampleRate: Int): Int? {
        if (fmt.containsKey("csd-0")) {
            val dup = fmt.getByteBuffer("csd-0")?.duplicate()
            if (dup != null && dup.remaining() >= 12) {
                val arr = ByteArray(dup.remaining())
                dup.get(arr)
                parseOpusHeadPreSkip(arr)?.let { if (it > 0) return it }
            }
        }
        if (fmt.containsKey("csd-1")) {
            val dup = fmt.getByteBuffer("csd-1")?.duplicate()
            if (dup != null && dup.remaining() >= 8) {
                val preSkipNs = dup.order(ByteOrder.nativeOrder()).long
                if (preSkipNs > 0L) {
                    return ((preSkipNs * sampleRate) / 1_000_000_000L).toInt().coerceIn(0, 65535)
                }
            }
        }
        return null
    }

    private fun validateAudioFile(file: File) {
        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(file.absolutePath)
            val track = findAudioTrack(extractor)
            if (track < 0) {
                throw IllegalStateException("Encoded audio has no valid audio track")
            }
        } finally {
            try {
                extractor.release()
            } catch (_: Exception) {
            }
        }
    }

    fun encodePcmToAacM4a(
        pcm: ShortArray,
        outputFile: File,
        sampleRate: Int,
        bitrateBps: Int,
        channels: Int = 1
    ) {
        val format = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, sampleRate, channels).apply {
            setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
            setInteger(MediaFormat.KEY_BIT_RATE, bitrateBps)
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 16384 * channels)
        }
        encodePcmWithCodec(
            pcm = pcm,
            sampleRate = sampleRate,
            channels = channels,
            mimeType = MediaFormat.MIMETYPE_AUDIO_AAC,
            format = format,
            outputFile = outputFile,
            muxerOutputFormat = MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4,
            frameSamples = 1024
        )
    }

    private fun encodePcmWithCodec(
        pcm: ShortArray,
        sampleRate: Int,
        channels: Int,
        mimeType: String,
        format: MediaFormat,
        outputFile: File,
        muxerOutputFormat: Int,
        frameSamples: Int
    ) {
        outputFile.parentFile?.mkdirs()
        if (outputFile.exists()) outputFile.delete()

        var encoder: MediaCodec? = null
        var muxer: MediaMuxer? = null
        var muxerStarted = false
        try {
            encoder = MediaCodec.createEncoderByType(mimeType)
            encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            encoder.start()

            muxer = MediaMuxer(outputFile.absolutePath, muxerOutputFormat)
            var trackIndex = -1
            val bufferInfo = MediaCodec.BufferInfo()

            val totalFrames = pcm.size / channels
            var frameOffset = 0
            var inputDone = false
            var outputDone = false
            val pcmBytes = ByteArray(frameSamples * channels * 2)

            while (!outputDone) {
                if (!inputDone) {
                    val inIdx = encoder.dequeueInputBuffer(10_000L)
                    if (inIdx >= 0) {
                        val inBuf = encoder.getInputBuffer(inIdx)!!
                        inBuf.clear()
                        if (frameOffset >= totalFrames) {
                            val eosPtsUs = (frameOffset.toLong() * 1_000_000L) / sampleRate
                            encoder.queueInputBuffer(inIdx, 0, 0, eosPtsUs, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            inputDone = true
                        } else {
                            val maxFramesForBuf = inBuf.capacity() / (2 * channels)
                            val countFrames = min(frameSamples, min(totalFrames - frameOffset, maxFramesForBuf))
                            val ptsUs = (frameOffset.toLong() * 1_000_000L) / sampleRate
                            val sampleCount = countFrames * channels
                            val baseIdx = frameOffset * channels
                            for (i in 0 until sampleCount) {
                                val s = pcm[baseIdx + i].toInt()
                                pcmBytes[i * 2] = (s and 0xFF).toByte()
                                pcmBytes[i * 2 + 1] = ((s shr 8) and 0xFF).toByte()
                            }
                            inBuf.put(pcmBytes, 0, sampleCount * 2)
                            encoder.queueInputBuffer(inIdx, 0, sampleCount * 2, ptsUs, 0)
                            frameOffset += countFrames
                        }
                    }
                }

                val outIdx = encoder.dequeueOutputBuffer(bufferInfo, 10_000L)
                when {
                    outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        if (!muxerStarted) {
                            trackIndex = muxer.addTrack(encoder.outputFormat)
                            muxer.start()
                            muxerStarted = true
                        }
                    }
                    outIdx >= 0 -> {
                        val outBuf = encoder.getOutputBuffer(outIdx)!!
                        if (bufferInfo.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) {
                            bufferInfo.size = 0
                        }
                        if (bufferInfo.size > 0 && muxerStarted) {
                            outBuf.position(bufferInfo.offset)
                            outBuf.limit(bufferInfo.offset + bufferInfo.size)
                            muxer.writeSampleData(trackIndex, outBuf, bufferInfo)
                        }
                        encoder.releaseOutputBuffer(outIdx, false)
                        if (bufferInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) {
                            outputDone = true
                        }
                    }
                }
            }
        } finally {
            try {
                encoder?.stop()
            } catch (_: Exception) {
            }
            try {
                encoder?.release()
            } catch (_: Exception) {
            }
            try {
                if (muxerStarted) muxer?.stop()
            } catch (_: Exception) {
            }
            try {
                muxer?.release()
            } catch (_: Exception) {
            }
        }
    }

    private fun streamDecodedStereoSamples(
        file: File,
        startMs: Long,
        endMs: Long,
        onChunk: (interleaved: ShortArray, frameCount: Int, sampleRate: Int) -> Unit
    ) {
        val extractor = MediaExtractor()
        var decoder: MediaCodec? = null
        try {
            extractor.setDataSource(file.absolutePath)
            val audioTrackIndex = findAudioTrack(extractor)
            if (audioTrackIndex < 0) return

            val inputFormat = extractor.getTrackFormat(audioTrackIndex)
            val mime = inputFormat.getString(MediaFormat.KEY_MIME) ?: return
            extractor.selectTrack(audioTrackIndex)

            val startUs = max(0L, startMs * 1000L)
            val endUs = max(startUs, endMs * 1000L)
            extractor.seekTo(max(0L, startUs - 500_000L), MediaExtractor.SEEK_TO_PREVIOUS_SYNC)

            var currentSampleRate = if (inputFormat.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                inputFormat.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            } else {
                TARGET_SAMPLE_RATE
            }
            var currentChannels = if (inputFormat.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                inputFormat.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
            } else {
                2
            }
            var currentPcmEncoding = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N &&
                inputFormat.containsKey(MediaFormat.KEY_PCM_ENCODING)
            ) {
                inputFormat.getInteger(MediaFormat.KEY_PCM_ENCODING)
            } else {
                AudioFormat.ENCODING_PCM_16BIT
            }

            fun emitStereo(buf: ByteBuffer, size: Int, sampleTimeUs: Long) {
                val safeChannels = max(1, currentChannels)
                val bytesPerSample = when (currentPcmEncoding) {
                    AudioFormat.ENCODING_PCM_FLOAT -> 4
                    AudioFormat.ENCODING_PCM_8BIT -> 1
                    else -> 2
                }
                val frameBytes = bytesPerSample * safeChannels
                val totalFrames = size / frameBytes
                if (totalFrames <= 0) return

                val usPerFrame = 1_000_000.0 / max(1, currentSampleRate)
                val chunkEndUs = sampleTimeUs + (totalFrames * usPerFrame).toLong()
                if (chunkEndUs <= startUs || sampleTimeUs >= endUs) return

                val firstFrame = if (sampleTimeUs < startUs) {
                    ceil((startUs - sampleTimeUs) / usPerFrame).toInt().coerceIn(0, totalFrames)
                } else 0
                val lastFrame = if (chunkEndUs > endUs) {
                    floor((endUs - sampleTimeUs) / usPerFrame).toInt().coerceIn(firstFrame, totalFrames)
                } else totalFrames
                val emitCount = lastFrame - firstFrame
                if (emitCount <= 0) return

                val stereo = ShortArray(emitCount * 2)
                buf.position(firstFrame * frameBytes)
                for (i in 0 until emitCount) {
                    var left = 0.0
                    var right = 0.0
                    for (ch in 0 until safeChannels) {
                        val s = when (currentPcmEncoding) {
                            AudioFormat.ENCODING_PCM_FLOAT -> (buf.float.coerceIn(-1f, 1f) * 32767f).toDouble()
                            AudioFormat.ENCODING_PCM_8BIT -> ((buf.get().toInt() and 0xFF) - 128) * 256.0
                            else -> buf.short.toDouble()
                        }
                        if (ch == 0) left = s
                        else if (ch == 1) right = s
                    }
                    if (safeChannels == 1) right = left
                    stereo[i * 2] = left.roundToInt().coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt()).toShort()
                    stereo[i * 2 + 1] = right.roundToInt().coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt()).toShort()
                }
                onChunk(stereo, emitCount, currentSampleRate)
            }

            if (mime == MediaFormat.MIMETYPE_AUDIO_RAW) {
                val readBuf = ByteBuffer.allocate(32768).order(ByteOrder.LITTLE_ENDIAN)
                while (true) {
                    readBuf.clear()
                    val tUs = extractor.sampleTime
                    val sz = extractor.readSampleData(readBuf, 0)
                    if (sz < 0 || tUs > endUs) break
                    readBuf.limit(sz)
                    emitStereo(readBuf, sz, tUs)
                    extractor.advance()
                }
                return
            }

            decoder = MediaCodec.createDecoderByType(mime)
            decoder.configure(inputFormat, null, null, 0)
            decoder.start()

            val bufferInfo = MediaCodec.BufferInfo()
            var inputDone = false
            var outputDone = false
            while (!outputDone) {
                if (!inputDone) {
                    val inIdx = decoder.dequeueInputBuffer(10_000L)
                    if (inIdx >= 0) {
                        val inBuf = decoder.getInputBuffer(inIdx)!!
                        val sz = extractor.readSampleData(inBuf, 0)
                        val tUs = extractor.sampleTime
                        if (sz < 0 || tUs > endUs + 200_000L) {
                            decoder.queueInputBuffer(inIdx, 0, 0, 0L, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            inputDone = true
                        } else {
                            decoder.queueInputBuffer(inIdx, 0, sz, tUs, 0)
                            extractor.advance()
                        }
                    }
                }
                val outIdx = decoder.dequeueOutputBuffer(bufferInfo, 10_000L)
                when {
                    outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        val outFmt = decoder.outputFormat
                        if (outFmt.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                            currentSampleRate = outFmt.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                        }
                        if (outFmt.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                            currentChannels = outFmt.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                        }
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N &&
                            outFmt.containsKey(MediaFormat.KEY_PCM_ENCODING)
                        ) {
                            currentPcmEncoding = outFmt.getInteger(MediaFormat.KEY_PCM_ENCODING)
                        }
                    }
                    outIdx >= 0 -> {
                        val outBuf = decoder.getOutputBuffer(outIdx)
                        if (outBuf != null && bufferInfo.size > 0) {
                            outBuf.position(bufferInfo.offset)
                            outBuf.limit(bufferInfo.offset + bufferInfo.size)
                            emitStereo(outBuf.slice().order(ByteOrder.LITTLE_ENDIAN), bufferInfo.size, bufferInfo.presentationTimeUs)
                        }
                        decoder.releaseOutputBuffer(outIdx, false)
                        if (bufferInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0 ||
                            bufferInfo.presentationTimeUs > endUs
                        ) {
                            outputDone = true
                        }
                    }
                }
            }
        } finally {
            try { decoder?.stop() } catch (_: Exception) {}
            try { decoder?.release() } catch (_: Exception) {}
            try { extractor.release() } catch (_: Exception) {}
        }
    }

    /**
     * Streams mono 16-bit PCM chunks from `[startMs, endMs]` of any audio/video file.
     */
    private fun streamDecodedMonoSamples(
        file: File,
        startMs: Long,
        endMs: Long,
        onChunk: (samples: ShortArray, count: Int, sampleRate: Int, chunkStartUs: Long) -> Unit
    ) {
        val extractor = MediaExtractor()
        var decoder: MediaCodec? = null
        try {
            extractor.setDataSource(file.absolutePath)
            val audioTrackIndex = findAudioTrack(extractor)
            if (audioTrackIndex < 0) return

            val inputFormat = extractor.getTrackFormat(audioTrackIndex)
            val mime = inputFormat.getString(MediaFormat.KEY_MIME) ?: return
            extractor.selectTrack(audioTrackIndex)

            val startUs = max(0L, startMs * 1000L)
            val endUs = max(startUs, endMs * 1000L)

            // Seek slightly earlier so codecs (like MP3/AAC/Opus) warm up before startUs
            val seekUs = max(0L, startUs - 500_000L)
            extractor.seekTo(seekUs, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)

            var currentSampleRate = if (inputFormat.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                inputFormat.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            } else {
                TARGET_SAMPLE_RATE
            }
            var currentChannels = if (inputFormat.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                inputFormat.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
            } else {
                1
            }
            var currentPcmEncoding = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N &&
                inputFormat.containsKey(MediaFormat.KEY_PCM_ENCODING)
            ) {
                inputFormat.getInteger(MediaFormat.KEY_PCM_ENCODING)
            } else {
                AudioFormat.ENCODING_PCM_16BIT
            }

            // Direct pass-through for raw PCM (WAV) files
            if (mime == MediaFormat.MIMETYPE_AUDIO_RAW) {
                val readBuf = ByteBuffer.allocate(32768).order(ByteOrder.LITTLE_ENDIAN)
                while (true) {
                    readBuf.clear()
                    val sampleTimeUs = extractor.sampleTime
                    val size = extractor.readSampleData(readBuf, 0)
                    if (size < 0 || sampleTimeUs > endUs) break
                    readBuf.limit(size)
                    emitTrimmedPcm(
                        buf = readBuf,
                        size = size,
                        sampleTimeUs = sampleTimeUs,
                        startUs = startUs,
                        endUs = endUs,
                        sampleRate = currentSampleRate,
                        channels = currentChannels,
                        pcmEncoding = currentPcmEncoding,
                        onChunk = onChunk
                    )
                    extractor.advance()
                }
                return
            }

            decoder = MediaCodec.createDecoderByType(mime)
            decoder.configure(inputFormat, null, null, 0)
            decoder.start()

            val bufferInfo = MediaCodec.BufferInfo()
            var inputDone = false
            var outputDone = false

            while (!outputDone) {
                if (!inputDone) {
                    val inIdx = decoder.dequeueInputBuffer(10_000L)
                    if (inIdx >= 0) {
                        val inBuf = decoder.getInputBuffer(inIdx)!!
                        val sampleSize = extractor.readSampleData(inBuf, 0)
                        val sampleTime = extractor.sampleTime
                        if (sampleSize < 0 || sampleTime > endUs + 200_000L) {
                            decoder.queueInputBuffer(inIdx, 0, 0, 0L, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            inputDone = true
                        } else {
                            decoder.queueInputBuffer(inIdx, 0, sampleSize, sampleTime, 0)
                            extractor.advance()
                        }
                    }
                }

                val outIdx = decoder.dequeueOutputBuffer(bufferInfo, 10_000L)
                when {
                    outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        val outFmt = decoder.outputFormat
                        if (outFmt.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                            currentSampleRate = outFmt.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                        }
                        if (outFmt.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                            currentChannels = outFmt.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                        }
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N &&
                            outFmt.containsKey(MediaFormat.KEY_PCM_ENCODING)
                        ) {
                            currentPcmEncoding = outFmt.getInteger(MediaFormat.KEY_PCM_ENCODING)
                        }
                    }
                    outIdx >= 0 -> {
                        val outBuf = decoder.getOutputBuffer(outIdx)
                        if (outBuf != null && bufferInfo.size > 0) {
                            outBuf.position(bufferInfo.offset)
                            outBuf.limit(bufferInfo.offset + bufferInfo.size)
                            val dup = outBuf.slice().order(ByteOrder.LITTLE_ENDIAN)
                            emitTrimmedPcm(
                                buf = dup,
                                size = bufferInfo.size,
                                sampleTimeUs = bufferInfo.presentationTimeUs,
                                startUs = startUs,
                                endUs = endUs,
                                sampleRate = currentSampleRate,
                                channels = currentChannels,
                                pcmEncoding = currentPcmEncoding,
                                onChunk = onChunk
                            )
                        }
                        decoder.releaseOutputBuffer(outIdx, false)
                        if (bufferInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0 ||
                            bufferInfo.presentationTimeUs > endUs
                        ) {
                            outputDone = true
                        }
                    }
                }
            }
        } catch (e: Exception) {
            Log.e(LOG_TAG, "Error decoding audio from ${file.name}", e)
            throw e
        } finally {
            try {
                decoder?.stop()
            } catch (_: Exception) {
            }
            try {
                decoder?.release()
            } catch (_: Exception) {
            }
            try {
                extractor.release()
            } catch (_: Exception) {
            }
        }
    }

    private fun emitTrimmedPcm(
        buf: ByteBuffer,
        size: Int,
        sampleTimeUs: Long,
        startUs: Long,
        endUs: Long,
        sampleRate: Int,
        channels: Int,
        pcmEncoding: Int,
        onChunk: (samples: ShortArray, count: Int, sampleRate: Int, chunkStartUs: Long) -> Unit
    ) {
        val safeChannels = max(1, channels)
        val bytesPerSample = when (pcmEncoding) {
            AudioFormat.ENCODING_PCM_FLOAT -> 4
            AudioFormat.ENCODING_PCM_8BIT -> 1
            else -> 2
        }
        val frameBytes = bytesPerSample * safeChannels
        val totalFrames = size / frameBytes
        if (totalFrames <= 0) return

        val usPerFrame = 1_000_000.0 / max(1, sampleRate)
        val chunkEndUs = sampleTimeUs + (totalFrames * usPerFrame).toLong()
        if (chunkEndUs <= startUs || sampleTimeUs >= endUs) return

        val firstFrame = if (sampleTimeUs < startUs) {
            ceil((startUs - sampleTimeUs) / usPerFrame).toInt().coerceIn(0, totalFrames)
        } else {
            0
        }
        val lastFrame = if (chunkEndUs > endUs) {
            floor((endUs - sampleTimeUs) / usPerFrame).toInt().coerceIn(firstFrame, totalFrames)
        } else {
            totalFrames
        }
        val emitCount = lastFrame - firstFrame
        if (emitCount <= 0) return

        val mono = ShortArray(emitCount)
        buf.position(firstFrame * frameBytes)
        for (i in 0 until emitCount) {
            var sum = 0.0
            for (ch in 0 until safeChannels) {
                val sample = when (pcmEncoding) {
                    AudioFormat.ENCODING_PCM_FLOAT -> {
                        (buf.float.coerceIn(-1f, 1f) * 32767f).toDouble()
                    }
                    AudioFormat.ENCODING_PCM_8BIT -> {
                        ((buf.get().toInt() and 0xFF) - 128) * 256.0
                    }
                    else -> {
                        buf.short.toDouble()
                    }
                }
                sum += sample
            }
            mono[i] = (sum / safeChannels).roundToInt()
                .coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt())
                .toShort()
        }
        val emittedStartUs = sampleTimeUs + (firstFrame * usPerFrame).toLong()
        onChunk(mono, emitCount, sampleRate, emittedStartUs)
    }

    private fun findAudioTrack(extractor: MediaExtractor): Int {
        for (i in 0 until extractor.trackCount) {
            val mime = extractor.getTrackFormat(i).getString(MediaFormat.KEY_MIME)
            if (mime != null && mime.startsWith("audio/")) {
                return i
            }
        }
        return -1
    }
}
