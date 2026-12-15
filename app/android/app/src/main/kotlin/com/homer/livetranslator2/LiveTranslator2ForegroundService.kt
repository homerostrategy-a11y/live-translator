package com.homer.livetranslator2

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager

// Adapted from Live Translator 1 (LiveTranslatorForegroundService.kt): a microphone-type
// foreground service plus a partial wake lock, so capture continues with the screen off.
class LiveTranslator2ForegroundService : Service() {
    companion object {
        const val CHANNEL_ID = "live_translator_2_session"
        const val NOTIF_ID = 2042
        const val ACTION_START = "com.homer.livetranslator2.START_FG"
        const val ACTION_STOP = "com.homer.livetranslator2.STOP_FG"
        const val EXTRA_TITLE = "title"
        const val EXTRA_TEXT = "text"
        const val EXTRA_OWNER = "owner"
        var activeOwner = 0L

        // The real startForeground() outcome is reported back to MainActivity.
        @Volatile
        var isForegroundRunning: Boolean = false

        @Volatile
        var lastStartError: String? = null

        @Volatile
        var onStartOutcome: ((Boolean, String?) -> Unit)? = null
    }

    private var wakeLock: PowerManager.WakeLock? = null
    private val handler = Handler(Looper.getMainLooper())
    private val renewWakeLock = Runnable { if (isForegroundRunning) acquireWakeLock() }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent == null) return START_NOT_STICKY
        val owner = intent.getLongExtra(EXTRA_OWNER, 0L)
        if (intent.action == ACTION_STOP) {
            if (owner == activeOwner) stopCleanly()
            return START_NOT_STICKY
        }
        if (intent.action != ACTION_START) return START_NOT_STICKY
        if (owner != activeOwner) {
            // Even a superseded start has Android's foreground deadline.
            if (!isForegroundRunning) {
                try {
                    promoteToForeground(intent)
                } catch (_: Exception) {
                    // The current owner's start reports its own result.
                }
            }
            if (activeOwner == 0L) stopCleanly()
            return START_NOT_STICKY
        }

        try {
            promoteToForeground(intent)
            isForegroundRunning = true
            lastStartError = null
            onStartOutcome?.invoke(true, null)
        } catch (e: Exception) {
            isForegroundRunning = false
            lastStartError = e.message ?: e.javaClass.simpleName
            onStartOutcome?.invoke(false, lastStartError)
            stopSelf()
            return START_NOT_STICKY
        }

        acquireWakeLock()
        return START_NOT_STICKY
    }

    private fun promoteToForeground(intent: Intent) {
        val title = intent.getStringExtra(EXTRA_TITLE) ?: "Live Translator 2 active"
        val text = intent.getStringExtra(EXTRA_TEXT) ?: "Listening for EN ↔ ZH speech"
        ensureChannel()
        val notification = buildNotification(title, text)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(NOTIF_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
        } else {
            startForeground(NOTIF_ID, notification)
        }
    }

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val mgr = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (mgr.getNotificationChannel(CHANNEL_ID) == null) {
                val ch = NotificationChannel(
                    CHANNEL_ID,
                    "Live Translator 2 Session",
                    NotificationManager.IMPORTANCE_LOW
                )
                ch.description = "Keeps microphone capture active while translating"
                mgr.createNotificationChannel(ch)
            }
        }
    }

    private fun buildNotification(title: String, text: String): Notification {
        val launchIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val piFlags = PendingIntent.FLAG_UPDATE_CURRENT or
            (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0)
        val pendingIntent = PendingIntent.getActivity(this, 0, launchIntent, piFlags)

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        return builder
            .setContentTitle(title)
            .setContentText(text)
            .setSmallIcon(android.R.drawable.ic_btn_speak_now)
            .setContentIntent(pendingIntent)
            .setOngoing(true)
            .build()
    }

    private fun acquireWakeLock() {
        handler.removeCallbacks(renewWakeLock)
        try {
            val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
            val lock = wakeLock ?: pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "live_translator_2:session")
                .apply { setReferenceCounted(false) }
            wakeLock = lock
            lock.acquire(4L * 60L * 60L * 1000L)
        } catch (_: Exception) {}
        if (isForegroundRunning) handler.postDelayed(renewWakeLock, 3L * 60L * 60L * 1000L)
    }

    private fun releaseWakeLock() {
        handler.removeCallbacks(renewWakeLock)
        try {
            if (wakeLock?.isHeld == true) {
                wakeLock?.release()
            }
        } catch (_: Exception) {}
        wakeLock = null
    }

    private fun stopCleanly() {
        isForegroundRunning = false
        releaseWakeLock()
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                stopForeground(STOP_FOREGROUND_REMOVE)
            } else {
                @Suppress("DEPRECATION")
                stopForeground(true)
            }
        } catch (_: Exception) {}
        stopSelf()
    }

    override fun onDestroy() {
        isForegroundRunning = false
        releaseWakeLock()
        super.onDestroy()
    }
}
