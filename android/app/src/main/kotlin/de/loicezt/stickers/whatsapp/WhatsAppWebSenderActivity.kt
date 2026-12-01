package de.loicezt.stickers.whatsapp

import android.annotation.SuppressLint
import android.app.Activity
import android.graphics.Color
import android.graphics.drawable.GradientDrawable
import android.os.Bundle
import android.util.Base64
import android.util.Log
import android.util.TypedValue
import android.view.Gravity
import android.view.ViewGroup
import android.webkit.ConsoleMessage
import android.webkit.CookieManager
import android.webkit.JavascriptInterface
import android.webkit.WebChromeClient
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import de.loicezt.stickers.video.LibWebP
import de.loicezt.stickers.video.WebpExifHelper
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * Integrated Desktop-mode WhatsApp Web Activity that injects `WA-audio-stickers`'s `wa.js`
 * mechanism to upload the sticker's Ogg/Opus audio and send a REAL WhatsApp sound sticker
 * (with `stickerAudio` / `audioStickerMessage` protobuf + `sound-sha256` EXIF) directly
 * from the Android device — no PC or external bot required.
 */
class WhatsAppWebSenderActivity : Activity() {

    companion object {
        private const val LOG_TAG = "WaWebSender"
        const val EXTRA_STICKER_PATH = "sticker_path"
        const val EXTRA_AUDIO_PATH = "audio_path"
        const val EXTRA_AUDIO_DURATION_MS = "audio_duration_ms"
        const val EXTRA_PACK_NAME = "pack_name"
        const val EXTRA_PUBLISHER = "publisher"
        const val EXTRA_EMOJIS = "emojis"

        private const val DESKTOP_UA =
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36"
    }

    private lateinit var webView: WebView
    private lateinit var statusView: TextView
    private lateinit var btnSelf: Button
    private lateinit var btnOpenChat: Button
    private lateinit var btnForward: Button
    private val scope = CoroutineScope(Dispatchers.Main + SupervisorJob())

    private var stickerPath: String = ""
    private var audioPath: String = ""
    private var audioDurationMs: Int = 3000
    private var packName: String = ""
    private var publisher: String = ""
    private var emojis: List<String> = listOf("🔊")

    private var waReady = false
    private var sending = false
    private var cachedWebpB64: String? = null
    private var cachedAudioB64: String? = null
    private var cachedAudioMime: String = "audio/ogg; codecs=opus"
    private var cachedSide: Int = 512

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        stickerPath = intent.getStringExtra(EXTRA_STICKER_PATH) ?: ""
        audioPath = intent.getStringExtra(EXTRA_AUDIO_PATH) ?: ""
        audioDurationMs = intent.getIntExtra(EXTRA_AUDIO_DURATION_MS, 3000).coerceAtLeast(1000)
        packName = intent.getStringExtra(EXTRA_PACK_NAME) ?: ""
        publisher = intent.getStringExtra(EXTRA_PUBLISHER) ?: ""
        emojis = intent.getStringArrayListExtra(EXTRA_EMOJIS)?.takeIf { it.isNotEmpty() } ?: listOf("🔊")

