package com.homer.livetranslator2

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.WindowManager
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.atomic.AtomicBoolean

class MainActivity : FlutterActivity() {
    companion object {
        private const val FG_CHANNEL = "com.homer.livetranslator2/foreground"
        private const val REQ_POST_NOTIFICATIONS = 1002
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val audioManager by lazy { getSystemService(Context.AUDIO_SERVICE) as AudioManager }
    private var fgChannel: MethodChannel? = null
    private val audioDeviceCallback = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>) = emitAudioRoute()
        override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>) = emitAudioRoute()
    }

    private fun hasExternalHeadset(): Boolean {
        val active = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val media = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build()
            try { audioManager.getAudioDevicesForAttributes(media) } catch (_: RuntimeException) { emptyList() }
        } else emptyList()
        val outputs = active.ifEmpty { audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS).toList() }
        return outputs.any { device ->
            if (!device.isSink) return@any false
            when (device.type) {
                AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
                AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
                AudioDeviceInfo.TYPE_WIRED_HEADSET,
                AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
                AudioDeviceInfo.TYPE_USB_HEADSET,
                AudioDeviceInfo.TYPE_USB_DEVICE,
                AudioDeviceInfo.TYPE_HEARING_AID -> true
                else -> Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                    device.type == AudioDeviceInfo.TYPE_BLE_HEADSET
            }
        }
    }

    private fun emitAudioRoute() {
        try {
            fgChannel?.invokeMethod("audioRoute", hasExternalHeadset())
        } catch (_: Exception) {}
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, FG_CHANNEL)
            .also { fgChannel = it }
            .setMethodCallHandler { call, result ->
                val owner = call.argument<Number>("owner")?.toLong() ?: 0L
                when (call.method) {
                    "hasHeadset" -> result.success(hasExternalHeadset())
                    "start" -> {
                        LiveTranslator2ForegroundService.activeOwner = owner
                        val title = call.argument<String>("title") ?: "Live Translator 2 active"
                        val text = call.argument<String>("text") ?: "Listening for speech"
                        // Clear a Bluetooth SCO / communication mode left by another app, so the
                        // earbuds stay in A2DP stereo and the ear split works.
                        releaseAudioCommunicationMode()
                        emitAudioRoute()
                        // Android 13+: ask for POST_NOTIFICATIONS so the foreground notice shows.
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            val granted = ContextCompat.checkSelfPermission(
                                this,
                                Manifest.permission.POST_NOTIFICATIONS
                            ) == PackageManager.PERMISSION_GRANTED
                            if (!granted) {
                                ActivityCompat.requestPermissions(
                                    this,
                                    arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                                    REQ_POST_NOTIFICATIONS
                                )
                            }
                        }
                        runOnUiThread {
                            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        }

                        // Answer with the real startForeground() outcome, not before it happened.
                        val replied = AtomicBoolean(false)
                        fun finish(ok: Boolean) {
                            if (replied.compareAndSet(false, true)) {
                                val current = LiveTranslator2ForegroundService.activeOwner == owner
                                if (current) LiveTranslator2ForegroundService.onStartOutcome = null
                                runOnUiThread { result.success(current && ok) }
                            }
                        }

                        LiveTranslator2ForegroundService.isForegroundRunning = false
                        LiveTranslator2ForegroundService.onStartOutcome = { ok, _ ->
                            finish(ok)
                        }

                        val intent = Intent(this, LiveTranslator2ForegroundService::class.java).apply {
                            action = LiveTranslator2ForegroundService.ACTION_START
                            putExtra(LiveTranslator2ForegroundService.EXTRA_OWNER, owner)
                            putExtra(LiveTranslator2ForegroundService.EXTRA_TITLE, title)
                            putExtra(LiveTranslator2ForegroundService.EXTRA_TEXT, text)
                        }
                        try {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                                startForegroundService(intent)
                            } else {
                                startService(intent)
                            }
                            mainHandler.postDelayed({
                                finish(LiveTranslator2ForegroundService.isForegroundRunning)
                            }, 1500L)
                        } catch (_: Exception) {
                            finish(false)
                        }
                    }
                    "stop" -> {
                        if (owner < LiveTranslator2ForegroundService.activeOwner) {
                            result.success(true)
                            return@setMethodCallHandler
                        }
                        // The current capture may have failed permission before sending its own start.
                        LiveTranslator2ForegroundService.activeOwner = owner
                        LiveTranslator2ForegroundService.onStartOutcome = null
                        runOnUiThread {
                            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        }
                        releaseAudioCommunicationMode()
                        try {
                            val intent = Intent(this, LiveTranslator2ForegroundService::class.java).apply {
                                action = LiveTranslator2ForegroundService.ACTION_STOP
                                putExtra(LiveTranslator2ForegroundService.EXTRA_OWNER, owner)
                            }
                            startService(intent)
                        } catch (_: Exception) {}
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
        audioManager.registerAudioDeviceCallback(audioDeviceCallback, mainHandler)
    }

    // Clears a lingering Bluetooth SCO / communication route so earbuds return to A2DP stereo.
    private fun releaseAudioCommunicationMode() {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                audioManager.clearCommunicationDevice()
            }
            @Suppress("DEPRECATION")
            audioManager.stopBluetoothSco()
            @Suppress("DEPRECATION")
            audioManager.isBluetoothScoOn = false
            audioManager.mode = AudioManager.MODE_NORMAL
        } catch (_: Exception) {}
    }

    override fun onDestroy() {
        audioManager.unregisterAudioDeviceCallback(audioDeviceCallback)
        fgChannel?.setMethodCallHandler(null)
        fgChannel = null
        LiveTranslator2ForegroundService.onStartOutcome = null
        releaseAudioCommunicationMode()
        try {
            stopService(Intent(this, LiveTranslator2ForegroundService::class.java))
        } catch (_: Exception) {}
        super.onDestroy()
    }
}
