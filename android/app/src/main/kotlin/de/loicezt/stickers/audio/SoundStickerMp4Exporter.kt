package de.loicezt.stickers.audio

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaMuxer
import android.opengl.EGL14
import android.opengl.EGLConfig
import android.opengl.EGLContext
import android.opengl.EGLDisplay
import android.opengl.EGLExt
import android.opengl.EGLSurface
import android.opengl.GLES20
import android.opengl.GLUtils
import android.util.Log
import android.view.Surface
import de.loicezt.stickers.video.LibWebP
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import kotlin.math.max
import kotlin.math.min

/**
 * Exports a static or animated 512x512 WebP sticker + optional audio track (up to 60s)
 * into a square H.264 + AAC-LC MP4 video using hardware MediaCodec + EGL surface timestamps.
 */
object SoundStickerMp4Exporter {
    private const val LOG_TAG = "SoundStickerMp4Exporter"
    private const val OUTPUT_SIZE = 512
    private const val VIDEO_BITRATE = 1_600_000
    private const val AUDIO_BITRATE = 96_000
    private const val AUDIO_SAMPLE_RATE = 48_000
    private const val MAX_DURATION_MS = 60_000L

    fun exportToMp4(
        stickerFile: File,
        audioFile: File?,
        outputFile: File,
        backgroundColorArgb: Int = Color.BLACK,
        durationMsOverride: Long? = null,
        onProgress: ((Float) -> Unit)? = null
    ) {
        outputFile.parentFile?.mkdirs()
        if (outputFile.exists()) outputFile.delete()

        val webpBytes = stickerFile.readBytes()
        val libWebP = LibWebP()
        val animHandle = libWebP.nativeAnimDecoderCreate(webpBytes)
        if (animHandle == 0L) {
            throw IllegalStateException("Could not decode WebP sticker for MP4 export")
        }

        var videoEncoder: MediaCodec? = null
        var audioEncoder: MediaCodec? = null
        var muxer: MediaMuxer? = null
        var muxerStarted = false
        var eglRenderer: BitmapSurfaceRenderer? = null

        try {
            val info = libWebP.nativeAnimDecoderInfo(animHandle)
                ?: throw IllegalStateException("Could not read WebP info")
            val canvasW = info[0].coerceAtLeast(1)
            val canvasH = info[1].coerceAtLeast(1)
            val frameCount = info[2].coerceAtLeast(1)

            // Determine target duration (audio duration if available, else WebP duration or 3s default)
            val audioProbe = if (audioFile != null && audioFile.exists()) {
                AudioEngine.probeAudio(audioFile)
            } else {
                AudioEngine.AudioProbeResult(hasAudio = false)
            }
            val hasAudio = audioProbe.hasAudio && audioProbe.durationMs > 0L

            val decodedFrames = ArrayList<Pair<Bitmap, Long>>() // bitmap + endTimestampMs
            val pixelBuffer = ByteBuffer.allocateDirect(canvasW * canvasH * 4)
            var totalAnimMs = 0L

            if (frameCount <= 1) {
                val ts = libWebP.nativeAnimDecoderNext(animHandle, pixelBuffer)
                if (ts < 0) throw IllegalStateException("Failed to decode sticker frame")
                pixelBuffer.rewind()
                val rawBmp = Bitmap.createBitmap(canvasW, canvasH, Bitmap.Config.ARGB_8888)
                rawBmp.copyPixelsFromBuffer(pixelBuffer)
                val composited = compositeOnBackground(rawBmp, backgroundColorArgb)
                rawBmp.recycle()
                decodedFrames.add(composited to max(1000L, ts.toLong()))
                totalAnimMs = max(1000L, ts.toLong())
            } else {
                // Decode animation frames once (cap memory by keeping frames <= 260)
                while (true) {
                    pixelBuffer.clear()
                    val ts = libWebP.nativeAnimDecoderNext(animHandle, pixelBuffer)
                    if (ts < 0) break
                    pixelBuffer.rewind()
                    val rawBmp = Bitmap.createBitmap(canvasW, canvasH, Bitmap.Config.ARGB_8888)
                    rawBmp.copyPixelsFromBuffer(pixelBuffer)
                    val composited = compositeOnBackground(rawBmp, backgroundColorArgb)
                    rawBmp.recycle()
                    val safeTs = max(totalAnimMs + 16L, ts.toLong())
                    decodedFrames.add(composited to safeTs)
                    totalAnimMs = safeTs
                }
                if (decodedFrames.isEmpty()) {
                    throw IllegalStateException("Animated WebP contained no frames")
                }
            }

            val targetDurationMs = when {
                durationMsOverride != null && durationMsOverride > 0L ->
                    durationMsOverride.coerceIn(AudioEngine.MIN_AUDIO_MS, MAX_DURATION_MS)
                hasAudio -> audioProbe.durationMs.coerceIn(AudioEngine.MIN_AUDIO_MS, MAX_DURATION_MS)
                frameCount > 1 -> totalAnimMs.coerceIn(500L, MAX_DURATION_MS)
                else -> 3_000L
            }

            val pcm = if (hasAudio && audioFile != null) {
                AudioEngine.decodeToExactMonoPcm(
                    file = audioFile,
                    startMs = 0L,
                    endMs = targetDurationMs,
                    targetSampleRate = AUDIO_SAMPLE_RATE
                )
            } else {
                null
            }

            // Build video frame schedule covering [0, targetDurationMs]
            val frameSchedule = buildFrameSchedule(decodedFrames, totalAnimMs, targetDurationMs)

            // Setup H.264 encoder
            val videoFormat = MediaFormat.createVideoFormat(
                MediaFormat.MIMETYPE_VIDEO_AVC, OUTPUT_SIZE, OUTPUT_SIZE
            ).apply {
                setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
                setInteger(MediaFormat.KEY_BIT_RATE, VIDEO_BITRATE)
                setInteger(MediaFormat.KEY_FRAME_RATE, if (decodedFrames.size == 1) 4 else 20)
                setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
            }
            videoEncoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
            videoEncoder.configure(videoFormat, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            val inputSurface = videoEncoder.createInputSurface()
            videoEncoder.start()

            eglRenderer = BitmapSurfaceRenderer(inputSurface, OUTPUT_SIZE, OUTPUT_SIZE)

            // Setup AAC encoder if audio is present
            if (pcm != null) {
                val audioFormat = MediaFormat.createAudioFormat(
                    MediaFormat.MIMETYPE_AUDIO_AAC, AUDIO_SAMPLE_RATE, 1
                ).apply {
                    setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
                    setInteger(MediaFormat.KEY_BIT_RATE, AUDIO_BITRATE)
                    setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 16384)
                }
                audioEncoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
                audioEncoder.configure(audioFormat, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                audioEncoder.start()
            }

            muxer = MediaMuxer(outputFile.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            var videoTrackIndex = -1
            var audioTrackIndex = -1
            var videoFormatReady = false
            var audioFormatReady = pcm == null

            // Buffer pending packets until both tracks are added and muxer starts
            data class PendingSample(val isVideo: Boolean, val data: ByteArray, val info: MediaCodec.BufferInfo)
            val pendingSamples = ArrayList<PendingSample>()

            fun maybeStartMuxer() {
                if (!muxerStarted && videoFormatReady && audioFormatReady) {
                    muxer.start()
                    muxerStarted = true
                    for (sample in pendingSamples) {
                        val track = if (sample.isVideo) videoTrackIndex else audioTrackIndex
                        muxer.writeSampleData(track, ByteBuffer.wrap(sample.data), sample.info)
                    }
                    pendingSamples.clear()
                }
            }

            fun drainEncoder(
                codec: MediaCodec,
                isVideo: Boolean,
                endOfStream: Boolean
            ): Boolean {
                val infoBuf = MediaCodec.BufferInfo()
                var sawEos = false
                while (true) {
                    val outIdx = codec.dequeueOutputBuffer(infoBuf, if (endOfStream) 10_000L else 0L)
                    when {
                        outIdx == MediaCodec.INFO_TRY_AGAIN_LATER -> {
                            if (!endOfStream) return false
                        }
                        outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                            if (isVideo && !videoFormatReady) {
                                videoTrackIndex = muxer.addTrack(codec.outputFormat)
                                videoFormatReady = true
                            } else if (!isVideo && !audioFormatReady) {
                                audioTrackIndex = muxer.addTrack(codec.outputFormat)
                                audioFormatReady = true
                            }
                            maybeStartMuxer()
                        }
                        outIdx >= 0 -> {
                            val outBuf = codec.getOutputBuffer(outIdx)!!
                            if (infoBuf.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) {
                                infoBuf.size = 0
                            }
                            if (infoBuf.size > 0) {
                                outBuf.position(infoBuf.offset)
                                outBuf.limit(infoBuf.offset + infoBuf.size)
                                if (muxerStarted) {
                                    val track = if (isVideo) videoTrackIndex else audioTrackIndex
                                    muxer.writeSampleData(track, outBuf, infoBuf)
                                } else {
                                    val copy = ByteArray(infoBuf.size)
                                    outBuf.get(copy)
                                    val infoCopy = MediaCodec.BufferInfo().apply {
                                        set(0, copy.size, infoBuf.presentationTimeUs, infoBuf.flags)
                                    }
                                    pendingSamples.add(PendingSample(isVideo, copy, infoCopy))
                                }
                            }
                            codec.releaseOutputBuffer(outIdx, false)
                            if (infoBuf.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) {
                                sawEos = true
                                break
                            }
                        }
                    }
                }
                return sawEos
            }

            // Interleave feeding video frames and audio PCM chunks
            var videoIdx = 0
            var videoInputDone = false
            var videoOutputDone = false

            var audioSampleOffset = 0
            var audioInputDone = pcm == null
            var audioOutputDone = pcm == null
            val audioChunkBytes = ByteArray(1024 * 2)

            val totalSteps = max(1, frameSchedule.size + (pcm?.size?.div(1024) ?: 0))
            var completedSteps = 0

            while (!videoOutputDone || !audioOutputDone) {
                // Feed one video frame
                if (!videoInputDone) {
                    if (videoIdx < frameSchedule.size) {
                        val (bitmap, ptsUs) = frameSchedule[videoIdx]
                        eglRenderer.drawBitmap(bitmap, ptsUs * 1000L)
                        videoIdx++
                        completedSteps++
                    } else {
                        videoEncoder.signalEndOfInputStream()
                        videoInputDone = true
                    }
                }
                if (!videoOutputDone) {
                    if (drainEncoder(videoEncoder, isVideo = true, endOfStream = videoInputDone && audioInputDone)) {
                        videoOutputDone = true
                    }
                }

                // Feed audio chunks
                if (audioEncoder != null && pcm != null) {
                    if (!audioInputDone) {
                        for (burst in 0 until 4) {
                            val inIdx = audioEncoder.dequeueInputBuffer(5_000L)
                            if (inIdx < 0) break
                            val inBuf = audioEncoder.getInputBuffer(inIdx)!!
                            inBuf.clear()
                            if (audioSampleOffset >= pcm.size) {
                                val eosPtsUs = (audioSampleOffset.toLong() * 1_000_000L) / AUDIO_SAMPLE_RATE
                                audioEncoder.queueInputBuffer(
                                    inIdx, 0, 0, eosPtsUs, MediaCodec.BUFFER_FLAG_END_OF_STREAM
                                )
                                audioInputDone = true
                                break
                            } else {
                                val count = min(1024, min(pcm.size - audioSampleOffset, inBuf.capacity() / 2))
                                val ptsUs = (audioSampleOffset.toLong() * 1_000_000L) / AUDIO_SAMPLE_RATE
                                for (i in 0 until count) {
                                    val s = pcm[audioSampleOffset + i].toInt()
                                    audioChunkBytes[i * 2] = (s and 0xFF).toByte()
                                    audioChunkBytes[i * 2 + 1] = ((s shr 8) and 0xFF).toByte()
                                }
                                inBuf.put(audioChunkBytes, 0, count * 2)
                                audioEncoder.queueInputBuffer(inIdx, 0, count * 2, ptsUs, 0)
                                audioSampleOffset += count
                                completedSteps++
                            }
                        }
                    }
                    if (!audioOutputDone) {
                        if (drainEncoder(audioEncoder, isVideo = false, endOfStream = audioInputDone && videoInputDone)) {
                            audioOutputDone = true
                        }
                    }
                }

                onProgress?.invoke((completedSteps.toFloat() / totalSteps.toFloat()).coerceIn(0f, 0.99f))
            }

            onProgress?.invoke(1f)
            decodedFrames.forEach { it.first.recycle() }
        } catch (e: Exception) {
            Log.e(LOG_TAG, "MP4 export failed", e)
            outputFile.delete()
            throw e
        } finally {
            libWebP.nativeAnimDecoderDestroy(animHandle)
            try {
                eglRenderer?.release()
            } catch (_: Exception) {
            }
            try {
                videoEncoder?.stop()
            } catch (_: Exception) {
            }
            try {
                videoEncoder?.release()
            } catch (_: Exception) {
            }
            try {
                audioEncoder?.stop()
            } catch (_: Exception) {
            }
            try {
                audioEncoder?.release()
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

    private fun buildFrameSchedule(
        decodedFrames: List<Pair<Bitmap, Long>>,
        totalAnimMs: Long,
        targetDurationMs: Long
    ): List<Pair<Bitmap, Long>> {
        val schedule = ArrayList<Pair<Bitmap, Long>>()
        if (decodedFrames.size == 1) {
            // Static sticker: emit a frame every 500ms + final frame at targetDurationMs
            val bmp = decodedFrames.first().first
            var tMs = 0L
            while (tMs < targetDurationMs) {
                schedule.add(bmp to tMs * 1000L)
                tMs += 500L
            }
            schedule.add(bmp to targetDurationMs * 1000L)
            return schedule
        }

        // Animated sticker: loop frames cleanly up to targetDurationMs
        val safeCycleMs = max(50L, totalAnimMs)
        var cycleOffsetMs = 0L
        var lastPtsUs = -1L
        while (cycleOffsetMs < targetDurationMs) {
            var prevEndMs = 0L
            for ((bmp, endMs) in decodedFrames) {
                val startMs = cycleOffsetMs + prevEndMs
                if (startMs >= targetDurationMs) break
                val ptsUs = startMs * 1000L
                if (ptsUs > lastPtsUs) {
                    schedule.add(bmp to ptsUs)
                    lastPtsUs = ptsUs
                }
                prevEndMs = endMs
            }
            cycleOffsetMs += safeCycleMs
        }
        val finalPtsUs = targetDurationMs * 1000L
        if (finalPtsUs > lastPtsUs) {
            schedule.add(decodedFrames.last().first to finalPtsUs)
        }
        return schedule
    }

    private fun compositeOnBackground(src: Bitmap, bgColor: Int): Bitmap {
        val out = Bitmap.createBitmap(OUTPUT_SIZE, OUTPUT_SIZE, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(out)
        canvas.drawColor(bgColor or 0xFF000000.toInt())
        val paint = Paint(Paint.FILTER_BITMAP_FLAG)
        val scale = min(OUTPUT_SIZE.toFloat() / src.width, OUTPUT_SIZE.toFloat() / src.height)
        val dstW = (src.width * scale).toInt()
        val dstH = (src.height * scale).toInt()
        val left = (OUTPUT_SIZE - dstW) / 2
        val top = (OUTPUT_SIZE - dstH) / 2
        canvas.drawBitmap(src, null, Rect(left, top, left + dstW, top + dstH), paint)
        return out
    }

    /**
     * Minimal EGL + GLES20 helper to upload 512x512 RGBA bitmaps to MediaCodec's input surface
     * with exact hardware presentation timestamps.
     */
    private class BitmapSurfaceRenderer(
        private val surface: Surface,
        private val width: Int,
        private val height: Int
    ) {
        private var eglDisplay: EGLDisplay = EGL14.EGL_NO_DISPLAY
        private var eglContext: EGLContext = EGL14.EGL_NO_CONTEXT
        private var eglSurface: EGLSurface = EGL14.EGL_NO_SURFACE
        private var programHandle = 0
        private var textureHandle = 0
        private val vertexBuffer: FloatBuffer
        private val texCoordBuffer: FloatBuffer

        init {
            val vertices = floatArrayOf(-1f, -1f, 1f, -1f, -1f, 1f, 1f, 1f)
            vertexBuffer = ByteBuffer.allocateDirect(vertices.size * 4)
                .order(ByteOrder.nativeOrder()).asFloatBuffer().apply {
                    put(vertices); position(0)
                }
            // Flip V coordinate so Android Bitmap top-left aligns with GL texture coordinates
            val texCoords = floatArrayOf(0f, 1f, 1f, 1f, 0f, 0f, 1f, 0f)
            texCoordBuffer = ByteBuffer.allocateDirect(texCoords.size * 4)
                .order(ByteOrder.nativeOrder()).asFloatBuffer().apply {
                    put(texCoords); position(0)
                }

            eglDisplay = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY)
            EGL14.eglInitialize(eglDisplay, IntArray(2), 0, IntArray(2), 1)
            val attribList = intArrayOf(
                EGL14.EGL_RED_SIZE, 8,
                EGL14.EGL_GREEN_SIZE, 8,
                EGL14.EGL_BLUE_SIZE, 8,
                EGL14.EGL_ALPHA_SIZE, 8,
                EGL14.EGL_RENDERABLE_TYPE, EGL14.EGL_OPENGL_ES2_BIT,
                0x3142, 1, // EGL_RECORDABLE_ANDROID
                EGL14.EGL_NONE
            )
            val configs = arrayOfNulls<EGLConfig>(1)
            val numConfigs = IntArray(1)
            EGL14.eglChooseConfig(eglDisplay, attribList, 0, configs, 0, 1, numConfigs, 0)
            val ctxAttribs = intArrayOf(EGL14.EGL_CONTEXT_CLIENT_VERSION, 2, EGL14.EGL_NONE)
            eglContext = EGL14.eglCreateContext(eglDisplay, configs[0], EGL14.EGL_NO_CONTEXT, ctxAttribs, 0)
            eglSurface = EGL14.eglCreateWindowSurface(eglDisplay, configs[0], surface, intArrayOf(EGL14.EGL_NONE), 0)
            EGL14.eglMakeCurrent(eglDisplay, eglSurface, eglSurface, eglContext)

            val vShader = loadShader(
                GLES20.GL_VERTEX_SHADER,
                """
                attribute vec4 aPosition;
                attribute vec2 aTexCoord;
                varying vec2 vTexCoord;
                void main() {
                    gl_Position = aPosition;
                    vTexCoord = aTexCoord;
                }
                """.trimIndent()
            )
            val fShader = loadShader(
                GLES20.GL_FRAGMENT_SHADER,
                """
                precision mediump float;
                varying vec2 vTexCoord;
                uniform sampler2D sTexture;
                void main() {
                    gl_FragColor = texture2D(sTexture, vTexCoord);
                }
                """.trimIndent()
            )
            programHandle = GLES20.glCreateProgram()
            GLES20.glAttachShader(programHandle, vShader)
            GLES20.glAttachShader(programHandle, fShader)
            GLES20.glLinkProgram(programHandle)

            val tex = IntArray(1)
            GLES20.glGenTextures(1, tex, 0)
            textureHandle = tex[0]
            GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, textureHandle)
            GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR)
            GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR)
            GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE)
            GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE)
        }

