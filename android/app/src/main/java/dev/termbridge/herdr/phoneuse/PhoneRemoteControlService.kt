package dev.termbridge.herdr.phoneuse

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.content.ContextCompat
import dev.termbridge.herdr.MainActivity
import dev.termbridge.herdr.R
import dev.termbridge.herdr.data.AppDiagnostics
import dev.termbridge.herdr.data.PairingStore
import dev.termbridge.herdr.network.PhoneReverseHostManager

/**
 * Lightweight ForegroundService that keeps the outbound encrypted Relay reverse
 * connection alive while operating other apps over 5G/Wi-Fi, and displays a
 * persistent transparent status notification with a one-tap Stop button.
 */
class PhoneRemoteControlService : Service() {
    companion object {
        private const val CHANNEL_ID = "termbridge_phone_use"
        private const val NOTIFICATION_ID = 4109
        private const val ACTION_STOP = "dev.termbridge.herdr.phoneuse.ACTION_STOP"

        fun sync(context: Context) {
            val appCtx = context.applicationContext
            val cfg = PairingStore(appCtx).loadStore().activeProfile
            val shouldRun = PhoneUseStore.isEnabled(appCtx) &&
                PhoneUseAccessibilityService.isRunning() &&
                cfg.isValid

            PhoneReverseHostManager.syncFromStore(appCtx)

            val intent = Intent(appCtx, PhoneRemoteControlService::class.java)
            if (shouldRun) {
                runCatching { ContextCompat.startForegroundService(appCtx, intent) }
                    .onFailure { AppDiagnostics.warn("PHONE_USE", "startForegroundService failed: ${it.message}") }
            } else {
                runCatching { appCtx.stopService(intent) }
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            PhoneUseStore.setEnabled(this, false)
            PhoneReverseHostManager.syncFromStore(this)
            AppDiagnostics.info("PHONE_USE", "stopped from notification")
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf()
            return START_NOT_STICKY
        }

        val cfg = PairingStore(this).loadStore().activeProfile
        if (!PhoneUseStore.isEnabled(this) || !PhoneUseAccessibilityService.isRunning() || !cfg.isValid) {
            stopSelf()
            return START_NOT_STICKY
        }

        val notification = buildNotification()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }

        PhoneReverseHostManager.syncFromStore(this)
        PhoneReverseHostManager.ensureConnectedNow()
        return START_STICKY
    }

    override fun onDestroy() {
        stopForeground(STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }

    private fun buildNotification(): Notification {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val nm = getSystemService(NotificationManager::class.java)
            val channel = NotificationChannel(
                CHANNEL_ID,
                "远程手机操控",
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = "保持 TermBridge 外网无障碍操控连接在线，可随时一键停止。"
            }
            nm?.createNotificationChannel(channel)
        }

        val openIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val stopIntent = PendingIntent.getService(
            this,
            1,
            Intent(this, PhoneRemoteControlService::class.java).setAction(ACTION_STOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        return builder
            .setSmallIcon(R.drawable.ic_launcher)
            .setContentTitle("TermBridge 远程操控已开启")
            .setContentText("支持外网无障碍 AX 树操作 · 点击「停止」立即断开")
            .setOngoing(true)
            .setContentIntent(openIntent)
            .addAction(
                Notification.Action.Builder(
                    null,
                    "停止远程操控",
                    stopIntent,
                ).build()
            )
            .build()
    }
}
