package de.loicezt.stickers

import android.content.ContentValues
import android.content.Intent
import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Bundle
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.util.Log
import androidx.annotation.NonNull
import androidx.annotation.RequiresApi
import de.loicezt.stickers.audio.AudioEngine
import de.loicezt.stickers.audio.NativeAudioPlayer
import de.loicezt.stickers.audio.SoundStickerMp4Exporter
import de.loicezt.stickers.video.CropAndScale
import de.loicezt.stickers.video.LibWebP
import de.loicezt.stickers.video.OverlayAndEncode
import de.loicezt.stickers.video.StickerOptionsAnalyzer
import de.loicezt.stickers.video.VideoThumbnails
import de.loicezt.stickers.video.WebPConfig
import de.loicezt.stickers.video.WebpExifHelper
import de.loicezt.stickers.video.WhatsAppStickerSanitizer
import de.loicezt.stickers.whatsapp.WaNativeClient
import de.loicezt.stickers.whatsapp.WhatsAppWebSenderActivity
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

class MainActivity : FlutterActivity() {
    private val METHOD_CHANNEL_NAME = "de.loicezt.stickers/methods"
    private val TRIM_CHANNEL_NAME = "de.loicezt.stickers/progress_trim"
    private val ECODE_CHANNEL_NAME = "de.loicezt.stickers/progress_encode"
    private val THUMBNAILS_CHANNEL_NAME = "de.loicezt.stickers/thumbnails"
    private val AUDIO_PLAYER_CHANNEL_NAME = "de.loicezt.stickers/audio_player"

    private lateinit var cropAndScale: CropAndScale
    private lateinit var overlayAndEncode: OverlayAndEncode
    private lateinit var audioPlayer: NativeAudioPlayer
    private val scope = CoroutineScope(
        Dispatchers.Main + SupervisorJob()
    )

    override fun onCreate(savedInstanceState: Bundle?) {
        handleViewIntent(intent)
        super.onCreate(savedInstanceState)
    }

    override fun onNewIntent(intent: Intent) {
        handleViewIntent(intent)
        setIntent(intent)
        super.onNewIntent(intent)
    }