        fun drawBitmap(bitmap: Bitmap, presentationTimeNs: Long) {
            GLES20.glViewport(0, 0, width, height)
            GLES20.glUseProgram(programHandle)
            GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
            GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, textureHandle)
            GLUtils.texImage2D(GLES20.GL_TEXTURE_2D, 0, bitmap, 0)

            val posHandle = GLES20.glGetAttribLocation(programHandle, "aPosition")
            val texHandle = GLES20.glGetAttribLocation(programHandle, "aTexCoord")
            val samplerHandle = GLES20.glGetUniformLocation(programHandle, "sTexture")
            GLES20.glUniform1i(samplerHandle, 0)

            GLES20.glEnableVertexAttribArray(posHandle)
            GLES20.glVertexAttribPointer(posHandle, 2, GLES20.GL_FLOAT, false, 8, vertexBuffer)
            GLES20.glEnableVertexAttribArray(texHandle)
            GLES20.glVertexAttribPointer(texHandle, 2, GLES20.GL_FLOAT, false, 8, texCoordBuffer)
            GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
            GLES20.glDisableVertexAttribArray(posHandle)
            GLES20.glDisableVertexAttribArray(texHandle)

            EGLExt.eglPresentationTimeANDROID(eglDisplay, eglSurface, presentationTimeNs)
            EGL14.eglSwapBuffers(eglDisplay, eglSurface)
        }

        fun release() {
            if (eglDisplay != EGL14.EGL_NO_DISPLAY) {
                EGL14.eglMakeCurrent(eglDisplay, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT)
                EGL14.eglDestroySurface(eglDisplay, eglSurface)
                EGL14.eglDestroyContext(eglDisplay, eglContext)
                EGL14.eglReleaseThread()
                EGL14.eglTerminate(eglDisplay)
            }
            eglDisplay = EGL14.EGL_NO_DISPLAY
            eglContext = EGL14.EGL_NO_CONTEXT
            eglSurface = EGL14.EGL_NO_SURFACE
            surface.release()
        }

        private fun loadShader(type: Int, src: String): Int {
            val shader = GLES20.glCreateShader(type)
            GLES20.glShaderSource(shader, src)
            GLES20.glCompileShader(shader)
            return shader
        }
    }
}
