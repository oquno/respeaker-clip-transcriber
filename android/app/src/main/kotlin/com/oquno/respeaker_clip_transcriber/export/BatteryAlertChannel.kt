package com.oquno.respeaker_clip_transcriber.export

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import com.oquno.respeaker_clip_transcriber.MainActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Lightweight native Android notification channel for Clip battery alerts.
 * Avoids adding heavy Flutter notification plugins while providing reliable
 * high-importance alerts that open the app on tap.
 */
class BatteryAlertChannel(
    private val context: Context,
    messenger: BinaryMessenger
) : MethodChannel.MethodCallHandler {

    private val channel = MethodChannel(messenger, CHANNEL_NAME)
    private var disposed = false

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "showAlert" -> handleShowAlert(call, result)
            "cancelAlerts" -> handleCancelAlerts(result)
            else -> result.notImplemented()
        }
    }

    private fun handleShowAlert(call: MethodCall, result: MethodChannel.Result) {
        val id = call.argument<Int>("id") ?: DEFAULT_NOTIFICATION_ID
        val title = call.argument<String>("title").orEmpty().ifBlank { "Clip バッテリー通知" }
        val body = call.argument<String>("body").orEmpty()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val granted = context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
                PackageManager.PERMISSION_GRANTED
            if (!granted) {
                result.success(false)
                return
            }
        }

        try {
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            if (nm == null) {
                result.success(false)
                return
            }
            ensureChannel(nm)

            val launchIntent = Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
            val pendingFlags = PendingIntent.FLAG_UPDATE_CURRENT or
                (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0)
            val pendingIntent = PendingIntent.getActivity(context, id, launchIntent, pendingFlags)

            @Suppress("DEPRECATION")
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(context, NOTIF_CHANNEL_ID)
            } else {
                Notification.Builder(context)
                    .setPriority(Notification.PRIORITY_HIGH)
                    .setDefaults(Notification.DEFAULT_ALL)
            }

            val iconRes = context.applicationInfo.icon.takeIf { it != 0 }
                ?: android.R.drawable.ic_dialog_alert

            val notification = builder
                .setSmallIcon(iconRes)
                .setContentTitle(title)
                .setContentText(body)
                .setStyle(Notification.BigTextStyle().bigText(body))
                .setContentIntent(pendingIntent)
                .setAutoCancel(true)
                .setCategory(Notification.CATEGORY_ALARM)
                .build()

            nm.notify(id, notification)
            result.success(true)
        } catch (e: SecurityException) {
            result.success(false)
        } catch (e: Exception) {
            result.error("ALERT_FAILED", "バッテリー通知の送信に失敗しました: ${e.message}", null)
        }
    }

    private fun handleCancelAlerts(result: MethodChannel.Result) {
        try {
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            if (nm != null) {
                for (id in ALERT_NOTIFICATION_IDS) {
                    nm.cancel(id)
                }
            }
            result.success(true)
        } catch (e: Exception) {
            result.success(false)
        }
    }

    private fun ensureChannel(nm: NotificationManager) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        if (nm.getNotificationChannel(NOTIF_CHANNEL_ID) != null) return
        val ch = NotificationChannel(
            NOTIF_CHANNEL_ID,
            "Clip バッテリーアラート",
            NotificationManager.IMPORTANCE_HIGH
        ).apply {
            description = "reSpeaker Clip のバッテリー残量低下・電池切れ予想を通知します"
            enableVibration(true)
        }
        nm.createNotificationChannel(ch)
    }

    fun dispose() {
        if (disposed) return
        disposed = true
        channel.setMethodCallHandler(null)
    }

    companion object {
        const val CHANNEL_NAME = "com.oquno.respeaker_clip_transcriber/battery_alert"
        const val NOTIF_CHANNEL_ID = "clip_battery_alert"
        private const val DEFAULT_NOTIFICATION_ID = 2001
        private val ALERT_NOTIFICATION_IDS = intArrayOf(2001, 2002, 2003)
    }
}