    private fun handleViewIntent(intent: Intent?) {
        if (intent == null || intent.action != Intent.ACTION_VIEW) return

        val uris = ArrayList<Uri>()
        intent.data?.let { uris.add(it) }
        intent.clipData?.let { clipData ->
            for (i in 0 until clipData.itemCount) {
                val itemUri = clipData.getItemAt(i).uri
                if (itemUri != null && !uris.contains(itemUri)) {
                    uris.add(itemUri)
                }
            }
        }

        if (uris.isEmpty()) return

        if (uris.size == 1) {
            intent.action = Intent.ACTION_SEND
            intent.putExtra(Intent.EXTRA_STREAM, uris[0])
        } else {
            intent.action = Intent.ACTION_SEND_MULTIPLE
            intent.putParcelableArrayListExtra(Intent.EXTRA_STREAM, uris)
        }
        intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        cropAndScale = CropAndScale()
        overlayAndEncode = OverlayAndEncode()
        audioPlayer = NativeAudioPlayer()

        // 1. Setup the MethodChannel to receive commands from Flutter
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            METHOD_CHANNEL_NAME
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "startTrim" -> {
                    val args = call.arguments as Map<*, *>
                    val inputFile = File(args["inputFile"] as String)
                    val outputFile = File(args["outputFile"] as String)
                    val startTimeUs = (args["startTimeUs"] as String).toLong()
                    val endTimeUs = (args["endTimeUs"] as String).toLong()
                    val speed = (args["speed"] as? Number)?.toDouble() ?: 1.0
                    val cropLeft = (args["cropLeft"] as? Number)?.toFloat() ?: 0f
                    val cropTop = (args["cropTop"] as? Number)?.toFloat() ?: 0f
                    val cropRight = (args["cropRight"] as? Number)?.toFloat() ?: 1f
                    val cropBottom = (args["cropBottom"] as? Number)?.toFloat() ?: 1f
                    val rotation = (args["rotation"] as? Number)?.toInt() ?: 0
                    val stretch = (args["stretch"] as? Boolean) ?: false
                    cropAndScale.start(
                        inputFile,
                        outputFile,
                        startTimeUs,
                        endTimeUs,
                        24,
                        speed,
                        cropLeft,
                        cropTop,
                        cropRight,
                        cropBottom,
                        rotation,
                        stretch
                    )
                    result.success(null)
                }

                "startOverlay" -> {
                    val args = call.arguments as? Map<*, *>;
                    if (args == null) {
                        result.error("INVALID_ARGUMENTS", "Arguments must be a map", null)
                        return@setMethodCallHandler
                    }
                    try {
                        val videoFile = File(args["videoFile"]!! as String)
                        val overlayFile = File(args["overlayFile"]!! as String)
                        val outputFile = File(args["outputFile"]!! as String)
                        overlayAndEncode.start(
                            videoFile,
                            overlayFile,
                            outputFile,
                            WebPConfig.fromMap(args["config"]!! as Map<*, *>),
                            args["fps"]!! as Int,
                            (args["cornerRoundness"] as? Number)?.toDouble() ?: 0.0
                        )
                        result.success(null)
                    } catch (e: NullPointerException) {
                        result.error(
                            "MISSING_ARGUMENT",
                            "Missing a required file path argument.",
                            null
                        )
                    }
                }

                "encodeWebp" -> {
                    val args = call.arguments as Map<*, *>
                    val rgba = args["rgba"] as ByteArray
                    val width = args["width"] as Int
                    val height = args["height"] as Int
                    val config = WebPConfig.fromMap(args["config"] as Map<*, *>)
                    scope.launch {
                        val bytes = withContext(Dispatchers.Default) {
                            LibWebP().nativeEncodeStill(rgba, width, height, config)
                        }
                        if (bytes == null) {
                            result.error("ENCODE_FAILED", "Could not encode WebP", null)
                        } else {
                            result.success(bytes)
                        }
                    }
                }

                "cancelOverlay" -> {
                    overlayAndEncode.cancel()
                    result.success(null)
                }

                "cancelTrim" -> {
                    cropAndScale.cancel()
                    result.success(null)
                }

                "probeAudio" -> {
                    val args = call.arguments as Map<*, *>
                    val path = args["path"] as String
                    scope.launch {
                        try {
                            val probe = withContext(Dispatchers.IO) {
                                AudioEngine.probeAudio(File(path)).toMap()
                            }
                            result.success(probe)
                        } catch (e: Exception) {
                            result.error("PROBE_AUDIO_FAILED", e.message, null)
                        }
                    }
                }

                "analyzeWaveform" -> {
                    val args = call.arguments as Map<*, *>
                    val path = args["path"] as String
                    val bars = (args["bars"] as? Number)?.toInt() ?: AudioEngine.PREVIEW_WAVEFORM_BARS
                    scope.launch {
                        try {
                            val data = withContext(Dispatchers.IO) {
                                AudioEngine.analyzeWaveform(File(path), bars)
                            }
                            result.success(data)
                        } catch (e: Exception) {
                            result.error("WAVEFORM_FAILED", e.message, null)
                        }
                    }
                }

                "extractAudio" -> {
                    val args = call.arguments as Map<*, *>
                    val inputPath = args["inputPath"] as String
                    val outputBase = args["outputBase"] as String
                    val startMs = (args["startMs"] as Number).toLong()
                    val endMs = (args["endMs"] as Number).toLong()
                    val bitrateKbps = (args["bitrateKbps"] as? Number)?.toInt() ?: AudioEngine.DEFAULT_OPUS_KBPS
                    val leadMs = (args["leadMs"] as? Number)?.toLong() ?: 0L
                    val stereo = (args["stereo"] as? Boolean) ?: false
                    val fadeMs = (args["fadeMs"] as? Number)?.toInt() ?: 0
                    scope.launch {
                        try {
                            val encoded = withContext(Dispatchers.IO) {
                                AudioEngine.extractAndEncodeAudio(
                                    inputFile = File(inputPath),
                                    outputBaseNoExt = File(outputBase),
                                    startMs = startMs,
                                    endMs = endMs,
                                    bitrateKbps = bitrateKbps,
                                    leadMs = leadMs,
                                    stereo = stereo,
                                    fadeMs = fadeMs,
                                     gain = (args["gain"] as? Number)?.toDouble() ?: 1.0
                                ).toMap()
                            }
                            result.success(encoded)
                        } catch (e: Throwable) {
                            Log.e("MainActivity", "extractAudio failed", e)
                            result.error("EXTRACT_AUDIO_FAILED", e.message ?: e.javaClass.simpleName, null)
                        }
                    }
                }

                "analyzeStickerOptions" -> {
                    val args = call.arguments as Map<*, *>
                    val mediaPath = args["mediaPath"] as String
                    val overlayPath = args["overlayPath"] as? String
                    val fitMode = (args["fitMode"] as? String) ?: "independiente"
                    val audioDurationMs = (args["audioDurationMs"] as? Number)?.toLong()
                    val maxBytes = (args["maxBytes"] as? Number)?.toInt() ?: StickerOptionsAnalyzer.MAX_STICKER_BYTES
                    scope.launch {
                        try {
                            val analysis = withContext(Dispatchers.IO) {
                                StickerOptionsAnalyzer.analyze(
                                    mediaFile = File(mediaPath),
                                    overlayFile = overlayPath?.let { File(it) },
                                    fitMode = fitMode,
                                    audioDurationMs = audioDurationMs,
                                    maxBytes = maxBytes
                                )
                            }
                            result.success(analysis)
                        } catch (e: Throwable) {
                            Log.e("MainActivity", "analyzeStickerOptions failed", e)
                            result.error("ANALYZE_OPTIONS_FAILED", e.message ?: e.javaClass.simpleName, null)
                        }
                    }
                }

                "encodeWithOption" -> {
                    val args = call.arguments as Map<*, *>
                    val mediaPath = args["mediaPath"] as String
                    val overlayPath = args["overlayPath"] as? String
                    val outputPath = args["outputPath"] as String
                    val side = (args["side"] as Number).toInt()
                    val fps = (args["fps"] as Number).toInt()
                    val fitMode = (args["fitMode"] as? String) ?: "independiente"
                    val audioDurationMs = (args["audioDurationMs"] as? Number)?.toLong()
                    val syncMs = (args["syncMs"] as? Number)?.toInt() ?: 0
                    val maxBytes = (args["maxBytes"] as? Number)?.toInt() ?: StickerOptionsAnalyzer.MAX_STICKER_BYTES
                    val packName = (args["packName"] as? String) ?: ""
                    val publisher = (args["publisher"] as? String) ?: ""
                    @Suppress("UNCHECKED_CAST")
                    val emojis = (args["emojis"] as? List<String>) ?: listOf("🔊")
                    val soundSha256 = args["soundSha256"] as? String
                    scope.launch {
                        try {
                            val res = withContext(Dispatchers.IO) {
                                StickerOptionsAnalyzer.encodeWithOption(
                                    mediaFile = File(mediaPath),
                                    overlayFile = overlayPath?.let { File(it) },
                                    outputFile = File(outputPath),
                                    side = side,
                                    fps = fps,
                                    fitMode = fitMode,
                                    audioDurationMs = audioDurationMs,
                                    syncMs = syncMs,
                                    maxBytes = maxBytes,
                                    packName = packName,
                                    publisher = publisher,
                                    emojis = emojis,
                                    soundSha256 = soundSha256,
                                     cornerRoundness = (args["cornerRoundness"] as? Number)?.toDouble() ?: 0.0,
                                    initialQuality = (args["initialQuality"] as? Number)?.toInt(),
                                    minimumQuality = (args["minimumQuality"] as? Number)?.toInt() ?: 2,
                                    highQuality = args["highQuality"] as? Boolean ?: false
                                )
                            }
                            result.success(res)
                        } catch (e: Throwable) {
                            Log.e("MainActivity", "encodeWithOption failed", e)
                            result.error("ENCODE_OPTION_FAILED", e.message ?: e.javaClass.simpleName, null)
                        }
                    }
                }

                "retagStickerWebp" -> {
                    val args = call.arguments as Map<*, *>
                    val stickerPath = args["stickerPath"] as String
                    val outputPath = args["outputPath"] as String
                    val packName = (args["packName"] as? String) ?: ""
                    val publisher = (args["publisher"] as? String) ?: ""
                    @Suppress("UNCHECKED_CAST")
                    val emojis = (args["emojis"] as? List<String>) ?: listOf("🔊")
                    val soundSha256 = args["soundSha256"] as? String
                    val forceAnimated = (args["forceAnimatedForSound"] as? Boolean) ?: false
                    val durationMs = (args["durationMs"] as? Number)?.toInt() ?: 3000
                    scope.launch {
                        try {
                            withContext(Dispatchers.IO) {
                                val exif = WebpExifHelper.buildWhatsAppExif(
                                    packName = packName,
                                    publisher = publisher,
                                    emojis = emojis,
                                    soundSha256 = soundSha256
                                )
                                val tagged = WebpExifHelper.retagWebp(
                                    webpBytes = File(stickerPath).readBytes(),
                                    exif = exif,
                                    forceAnimatedForSound = forceAnimated,
                                    durationMs = durationMs
                                )
                                File(outputPath).writeBytes(tagged)
                            }
                            result.success(outputPath)
                        } catch (e: Throwable) {
                            Log.e("MainActivity", "retagStickerWebp failed", e)
                            result.error("RETAG_WEBP_FAILED", e.message ?: e.javaClass.simpleName, null)
                        }
                    }
                }

                "openWhatsAppWebSender" -> {
                    val args = call.arguments as Map<*, *>
                    val stickerPath = args["stickerPath"] as String
                    val audioPath = args["audioPath"] as String
                    val audioDurationMs = (args["audioDurationMs"] as? Number)?.toInt() ?: 3000
                    val packName = (args["packName"] as? String) ?: ""
                    val publisher = (args["publisher"] as? String) ?: ""
                    @Suppress("UNCHECKED_CAST")
                    val emojis = ArrayList((args["emojis"] as? List<String>) ?: listOf("🔊"))
                    val intent = Intent(this@MainActivity, WhatsAppWebSenderActivity::class.java).apply {
                        putExtra(WhatsAppWebSenderActivity.EXTRA_STICKER_PATH, stickerPath)
                        putExtra(WhatsAppWebSenderActivity.EXTRA_AUDIO_PATH, audioPath)
                        putExtra(WhatsAppWebSenderActivity.EXTRA_AUDIO_DURATION_MS, audioDurationMs)
                        putExtra(WhatsAppWebSenderActivity.EXTRA_PACK_NAME, packName)
                        putExtra(WhatsAppWebSenderActivity.EXTRA_PUBLISHER, publisher)
                        putStringArrayListExtra(WhatsAppWebSenderActivity.EXTRA_EMOJIS, emojis)
                    }
                    startActivity(intent)
                    result.success(null)
                }

                "waNativeStatus" -> {
                    scope.launch {
                        try {
                            val res = withContext(Dispatchers.IO) {
                                WaNativeClient.getStatus(applicationContext)
                            }
                            result.success(res)
                        } catch (e: Throwable) {
                            Log.e("MainActivity", "waNativeStatus failed", e)
                            result.error("WA_STATUS_FAILED", e.message ?: e.javaClass.simpleName, null)
                        }
                    }
                }

                "waNativePairPhone" -> {
                    val args = call.arguments as Map<*, *>
                    val phone = (args["phone"] as? String) ?: ""
                    scope.launch {
                        try {
                            val res = withContext(Dispatchers.IO) {
                                WaNativeClient.pairPhone(applicationContext, phone)
                            }
                            result.success(res)
                        } catch (e: Throwable) {
                            Log.e("MainActivity", "waNativePairPhone failed", e)
                            result.error("WA_PAIR_FAILED", e.message ?: e.javaClass.simpleName, null)
                        }
                    }
                }

                "waNativeSendSoundSticker" -> {
                    val args = call.arguments as Map<*, *>
                    val stickerPath = args["stickerPath"] as String
                    val audioPath = args["audioPath"] as String
                    val audioDurationMs = (args["audioDurationMs"] as? Number)?.toInt() ?: 3000
                    @Suppress("UNCHECKED_CAST")
                    val waveform = (args["waveform"] as? List<Number>)?.map { it.toInt() }
                    val packName = (args["packName"] as? String) ?: ""
                    val publisher = (args["publisher"] as? String) ?: ""
                    @Suppress("UNCHECKED_CAST")
                    val emojis = (args["emojis"] as? List<String>) ?: listOf("🔊")
                    val targetPhone = (args["targetPhone"] as? String) ?: ""
                    scope.launch {
                        try {
                            val res = withContext(Dispatchers.IO) {
                                WaNativeClient.sendSoundSticker(
                                    context = applicationContext,
                                    stickerFile = File(stickerPath),
                                    audioFile = File(audioPath),
                                    audioDurationMs = audioDurationMs,
                                    waveform = waveform,
                                    packName = packName,
                                    publisher = publisher,
                                    emojis = emojis,
                                    targetPhone = targetPhone
                                )
                            }
                            result.success(res)
                        } catch (e: Throwable) {
                            Log.e("MainActivity", "waNativeSendSoundSticker failed", e)
                            result.error("WA_SEND_SOUND_FAILED", e.message ?: e.javaClass.simpleName, null)
                        }
                    }
                }

                "waNativeSendPlainSticker" -> {
                    val args = call.arguments as Map<*, *>
                    val stickerPath = args["stickerPath"] as String
                    val packName = (args["packName"] as? String) ?: ""
                    val publisher = (args["publisher"] as? String) ?: ""
                    @Suppress("UNCHECKED_CAST")
                    val emojis = (args["emojis"] as? List<String>) ?: listOf("😀")
                    val targetPhone = (args["targetPhone"] as? String) ?: ""
                    scope.launch {
                        try {
                            val res = withContext(Dispatchers.IO) {
                                WaNativeClient.sendPlainSticker(
                                    context = applicationContext,
                                    stickerFile = File(stickerPath),
                                    packName = packName,
                                    publisher = publisher,
                                    emojis = emojis,
                                    targetPhone = targetPhone
                                )
                            }
                            result.success(res)
                        } catch (e: Throwable) {
                            Log.e("MainActivity", "waNativeSendPlainSticker failed", e)
                            result.error("WA_SEND_PLAIN_FAILED", e.message ?: e.javaClass.simpleName, null)
                        }
                    }
                }

                "waNativeLogout" -> {
                    scope.launch {
                        try {
                            val res = withContext(Dispatchers.IO) {
                                WaNativeClient.logout(applicationContext)
                            }
                            result.success(res)
                        } catch (e: Throwable) {
                            Log.e("MainActivity", "waNativeLogout failed", e)
                            result.error("WA_LOGOUT_FAILED", e.message ?: e.javaClass.simpleName, null)
                        }
                    }
                }

                "openWhatsAppApp" -> {
                    try {
                        val pm = packageManager
                        val launch = pm.getLaunchIntentForPackage("com.whatsapp")
                            ?: pm.getLaunchIntentForPackage("com.whatsapp.w4b")
                        if (launch != null) {
                            launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            startActivity(launch)
                            result.success(true)
                        } else {
                            result.success(false)
                        }
                    } catch (e: Throwable) {
                        result.success(false)
                    }
                }

                "exportSoundMp4" -> {
                    val args = call.arguments as Map<*, *>
                    val stickerPath = args["stickerPath"] as String
                    val audioPath = args["audioPath"] as? String
                    val outputPath = args["outputPath"] as String
                    val bgColor = (args["backgroundColor"] as? Number)?.toInt() ?: android.graphics.Color.BLACK
                    val durationMs = (args["durationMs"] as? Number)?.toLong()
                    scope.launch {
                        try {
                            withContext(Dispatchers.IO) {
                                SoundStickerMp4Exporter.exportToMp4(
                                    stickerFile = File(stickerPath),
                                    audioFile = audioPath?.let { File(it) },
                                    outputFile = File(outputPath),
                                    backgroundColorArgb = bgColor,
                                    durationMsOverride = durationMs
                                )
                            }
                            result.success(outputPath)
                        } catch (e: Exception) {
                            result.error("EXPORT_MP4_FAILED", e.message, null)
                        }
                    }
                }

                "audioPlay" -> {
                    val args = call.arguments as Map<*, *>
                    val path = args["path"] as String
                    val startMs = (args["startMs"] as? Number)?.toInt() ?: 0
                    val endMs = (args["endMs"] as? Number)?.toInt()
                    val loop = (args["loop"] as? Boolean) ?: false
                    try {
                        audioPlayer.play(path, startMs, endMs, loop)
                        result.success(null)
                    } catch (e: Exception) {
                        result.error("AUDIO_PLAY_FAILED", e.message, null)
                    }
                }

                "audioPause" -> {
                    audioPlayer.pause()
                    result.success(null)
                }

                "audioResume" -> {
                    audioPlayer.resume()
                    result.success(null)
                }

                "audioSeek" -> {
                    val args = call.arguments as Map<*, *>
                    val positionMs = (args["positionMs"] as Number).toInt()
                    audioPlayer.seek(positionMs)
                    result.success(null)
                }

                "audioStop" -> {
                    audioPlayer.stop()
                    result.success(null)
                }

                "prepareWhatsAppPack" -> {
                    val args = call.arguments as Map<*, *>
                    val traySource = File(args["traySource"] as String)
                    val trayOutput = File(args["trayOutput"] as String)
                    val waReadyDir = File(args["waReadyDir"] as String)
                    val animated = (args["animated"] as? Boolean) ?: false
                    @Suppress("UNCHECKED_CAST")
                    val stickerPaths = (args["stickerPaths"] as List<String>).map { File(it) }
                    scope.launch {
                        try {
                            val prepared = withContext(Dispatchers.IO) {
                                WhatsAppStickerSanitizer.preparePack(
                                    traySourceFile = traySource,
                                    trayOutputFile = trayOutput,
                                    stickerFiles = stickerPaths,
                                    waReadyDir = waReadyDir,
                                    animated = animated
                                ).toMap()
                            }
                            result.success(prepared)
                        } catch (e: Exception) {
                            result.error("PREPARE_WA_PACK_FAILED", e.message, null)
                        }
                    }
                }

                "probeVideoInfo" -> {
                    val args = call.arguments as Map<*, *>
                    val path = args["path"] as String
                    scope.launch {
                        try {
                            val info = withContext(Dispatchers.IO) {
                                val retriever = MediaMetadataRetriever()
                                try {
                                    retriever.setDataSource(path)
                                    val durationMs = retriever
                                        .extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
                                        ?.toLongOrNull() ?: 0L
                                    val width = retriever
                                        .extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)
                                        ?.toIntOrNull() ?: 0
                                    val height = retriever
                                        .extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)
                                        ?.toIntOrNull() ?: 0
                                    val rotation = retriever
                                        .extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)
                                        ?.toIntOrNull() ?: 0
                                    mapOf(
                                        "durationMs" to durationMs,
                                        "width" to width,
                                        "height" to height,
                                        "rotation" to rotation
                                    )
                                } finally {
                                    try {
                                        retriever.release()
                                    } catch (_: Exception) {
                                    }
                                }
                            }
                            result.success(info)
                        } catch (e: Exception) {
                            result.error("PROBE_VIDEO_FAILED", e.message ?: e.javaClass.simpleName, null)
                        }
                    }
                }

                "extractVideoFrame" -> {
                    val args = call.arguments as Map<*, *>
                    val path = args["path"] as String
                    val outputPath = args["outputPath"] as String
                    val timeMs = (args["timeMs"] as? Number)?.toLong() ?: 0L
                    scope.launch {
                        try {
                            val out = withContext(Dispatchers.IO) {
                                val retriever = MediaMetadataRetriever()
                                var bitmap: Bitmap? = null
                                try {
                                    retriever.setDataSource(path)
                                    val timeUs = timeMs.coerceAtLeast(0L) * 1000L
                                    bitmap = retriever.getFrameAtTime(timeUs, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                                        ?: retriever.getFrameAtTime(0L)
                                        ?: throw IllegalStateException("Could not extract video frame")
                                    val outFile = File(outputPath)
                                    outFile.parentFile?.mkdirs()
                                    outFile.outputStream().use { stream ->
                                        bitmap.compress(Bitmap.CompressFormat.PNG, 100, stream)
                                    }
                                    outFile.absolutePath
                                } finally {
                                    bitmap?.recycle()
                                    try {
                                        retriever.release()
                                    } catch (_: Exception) {
                                    }
                                }
                            }
                            result.success(out)
                        } catch (e: Exception) {
                            result.error("EXTRACT_FRAME_FAILED", e.message ?: e.javaClass.simpleName, null)
                        }
                    }
                }

                "saveMediaToDownloads" -> {
                    val args = call.arguments as Map<*, *>
                    val sourcePath = args["sourcePath"] as String
                    val fileName = args["fileName"] as String
                    val mimeType = args["mimeType"] as String
                    scope.launch {
                        try {
                            val savedResult = withContext(Dispatchers.IO) {
                                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
                                    mapOf("saved" to false)
                                } else {
                                    val sourceFile = File(sourcePath)
                                    if (!sourceFile.exists()) {
                                        throw IllegalStateException("Source file does not exist")
                                    }
                                    val (collection, relativeDir) = when {
                                        mimeType.startsWith("video/") -> Pair(
                                            MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
                                            Environment.DIRECTORY_MOVIES + "/Stickers"
                                        )
                                        mimeType.startsWith("image/") -> Pair(
                                            MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                                            Environment.DIRECTORY_PICTURES + "/Stickers"
                                        )
                                        else -> Pair(
                                            MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                                            Environment.DIRECTORY_DOWNLOADS + "/Stickers"
                                        )
                                    }
                                    val values = ContentValues().apply {
                                        put(MediaStore.MediaColumns.DISPLAY_NAME, fileName)
                                        put(MediaStore.MediaColumns.MIME_TYPE, mimeType)
                                        put(MediaStore.MediaColumns.RELATIVE_PATH, relativeDir)
                                        put(MediaStore.MediaColumns.IS_PENDING, 1)
                                    }
                                    val resolver = applicationContext.contentResolver
                                    val itemUri = resolver.insert(collection, values)
                                        ?: throw IllegalStateException("Failed to create MediaStore entry")
                                    try {
                                        val outStream = resolver.openOutputStream(itemUri)
                                            ?: throw IllegalStateException("Failed to open MediaStore output stream")
                                        outStream.use { out ->
                                            sourceFile.inputStream().use { input ->
                                                input.copyTo(out)
                                            }
                                        }
                                        val doneValues = ContentValues().apply {
                                            put(MediaStore.MediaColumns.IS_PENDING, 0)
                                        }
                                        resolver.update(itemUri, doneValues, null, null)
                                        mapOf("saved" to true, "uri" to itemUri.toString())
                                    } catch (e: Exception) {
                                        try {
                                            resolver.delete(itemUri, null, null)
                                        } catch (_: Exception) {
                                        }
                                        throw e
                                    }
                                }
                            }
                            result.success(savedResult)
                        } catch (e: Exception) {
                            result.error("SAVE_MEDIA_FAILED", e.message ?: e.javaClass.simpleName, null)
                        }
                    }
                }

                else -> result.notImplemented()
            }
        }

        // Streams {index, bytes} thumbnails for the video given in the listen arguments
        EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            THUMBNAILS_CHANNEL_NAME
        ).setStreamHandler(
            object : EventChannel.StreamHandler {
                private var job: Job? = null

                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    if (events == null) return
                    val args = arguments as Map<*, *>
                    val path = args["path"] as String
                    val count = (args["count"] as Number).toInt()
                    val shortSide = (args["shortSide"] as Number).toInt()
                    job?.cancel()
                    job = scope.launch {
                        try {
                            withContext(Dispatchers.IO) {
                                VideoThumbnails.extract(path, count, shortSide) { index, bytes ->
                                    withContext(Dispatchers.Main) {
                                        events.success(mapOf("index" to index, "bytes" to bytes))
                                    }
                                }
                            }
                            events.endOfStream()
                        } catch (e: CancellationException) {
                            throw e
                        } catch (e: Exception) {
                            events.error("THUMBNAIL_FAILED", e.message, null)
                        }
                    }
                }

                override fun onCancel(arguments: Any?) {
                    job?.cancel()
                    job = null
                }
            }
        )

        // 2. Setup the EventChannel to stream updates to Flutter
        EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            TRIM_CHANNEL_NAME
        ).setStreamHandler(
            object : EventChannel.StreamHandler {
                private var eventScope: CoroutineScope? = null

                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    if (events == null) return
                    // Combine both state and progress flows into a single stream
                    eventScope = CoroutineScope(Dispatchers.Main + SupervisorJob())
                    eventScope?.launch {
                        cropAndScale.status.combine(cropAndScale.progress) { status, progress ->
                            mapOf(
                                "status" to status.name,
                                "progress" to progress.progress,
                                "currentFrame" to progress.currentFrame,
                                "totalFrames" to progress.totalFrames
                            )
                        }.collect { update ->
                            events.success(update)
                        }
                    }
                }

                override fun onCancel(arguments: Any?) {
                    eventScope?.cancel()
                    eventScope = null
                }
            }
        )
        EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            ECODE_CHANNEL_NAME
        ).setStreamHandler(
            object : EventChannel.StreamHandler {
                private var eventScope: CoroutineScope? = null

                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    if (events == null) return

                    eventScope = CoroutineScope(Dispatchers.Main + SupervisorJob())
                    eventScope?.launch {
                        overlayAndEncode.status.combine(overlayAndEncode.progress) { status, progress ->
                            mapOf(
                                "status" to status.name,
                                "progress" to progress.progress,
                                "currentFrame" to progress.currentFrame,
                                "totalFrames" to progress.totalFrames
                            )
                        }.collect { update ->
                            events.success(update)
                        }
                    }
                }

                override fun onCancel(arguments: Any?) {
                    eventScope?.cancel()
                    eventScope = null
                }
            }
        )
        EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            AUDIO_PLAYER_CHANNEL_NAME
        ).setStreamHandler(
            object : EventChannel.StreamHandler {
                private var eventScope: CoroutineScope? = null

                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    if (events == null) return
                    eventScope = CoroutineScope(Dispatchers.Main + SupervisorJob())
                    eventScope?.launch {
                        audioPlayer.state.collect { state ->
                            events.success(state.toMap())
                        }
                    }
                }

                override fun onCancel(arguments: Any?) {
                    eventScope?.cancel()
                    eventScope = null
                }
            }
        )
    }

    override fun onDestroy() {
        super.onDestroy()
        if (this::audioPlayer.isInitialized) {
            audioPlayer.release()
        }
        if (this::cropAndScale.isInitialized) {
            cropAndScale.release()
        }
        if (this::overlayAndEncode.isInitialized) {
            overlayAndEncode.release()
        }
        scope.cancel()
    }
}

