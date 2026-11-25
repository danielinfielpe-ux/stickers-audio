package de.loicezt.stickers.audio

import android.media.AudioAttributes
import android.media.MediaPlayer
import android.util.Log
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

/**
 * Lightweight native Android MediaPlayer wrapper supporting trimmed-segment playback & looping
 * with real-time position updates streamed to Flutter.
 */
class NativeAudioPlayer {
    companion object {
        private const val LOG_TAG = "NativeAudioPlayer"
    }

    data class PlaybackState(
        val isPlaying: Boolean = false,
        val positionMs: Int = 0,
        val durationMs: Int = 0,
        val path: String? = null
    ) {
        fun toMap(): Map<String, Any?> = mapOf(
            "isPlaying" to isPlaying,
            "positionMs" to positionMs,
            "durationMs" to durationMs,
            "path" to path
        )
    }

    private val scope = CoroutineScope(Dispatchers.Main + SupervisorJob())
    private val _state = MutableStateFlow(PlaybackState())
    val state = _state.asStateFlow()

    private var player: MediaPlayer? = null
    private var tickerJob: Job? = null
    private var currentPath: String? = null
    private var rangeStartMs: Int = 0
    private var rangeEndMs: Int = Int.MAX_VALUE
    private var loopRange: Boolean = false

    fun play(path: String, startMs: Int = 0, endMs: Int? = null, loop: Boolean = false) {
        stopInternal(emitState = false)
        try {
            val mp = MediaPlayer().apply {
                setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                        .build()
                )
                setDataSource(path)
                prepare()
            }
            val totalDuration = mp.duration.coerceAtLeast(0)
            currentPath = path
            rangeStartMs = startMs.coerceIn(0, totalDuration)
            rangeEndMs = (endMs ?: totalDuration).coerceIn(rangeStartMs, totalDuration)
            loopRange = loop

            mp.setOnCompletionListener {
                if (loopRange && rangeEndMs > rangeStartMs) {
                    try {
                        mp.seekTo(rangeStartMs)
                        mp.start()
                    } catch (_: Exception) {
                        stop()
                    }
                } else {
                    stop()
                }
            }

            if (rangeStartMs > 0) {
                mp.seekTo(rangeStartMs)
            }
            mp.start()
            player = mp

            _state.value = PlaybackState(
                isPlaying = true,
                positionMs = rangeStartMs,
                durationMs = totalDuration,
                path = path
            )
            startTicker()
        } catch (e: Exception) {
            Log.e(LOG_TAG, "Failed to play $path", e)
            stop()
            throw e
        }
    }

    fun pause() {
        val mp = player ?: return
        try {
            if (mp.isPlaying) {
                mp.pause()
            }
            tickerJob?.cancel()
            tickerJob = null
            _state.value = _state.value.copy(
                isPlaying = false,
                positionMs = mp.currentPosition
            )
        } catch (e: Exception) {
            Log.w(LOG_TAG, "pause failed: ${e.message}")
        }
    }

    fun resume() {
        val mp = player ?: return
        try {
            if (!mp.isPlaying) {
                if (mp.currentPosition >= rangeEndMs || mp.currentPosition < rangeStartMs) {
                    mp.seekTo(rangeStartMs)
                }
                mp.start()
                _state.value = _state.value.copy(isPlaying = true)
                startTicker()
            }
        } catch (e: Exception) {
            Log.w(LOG_TAG, "resume failed: ${e.message}")
        }
    }

    fun seek(positionMs: Int) {
        val mp = player ?: return
        try {
            val target = positionMs.coerceIn(0, mp.duration.coerceAtLeast(0))
            mp.seekTo(target)
            _state.value = _state.value.copy(positionMs = target)
        } catch (e: Exception) {
            Log.w(LOG_TAG, "seek failed: ${e.message}")
        }
    }

    fun stop() {
        stopInternal(emitState = true)
    }

    private fun stopInternal(emitState: Boolean) {
        tickerJob?.cancel()
        tickerJob = null
        try {
            player?.stop()
        } catch (_: Exception) {
        }
        try {
            player?.release()
        } catch (_: Exception) {
        }
        player = null
        currentPath = null
        if (emitState) {
            _state.value = PlaybackState(isPlaying = false, positionMs = 0, durationMs = 0, path = null)
        }
    }

    private fun startTicker() {
        tickerJob?.cancel()
        tickerJob = scope.launch {
            while (isActive) {
                val mp = player ?: break
                val playing = try {
                    mp.isPlaying
                } catch (_: Exception) {
                    false
                }
                if (!playing) break
                val pos = try {
                    mp.currentPosition
                } catch (_: Exception) {
                    0
                }
                if (rangeEndMs > 0 && pos >= rangeEndMs) {
                    if (loopRange) {
                        try {
                            mp.seekTo(rangeStartMs)
                        } catch (_: Exception) {
                            stop()
                            break
                        }
                    } else {
                        stop()
                        break
                    }
                } else {
                    _state.value = PlaybackState(
                        isPlaying = true,
                        positionMs = pos,
                        durationMs = mp.duration.coerceAtLeast(0),
                        path = currentPath
                    )
                }
                delay(40L)
            }
        }
    }

    fun release() {
        stopInternal(emitState = false)
        scope.cancel()
    }
}
