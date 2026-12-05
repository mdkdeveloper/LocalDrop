package dev.localdrop.localdrop

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat

/** What the ongoing notification shows (`notifs`: "Sending Holiday 2024 to …"). */
data class ServiceContent(
    val title: String,
    val text: String,
    /** 0–100, or `null` for no bar. */
    val progress: Int?,
    val canPause: Boolean,
) {
    companion object {
        fun from(m: Map<String, Any?>) = ServiceContent(
            title = m["title"] as? String ?: "LocalDrop",
            text = m["text"] as? String ?: "",
            progress = (m["progress"] as? Number)?.toInt(),
            canPause = m["canPause"] as? Boolean ?: false,
        )
    }
}

/**
 * Foreground service (type `dataSync`) while jobs are running or queued: keeps the
 * process, the Wi-Fi and the CPU awake so transfers go on with the screen off and queued
 * files go out when a device appears. Started and updated from Dart; it goes away when
 * nothing is left (docs/platforms.md#android).
 */
class TransferService : Service() {
    private var wifiLock: WifiManager.WifiLock? = null
    private var wakeLock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        channel(this)
        @Suppress("DEPRECATION") // Still keeps the radio out of power save on most phones.
        wifiLock = (applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager)
            .createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "LocalDrop:transfers")
            .apply { setReferenceCounted(false); acquire() }
        wakeLock = (getSystemService(Context.POWER_SERVICE) as PowerManager)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "LocalDrop:transfers")
            .apply { setReferenceCounted(false); acquire(WAKE_LIMIT_MS) }
        running = true
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_PAUSE) {
            AndroidBridge.send("pauseAll")
        }
        val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
        } else {
            0
        }
        ServiceCompat.startForeground(this, NOTIFICATION_ID, notification(this, current), type)
        // Not restarted by the system: the app starts it again when there is work.
        return START_NOT_STICKY
    }

    /** Android 15 limits `dataSync` to 6 hours a day; transfers then wait for the app. */
    override fun onTimeout(startId: Int, fgsType: Int) {
        Log.w(TAG, "dataSync time limit reached; stopping")
        stopSelf()
    }

    override fun onDestroy() {
        running = false
        wifiLock?.takeIf { it.isHeld }?.release()
        wakeLock?.takeIf { it.isHeld }?.release()
        super.onDestroy()
    }

    companion object {
        private const val TAG = "LocalDrop"
        private const val CHANNEL_ID = "transfers"
        private const val NOTIFICATION_ID = 0x1D
        private const val ACTION_PAUSE = "dev.localdrop.PAUSE"
        private const val WAKE_LIMIT_MS = 6 * 60 * 60 * 1000L

        @Volatile private var running = false
        @Volatile private var current = ServiceContent("LocalDrop", "", null, false)

        /** Starts the service or updates its notification. `false` if Android refused to start it. */
        fun update(context: Context, content: ServiceContent): Boolean {
            current = content
            if (running) {
                val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                nm.notify(NOTIFICATION_ID, notification(context, content))
                return true
            }
            return try {
                ContextCompat.startForegroundService(context, Intent(context, TransferService::class.java))
                true
            } catch (e: IllegalStateException) {
                // ForegroundServiceStartNotAllowedException: the app is in the background
                // and not exempt from battery optimisation.
                Log.w(TAG, "can't start the transfer service now: $e")
                false
            } catch (e: SecurityException) {
                Log.w(TAG, "can't start the transfer service: $e")
                false
            }
        }

        fun stop(context: Context) {
            if (running) context.stopService(Intent(context, TransferService::class.java))
        }

        private fun channel(context: Context) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "Transfers", NotificationManager.IMPORTANCE_LOW).apply {
                    description = "Shown while files are being sent or received"
                    setShowBadge(false)
                },
            )
        }

        private fun notification(context: Context, c: ServiceContent) =
            NotificationCompat.Builder(context, CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_notification)
                .setContentTitle(c.title)
                .setContentText(c.text)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setSilent(true)
                .setCategory(NotificationCompat.CATEGORY_PROGRESS)
                .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
                .setContentIntent(openApp(context))
                .apply {
                    c.progress?.let { setProgress(100, it.coerceIn(0, 100), false) }
                    if (c.canPause) {
                        addAction(
                            0,
                            "Pause",
                            PendingIntent.getService(
                                context,
                                1,
                                Intent(context, TransferService::class.java).setAction(ACTION_PAUSE),
                                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
                            ),
                        )
                    }
                    addAction(0, "Open", openApp(context))
                }
                .build()

        private fun openApp(context: Context): PendingIntent = PendingIntent.getActivity(
            context,
            0,
            Intent(context, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
    }
}
