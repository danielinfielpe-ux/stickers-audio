package de.loicezt.stickers.whatsapp

import android.content.Context
import de.loicezt.stickers.audio.AudioEngine
import de.loicezt.stickers.video.LibWebP
import de.loicezt.stickers.video.WebpExifHelper
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.UUID
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * Kotlin bridge to the embedded Go `whatsmeow` shared library (`libwa_native.so`).
 * Provides on-device WhatsApp linking via 8-digit phone code and direct sending of
 * real sound stickers (`AudioStickerMessage` + `StickerMessage.audioMessage` + `"sound-sha256"` EXIF).
 */
object WaNativeClient {

    init {
        System.loadLibrary("wa_native")
        System.loadLibrary("stickers")
    }

    @Volatile
    private var initialized = false

    private external fun nativeInit(dbPath: String): String
    private external fun nativeGetStatus(): String
    private external fun nativePairPhone(phone: String): String
    private external fun nativeSendSoundSticker(
        webpPath: String,
        oggPath: String,
        seconds: Int,
        side: Int,
        waveformJson: String,
        targetPhone: String
    ): String

    private external fun nativeSendPlainSticker(
        webpPath: String,
        side: Int,
        isAnimated: Int,
        targetPhone: String
    ): String

    private external fun nativeLogout(): String

    private fun parseJsonMap(raw: String): Map<String, Any?> {
        val obj = JSONObject(raw)
        val map = HashMap<String, Any?>()
        val keys = obj.keys()
        while (keys.hasNext()) {
            val k = keys.next()
            val v = obj.get(k)
            map[k] = if (v == JSONObject.NULL) null else v
        }
        return map
    }

    @Synchronized
    fun ensureInitialized(context: Context): Map<String, Any?> {
        val appCtx = context.applicationContext
        val dbFile = File(appCtx.filesDir, "wa_native.db")
        val res = parseJsonMap(nativeInit(dbFile.absolutePath))
        if (res["ok"] == true || res.containsKey("state")) {
            initialized = true
        }
        return res
    }

    fun getStatus(context: Context): Map<String, Any?> {
        if (!initialized) {
            ensureInitialized(context)
        }
        val status = parseJsonMap(nativeGetStatus())
        if (status["loggedIn"] == true) {
            WaPairingService.stop(context.applicationContext)
        }
        return status
    }

    fun pairPhone(context: Context, phone: String): Map<String, Any?> {
        val appCtx = context.applicationContext
        if (!initialized) {
            ensureInitialized(appCtx)
        }
        WaPairingService.start(appCtx)
        val res = parseJsonMap(nativePairPhone(phone))
        val code = res["code"] as? String
        if (res["ok"] == true && !code.isNullOrBlank()) {
            WaPairingService.start(appCtx, code)
        } else if (res["alreadyLoggedIn"] == true || res["ok"] != true) {
            WaPairingService.stop(appCtx)
        }
        return res
    }

    fun logout(context: Context): Map<String, Any?> {
        val appCtx = context.applicationContext
        WaPairingService.stop(appCtx)
        if (!initialized) {
            ensureInitialized(appCtx)
        }
        return parseJsonMap(nativeLogout())
    }