        val dp = { v: Int -> TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v.toFloat(), resources.displayMetrics).toInt() }

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(Color.parseColor("#111B21"))
            layoutParams = ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
        }

        // Top control bar
        val header = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(Color.parseColor("#202C33"))
            setPadding(dp(12), dp(10), dp(12), dp(8))
        }

        val titleRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }

        val titleView = TextView(this).apply {
            text = "WhatsApp Web · Sticker con sonido"
            setTextColor(Color.parseColor("#E9EDEF"))
            textSize = 15f
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        }

        val btnReload = makeSmallButton("↻", "#2A3942", "#E9EDEF", dp) {
            waReady = false
            updateButtons()
            setStatus("Recargando WhatsApp Web…")
            webView.reload()
        }
        val btnClose = makeSmallButton("✕", "#2A3942", "#E9EDEF", dp) { finish() }

        titleRow.addView(titleView)
        titleRow.addView(btnReload)
        titleRow.addView(btnClose)

        statusView = TextView(this).apply {
            text = "Cargando WhatsApp Web… Si no iniciaste sesión, usa «Vincular con número de teléfono»."
            setTextColor(Color.parseColor("#8696A0"))
            textSize = 12f
            setPadding(0, dp(4), 0, dp(6))
        }

        val actionsRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }

        btnSelf = makeActionButton("A mi chat (Tú)", "#00A884", "#FFFFFF", dp) {
            triggerPublish(destino = "propio", abrirReenviar = false)
        }
        btnOpenChat = makeActionButton("Chat abierto", "#2A3942", "#E9EDEF", dp) {
            triggerPublish(destino = "abierto", abrirReenviar = false)
        }
        btnForward = makeActionButton("Reenviar…", "#2A3942", "#E9EDEF", dp) {
            triggerPublish(destino = "propio", abrirReenviar = true)
        }

        actionsRow.addView(btnSelf)
        actionsRow.addView(btnOpenChat)
        actionsRow.addView(btnForward)

        header.addView(titleRow)
        header.addView(statusView)
        header.addView(actionsRow)
        root.addView(header)

        // Desktop-mode WebView
        webView = WebView(this).apply {
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f)
            settings.apply {
                javaScriptEnabled = true
                domStorageEnabled = true
                databaseEnabled = true
                userAgentString = DESKTOP_UA
                useWideViewPort = true
                loadWithOverviewMode = true
                builtInZoomControls = true
                displayZoomControls = false
                mediaPlaybackRequiresUserGesture = false
                mixedContentMode = WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE
            }
            val cm = CookieManager.getInstance()
            cm.setAcceptCookie(true)
            cm.setAcceptThirdPartyCookies(this, true)

            addJavascriptInterface(JsBridge(), "AndroidWaBridge")
            webChromeClient = object : WebChromeClient() {
                override fun onConsoleMessage(cm: ConsoleMessage): Boolean {
                    Log.d(LOG_TAG, "[JS ${cm.messageLevel()}] ${cm.message()}")
                    return true
                }
            }
            webViewClient = object : WebViewClient() {
                override fun onPageFinished(view: WebView, url: String?) {
                    super.onPageFinished(view, url)
                    if (url != null && url.contains("web.whatsapp.com")) {
                        injectWaEngine()
                    }
                }
            }
        }
        root.addView(webView)
        setContentView(root)
        updateButtons()

        preparePayloadAsync()
        webView.loadUrl("https://web.whatsapp.com/")
    }

    private fun preparePayloadAsync() {
        scope.launch {
            try {
                withContext(Dispatchers.IO) {
                    val sFile = File(stickerPath)
                    val aFile = File(audioPath)
                    if (!sFile.exists() || !aFile.exists()) {
                        throw IllegalStateException("Falta el archivo del sticker o del audio.")
                    }
                    val audioBytes = aFile.readBytes()
                    if (audioBytes.size > 1_000_000) {
                        throw IllegalStateException("El audio supera 1 MB (${audioBytes.size / 1000} KB).")
                    }
                    val soundSha = WebpExifHelper.sha256Base64(audioBytes)
                    val rawWebp = sFile.readBytes()
                    val exif = WebpExifHelper.buildWhatsAppExif(
                        packName = packName,
                        publisher = publisher,
                        emojis = emojis,
                        soundSha256 = soundSha
                    )
                    // Ensure WebP carries WhatsApp EXIF ("sound-sha256") and is animated if it was static
                    val taggedWebp = WebpExifHelper.retagWebp(
                        webpBytes = rawWebp,
                        exif = exif,
                        forceAnimatedForSound = true,
                        durationMs = audioDurationMs
                    )
                    val dims = LibWebP().nativeGetInfo(taggedWebp)
                    cachedSide = dims?.getOrNull(0) ?: 512
                    cachedWebpB64 = Base64.encodeToString(taggedWebp, Base64.NO_WRAP)
                    cachedAudioB64 = Base64.encodeToString(audioBytes, Base64.NO_WRAP)
                    cachedAudioMime = if (aFile.extension.lowercase() == "m4a") "audio/mp4" else "audio/ogg; codecs=opus"
                }
                updateButtons()
            } catch (e: Exception) {
                Log.e(LOG_TAG, "Payload prepare failed", e)
                setStatus("Error preparando sticker: ${e.message}")
            }
        }
    }

    private fun injectWaEngine() {
        webView.evaluateJavascript(WA_ENGINE_JS, null)
    }

    private fun triggerPublish(destino: String, abrirReenviar: Boolean) {
        if (!waReady || sending || cachedWebpB64 == null || cachedAudioB64 == null) return
        sending = true
        updateButtons()
        setStatus("Enviando sticker con sonido…")
        val sec = max(1, (audioDurationMs / 1000.0).roundToInt())
        val js = "window.__WAAS_ANDROID && window.__WAAS_ANDROID.publish('$destino', $abrirReenviar, $sec, $cachedSide);"
        webView.evaluateJavascript(js, null)
    }

    private fun setStatus(msg: String) {
        runOnUiThread {
            statusView.text = msg
        }
    }

    private fun updateButtons() {
        runOnUiThread {
            val enabled = waReady && !sending && cachedWebpB64 != null && cachedAudioB64 != null
            btnSelf.isEnabled = enabled
            btnOpenChat.isEnabled = enabled
            btnForward.isEnabled = enabled
            btnSelf.alpha = if (enabled) 1f else 0.45f
            btnOpenChat.alpha = if (enabled) 1f else 0.45f
            btnForward.alpha = if (enabled) 1f else 0.45f
        }
    }

    private fun makeActionButton(label: String, bgHex: String, fgHex: String, dp: (Int) -> Int, onClick: () -> Unit): Button {
        return Button(this).apply {
            text = label
            isAllCaps = false
            textSize = 12.5f
            setTextColor(Color.parseColor(fgHex))
            background = GradientDrawable().apply {
                setColor(Color.parseColor(bgHex))
                cornerRadius = dp(16).toFloat()
            }
            setPadding(dp(10), dp(6), dp(10), dp(6))
            layoutParams = LinearLayout.LayoutParams(0, dp(36), 1f).apply {
                setMargins(dp(3), 0, dp(3), 0)
            }
            setOnClickListener { onClick() }
        }
    }

    private fun makeSmallButton(label: String, bgHex: String, fgHex: String, dp: (Int) -> Int, onClick: () -> Unit): Button {
        return Button(this).apply {
            text = label
            isAllCaps = false
            textSize = 14f
            setTextColor(Color.parseColor(fgHex))
            background = GradientDrawable().apply {
                setColor(Color.parseColor(bgHex))
                cornerRadius = dp(12).toFloat()
            }
            setPadding(0, 0, 0, 0)
            layoutParams = LinearLayout.LayoutParams(dp(34), dp(30)).apply {
                setMargins(dp(6), 0, 0, 0)
            }
            setOnClickListener { onClick() }
        }
    }

    inner class JsBridge {
        @JavascriptInterface
        fun getWebpBase64(): String = cachedWebpB64 ?: ""

        @JavascriptInterface
        fun getAudioBase64(): String = cachedAudioB64 ?: ""

        @JavascriptInterface
        fun getAudioMime(): String = cachedAudioMime

        @JavascriptInterface
        fun onWaReady() {
            waReady = true
            setStatus("WhatsApp Web listo ✓ Elegí dónde enviar el sticker con sonido.")
            updateButtons()
        }

        @JavascriptInterface
        fun onProgress(msg: String) {
            setStatus(msg)
        }

        @JavascriptInterface
        fun onSuccess(msg: String) {
            sending = false
            setStatus("✓ $msg")
            updateButtons()
            runOnUiThread {
                Toast.makeText(this@WhatsAppWebSenderActivity, msg, Toast.LENGTH_LONG).show()
            }
        }

        @JavascriptInterface
        fun onError(msg: String) {
            sending = false
            setStatus("Error: $msg")
            updateButtons()
            runOnUiThread {
                Toast.makeText(this@WhatsAppWebSenderActivity, "Error: $msg", Toast.LENGTH_LONG).show()
            }
        }
    }

    override fun onDestroy() {
        super.onDestroy()
        scope.cancel()
        try {
            webView.destroy()
        } catch (_: Exception) {
        }
    }

    /**
     * Port of `WA-audio-stickers/extension/src/wa.js` for Android WebView injection.
     */
    private val WA_ENGINE_JS = """
        (function() {
          if (window.__WAAS_ANDROID) return;
          const SOUND_PROPS = [
            "sound_stickers_consumption_enabled",
            "sound_stickers_creation_enabled",
            "sound_stickers_audio_playing_enabled"
          ];
          function hasLoader() {
            return typeof window.require === "function" && typeof window.__d === "function";
          }
          function ns(name) {
            if (typeof window.importNamespace === "function") {
              try { const m = window.importNamespace(name); if (m) return m; } catch (e) {}
            }
            return window.require(name);
          }
          function def(name) {
            const m = ns(name);
            return m && m.default !== undefined ? m.default : m;
          }
          async function load(name, timeoutMs = 15000) {
            try { return ns(name); } catch (e) {}
            if (typeof window.requireLazy !== "function") throw new Error("Módulo no disponible: " + name);
            await new Promise((resolve, reject) => {
              const t = setTimeout(() => reject(new Error("Tiempo agotado cargando " + name)), timeoutMs);
              window.requireLazy([name], () => { clearTimeout(t); resolve(); });
            });
            return ns(name);
          }
          let forced = false;
          function forceSoundStickers() {
            if (forced) return true;
            try {
              const AB = ns("WAWebABProps");
              const orig = AB.getABPropConfigValue;
              if (orig && !orig.__waas) {
                const patched = function(name) {
                  if (SOUND_PROPS.includes(name)) return true;
                  return orig.apply(this, arguments);
                };
                patched.__waas = true;
                AB.getABPropConfigValue = patched;
              }
            } catch (e) {}
            try {
              const G = ns("WAWebSoundStickerGating");
              if (G && (!G.isSoundStickerCreationEnabled() || !G.isSoundStickerConsumptionEnabled())) {
                G.isSoundStickerConsumptionEnabled = () => true;
                G.isSoundStickerCreationEnabled = () => true;
                G.isSoundStickerPlaybackEnabled = () => true;
              }
              forced = !!G && G.isSoundStickerCreationEnabled() === true;
            } catch (e) {}
            return forced;
          }
          function b64ToBytes(b64) {
            const bin = atob(b64);
            const arr = new Uint8Array(bin.length);
            for (let i = 0; i < bin.length; i++) arr[i] = bin.charCodeAt(i);
            return arr;
          }
          function toB64(v) {
            if (v == null || typeof v === "string") return v;
            const bytes = v instanceof ArrayBuffer ? new Uint8Array(v) : new Uint8Array(v.buffer || v);
            let s = "";
            for (let i = 0; i < bytes.length; i++) s += String.fromCharCode(bytes[i]);
            return btoa(s);
          }
          async function sha256b64(bytes) {
            const h = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes));
            let s = "";
            for (let i = 0; i < h.length; i++) s += String.fromCharCode(h[i]);
            return btoa(s);
          }
          const noopQpl = new Proxy({}, { get: () => () => undefined });

          async function getSelfChat() {
            const Me = ns("WAWebUserPrefsMeUser");
            const CC = ns("WAWebChatCollection").ChatCollection;
            const getters = ["getMaybeMePnUser", "getMeUserOrThrow", "getMaybeMeLidUser"];
            let firstWid = null;
            for (const g of getters) {
              try {
                const wid = Me[g] && Me[g]();
                if (!wid) continue;
                firstWid = firstWid || wid;
                const c = CC.get(wid) || CC.get(String(wid._serialized || wid));
                if (c) return c;
              } catch (e) {}
            }
            if (!firstWid) throw new Error("No se encontró tu usuario en WhatsApp Web.");
            const r = await ns("WAWebFindChatAction").findOrCreateLatestChat(firstWid, "forwardSelectedModals");
            return r && (r.chat || r);
          }

          async function uploadAudio(audioBytes, mime, seconds, chat) {
            const blob = new Blob([audioBytes], { type: mime });
            const MT = ns("WAWebMmsMediaTypes").MEDIA_TYPES;
            let uploadOrigin = 1;
            try { uploadOrigin = def("WAWebMediaGetUploadOriginForChat")(chat); } catch (e) {}
            const params = {
              blob, type: MT.AUDIO, signal: new AbortController().signal, uploadQpl: noopQpl,
              uploadOrigin, fileOrigin: undefined, userUploadAttemptCount: 0,
              forwardedFromWeb: false, isViewOnce: false, isHdPhoto: false
            };
            let res;
            try {
              const metrics = def("WAWebCreateMediaUploadMetrics")(params);
              res = await def("WAWebUploadManagerMainThread").encryptAndUpload(params, metrics);
            } catch (e) {
              res = await def("WAWebUploadManager").encryptAndUpload(params);
            }
            const filehash = await sha256b64(audioBytes);
            const stickerAudio = {
              deprecatedMms3Url: res.url || undefined,
              directPath: res.directPath,
              mediaKey: toB64(res.mediaKey),
              mediaKeyTimestamp: res.mediaKeyTimestamp,
              filehash,
              encFilehash: toB64(res.encFilehash),
              size: audioBytes.length,
              mimetype: mime,
              duration: seconds
            };
            try {
              const complete = ns("WAWebSoundStickerUtils").isCompleteStickerAudio(stickerAudio);
              if (complete !== true) throw new Error("Audio incompleto (" + complete + ")");
            } catch (e) {
              if (String(e.message || "").includes("Audio incompleto")) throw e;
            }
            return stickerAudio;
          }

          async function sendSticker(chat, webpBytes, side, stickerAudio) {
            const blob = new Blob([webpBytes], { type: "image/webp" });
            const Opaque = def("WAWebMediaOpaqueData");
            const MediaPrep = def("WAWebMediaPrep");
            const opaque = await Opaque.createFromData(blob, "image/webp");
            const data = {
              type: "sticker", mediaBlob: opaque, mimetype: "image/webp", size: blob.size,
              fullWidth: side || 512, fullHeight: side || 512, isAnimated: true, emojis: ["🔊"]
            };
            const prep = new MediaPrep("sticker", Promise.resolve(data));
            const res = await prep.sendToChat({ chat, options: { stickerAudio } });
            const OK = ns("WAWebSendMsgResultAction").SendMsgResult.OK;
            if (!res || res.messageSendResult !== OK) {
              throw new Error("WhatsApp rechazó el envío (" + (res && res.messageSendResult) + ")");
            }
            return res.msg;
          }

          async function waitForAck(msg, timeoutMs = 30000) {
            const ACK = ns("WAWebAck").ACK;
            const t0 = Date.now();
            while (Date.now() - t0 < timeoutMs) {
              const a = msg.ack;
              if (a >= ACK.SENT) return a;
              if (a < 0) throw new Error("Error de envío (ack=" + a + ")");
              await new Promise((r) => setTimeout(r, 300));
            }
            return msg.ack;
          }

          async function openForward(msg) {
            const React = ns("react");
            const MM = ns("WAWebModalManager");
            const FL = await load("WAWebForwardMessageFlowLoadable");
            const SU = ns("WAWebStateUtils");
            let model = msg;
            try {
              model = ns("WAWebMsgCollection").MsgCollection.get(msg.id) || msg;
            } catch (e) {}
            const close = MM.closeModalManager || (() => MM.ModalManager.close());
            MM.ModalManager.open(
              React.createElement(FL.ForwardMessageFlowLoadable, {
                msgs: [SU.unproxy(model)],
                onClose: close,
                onForward: () => {}
              }),
              { transition: "modal-flow" }
            );
          }

          window.__WAAS_ANDROID = {
            publish: async function(destino, abrirReenviar, seconds, side) {
              try {
                forceSoundStickers();
                AndroidWaBridge.onProgress("Buscando chat…");
                const chat = destino === "abierto"
                  ? (ns("WAWebChatCollection").ChatCollection.getActive() || null)
                  : await getSelfChat();
                if (!chat) {
                  throw new Error(destino === "abierto" ? "Abre primero un chat en WhatsApp Web." : "No se encontró tu chat propio.");
                }
                const webpBytes = b64ToBytes(AndroidWaBridge.getWebpBase64());
                const audioBytes = b64ToBytes(AndroidWaBridge.getAudioBase64());
                const audioMime = AndroidWaBridge.getAudioMime() || "audio/ogg; codecs=opus";

                AndroidWaBridge.onProgress("Subiendo audio (" + Math.round(audioBytes.length / 1000) + " KB)…");
                const stickerAudio = await uploadAudio(audioBytes, audioMime, seconds, chat);

                AndroidWaBridge.onProgress("Enviando sticker con sonido…");
                const msg = await sendSticker(chat, webpBytes, side, stickerAudio);

                if (abrirReenviar) {
                  AndroidWaBridge.onProgress("Esperando confirmación para reenviar…");
                  await waitForAck(msg);
                  await openForward(msg);
                  AndroidWaBridge.onSuccess("Enviado. Elegí a quién reenviarlo en WhatsApp Web.");
                } else {
                  AndroidWaBridge.onSuccess("¡Sticker con sonido enviado a WhatsApp!");
                }
              } catch (e) {
                AndroidWaBridge.onError(String((e && e.message) || e));
              }
            }
          };

          // Poll until WhatsApp Web finishes logging in and ChatCollection is ready
          (async function pollReady() {
            for (let i = 0; i < 600; i++) {
              try {
                if (hasLoader()) {
                  const CC = ns("WAWebChatCollection").ChatCollection;
                  const Me = ns("WAWebUserPrefsMeUser");
                  if (CC && Me && (Me.getMaybeMePnUser() || Me.getMaybeMeLidUser())) {
                    forceSoundStickers();
                    AndroidWaBridge.onWaReady();
                    return;
                  }
                }
              } catch (e) {}
              await new Promise((r) => setTimeout(r, 1000));
            }
          })();
        })();
    """.trimIndent()
}
