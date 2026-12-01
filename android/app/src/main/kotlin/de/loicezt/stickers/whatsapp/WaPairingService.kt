package de.loicezt.stickers.whatsapp

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder

/**
 * Short-lived foreground service that keeps the app process and `whatsmeow` WebSocket
 * alive while the user switches to WhatsApp on the same device to enter the 8-digit pairing code.
 */
class WaPairingService : Service() {

    companion object {
        private const val CHANNEL_ID = "wa_pairing_channel"
        private const val NOTIFICATION_ID = 49201
        private const val EXTRA_CODE = "pairing_code"

        fun start(context: Context, pairingCode: String? = null) {
            val intent = Intent(context, WaPairingService::class.java).apply {
                if (!pairingCode.isNullOrBlank()) putExtra(EXTRA_CODE, pairingCode)
            }
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
            } catch (_: Exception) {
            }
        }

        fun stop(context: Context) {
            try {
                context.stopService(Intent(context, WaPairingService::class.java))
            } catch (_: Exception) {
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        ensureChannel()
        val code = intent?.getStringExtra(EXTRA_CODE)
        val body = if (!code.isNullOrBlank()) {
            "Código: $code — Abrí WhatsApp → Dispositivos vinculados → Vincular con número"
        } else {
            "Manteniendo conexión mientras vinculás WhatsApp…"
        }

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        val notification = builder
            .setContentTitle("Vinculando WhatsApp")
            .setContentText(body)
            .setSmallIcon(android.R.drawable.stat_sys_data_bluetooth)
            .setOngoing(true)
            .build()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SHORT_SERVICE)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
        return START_NOT_STICKY
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        stopSelf()
    }

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val nm = getSystemService(NotificationManager::class.java)
            if (nm?.getNotificationChannel(CHANNEL_ID) == null) {
                val ch = NotificationChannel(
                    CHANNEL_ID,
                    "Vinculación de WhatsApp",
                    NotificationManager.IMPORTANCE_LOW
                )
                nm?.createNotificationChannel(ch)
            }
        }
    }
}