    fun sendSoundSticker(
        context: Context,
        stickerFile: File,
        audioFile: File,
        audioDurationMs: Int,
        waveform: List<Int>?,
        packName: String,
        publisher: String,
        emojis: List<String>,
        targetPhone: String = ""
    ): Map<String, Any?> {
        val appCtx = context.applicationContext
        if (!initialized) {
            ensureInitialized(appCtx)
        }
        if (!stickerFile.exists() || !audioFile.exists()) {
            return mapOf("ok" to false, "error" to "Falta el archivo del sticker o del audio.")
        }
        val tempAudioBase = File(appCtx.cacheDir, "wa_aud_${UUID.randomUUID()}")
        val readyAudioFile = AudioEngine.ensureCleanWhatsAppAudio(audioFile, tempAudioBase)
        val tmpFile = File(appCtx.cacheDir, "wa_snd_${UUID.randomUUID()}.webp")
        try {
            val audioBytes = readyAudioFile.readBytes()
            if (audioBytes.size > 1_000_000) {
                return mapOf("ok" to false, "error" to "El audio supera 1 MB (${audioBytes.size / 1000} KB).")
            }
            val soundSha = WebpExifHelper.sha256Base64(audioBytes)
            val exif = WebpExifHelper.buildWhatsAppExif(
                packName = packName,
                publisher = publisher,
                emojis = emojis.ifEmpty { listOf("🔊") },
                soundSha256 = soundSha
            )
            val taggedWebp = WebpExifHelper.retagWebp(
                webpBytes = stickerFile.readBytes(),
                exif = exif,
                forceAnimatedForSound = true,
                durationMs = audioDurationMs.coerceAtLeast(1000)
            )
            if (taggedWebp.size > 10_000_000) {
                return mapOf("ok" to false, "error" to "El sticker WebP supera 10 MB (modo local; exporta un archivo más pequeño para enviar) (${taggedWebp.size / 1000} KB).")
            }

            val dims = LibWebP().nativeGetInfo(taggedWebp)
            val side = dims?.getOrNull(0) ?: 512
            val seconds = max(1, (audioDurationMs / 1000.0).roundToInt())
            val wfJson = if (waveform != null && waveform.isNotEmpty()) {
                JSONArray(waveform).toString()
            } else {
                ""
            }

            tmpFile.writeBytes(taggedWebp)
            return parseJsonMap(
                nativeSendSoundSticker(
                    webpPath = tmpFile.absolutePath,
                    oggPath = readyAudioFile.absolutePath,
                    seconds = seconds,
                    side = side,
                    waveformJson = wfJson,
                    targetPhone = targetPhone
                )
            )
        } finally {
            try {
                if (tmpFile.exists()) tmpFile.delete()
            } catch (_: Exception) {
            }
            if (readyAudioFile.absolutePath != audioFile.absolutePath) {
                try {
                    if (readyAudioFile.exists()) readyAudioFile.delete()
                } catch (_: Exception) {
                }
            }
        }
    }

    fun sendPlainSticker(
        context: Context,
        stickerFile: File,
        packName: String,
        publisher: String,
        emojis: List<String>,
        targetPhone: String = ""
    ): Map<String, Any?> {
        val appCtx = context.applicationContext
        if (!initialized) {
            ensureInitialized(appCtx)
        }
        if (!stickerFile.exists()) {
            return mapOf("ok" to false, "error" to "Falta el archivo del sticker.")
        }
        val raw = stickerFile.readBytes()
        val chunks = WebpExifHelper.readChunks(raw)
        val isAnimated = chunks.any { it.fourcc == "ANIM" || it.fourcc == "ANMF" }
        val exif = WebpExifHelper.buildWhatsAppExif(
            packName = packName,
            publisher = publisher,
            emojis = emojis.ifEmpty { listOf("😀") },
            soundSha256 = null
        )
        val taggedWebp = WebpExifHelper.retagWebp(
            webpBytes = raw,
            exif = exif,
            forceAnimatedForSound = false
        )
        if (taggedWebp.size > 10_000_000) {
            return mapOf("ok" to false, "error" to "El sticker supera 10 MB; solo exportación local.")
        }
        val dims = LibWebP().nativeGetInfo(taggedWebp)
        val side = dims?.getOrNull(0) ?: 512

        val tmpFile = File(appCtx.cacheDir, "wa_pln_${UUID.randomUUID()}.webp")
        try {
            tmpFile.writeBytes(taggedWebp)
            return parseJsonMap(
                nativeSendPlainSticker(
                    webpPath = tmpFile.absolutePath,
                    side = side,
                    isAnimated = if (isAnimated) 1 else 0,
                    targetPhone = targetPhone
                )
            )
        } finally {
            try {
                if (tmpFile.exists()) tmpFile.delete()
            } catch (_: Exception) {
            }
        }
    }
}
