package com.oquno.respeaker_clip_transcriber.export

import android.app.Activity
import android.content.Intent
import android.content.IntentSender
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import com.google.android.gms.auth.GoogleAuthUtil
import com.google.android.gms.auth.api.identity.AuthorizationRequest
import com.google.android.gms.auth.api.identity.Identity
import com.google.android.gms.common.api.ApiException
import com.google.android.gms.common.api.CommonStatusCodes
import com.google.android.gms.common.api.Scope
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.security.MessageDigest

/**
 * Native Google Play Services AuthorizationClient bridge for 1-tap Google Drive
 * authorization (`drive.file` scope). No OAuth client ID or secret needs to be
 * embedded in source code — Google Play Services verifies packageName + APK SHA-1.
 */
class GoogleDriveAuthChannel(
    private val activity: Activity,
    messenger: BinaryMessenger
) : MethodChannel.MethodCallHandler {

    private val channel = MethodChannel(messenger, CHANNEL_NAME)
    private val mainHandler = Handler(Looper.getMainLooper())
    private var pendingAuthResult: MethodChannel.Result? = null
    private var disposed = false

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "authorize" -> {
                val interactive = call.argument<Boolean>("interactive") ?: false
                handleAuthorize(interactive = interactive, result = result)
            }
            "clearToken" -> {
                val token = call.argument<String>("token")?.trim().orEmpty()
                handleClearToken(token = token, result = result)
            }
            else -> result.notImplemented()
        }
    }

    @Suppress("DEPRECATION")
    private fun handleAuthorize(interactive: Boolean, result: MethodChannel.Result) {
        if (pendingAuthResult != null) {
            result.error("BUSY", "Googleログイン処理が進行中です", null)
            return
        }
        val request = AuthorizationRequest.builder()
            .setRequestedScopes(listOf(Scope(DRIVE_FILE_SCOPE)))
            .build()

        Identity.getAuthorizationClient(activity)
            .authorize(request)
            .addOnSuccessListener { authResult ->
                if (disposed) return@addOnSuccessListener
                if (authResult.hasResolution()) {
                    if (!interactive) {
                        result.error(
                            "AUTH_REQUIRED",
                            "Google Driveの再ログインが必要です。設定画面から「Googleでログイン」を押してください。",
                            null
                        )
                        return@addOnSuccessListener
                    }
                    val pendingIntent = authResult.pendingIntent
                    if (pendingIntent == null) {
                        result.error("AUTH_FAILED", "Google認証画面の起動情報を取得できませんでした", null)
                        return@addOnSuccessListener
                    }
                    try {
                        pendingAuthResult = result
                        activity.startIntentSenderForResult(
                            pendingIntent.intentSender,
                            REQ_GOOGLE_DRIVE_AUTH,
                            null,
                            0,
                            0,
                            0,
                            null
                        )
                    } catch (e: IntentSender.SendIntentException) {
                        pendingAuthResult = null
                        result.error(
                            "AUTH_FAILED",
                            "Googleログイン画面を開けませんでした: ${e.message}",
                            null
                        )
                    }
                } else {
                    val token = authResult.accessToken
                    if (token.isNullOrBlank()) {
                        result.error("AUTH_FAILED", "アクセストークンを取得できませんでした", null)
                    } else {
                        result.success(token)
                    }
                }
            }
            .addOnFailureListener { e ->
                if (disposed) return@addOnFailureListener
                val msg = formatApiError("Google認証エラー", e)
                result.error("AUTH_FAILED", msg, null)
            }
    }

    private fun handleClearToken(token: String, result: MethodChannel.Result) {
        if (token.isEmpty()) {
            result.success(null)
            return
        }
        val appContext = activity.applicationContext
        Thread({
            runCatching { GoogleAuthUtil.clearToken(appContext, token) }
            mainHandler.post {
                if (!disposed) result.success(null)
            }
        }, "clear-google-token").start()
    }

    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQ_GOOGLE_DRIVE_AUTH) return false
        val pending = pendingAuthResult ?: return false
        pendingAuthResult = null

        if (data != null) {
            try {
                val authResult =
                    Identity.getAuthorizationClient(activity).getAuthorizationResultFromIntent(data)
                val token = authResult.accessToken
                if (resultCode == Activity.RESULT_OK && !token.isNullOrBlank()) {
                    pending.success(token)
                    return true
                }
                val diag = buildResultDiagnostics(resultCode, data, extraDetail = "accessTokenEmpty=${token.isNullOrBlank()}")
                pending.error("AUTH_FAILED", "Google認証が完了しませんでした ($diag)", null)
                return true
            } catch (e: ApiException) {
                val diag = buildResultDiagnostics(resultCode, data)
                pending.error("AUTH_FAILED", "${formatApiError("Google認証エラー", e)} ($diag)", null)
                return true
            } catch (e: Exception) {
                val diag = buildResultDiagnostics(resultCode, data)
                pending.error("AUTH_FAILED", "Google認証結果の取得に失敗: ${e.message} ($diag)", null)
                return true
            }
        }

        val diag = buildResultDiagnostics(resultCode, null)
        pending.error(
            "CANCELLED",
            "Googleログインがキャンセルまたは拒否されました ($diag)",
            null
        )
        return true
    }

    private fun formatApiError(prefix: String, e: Throwable): String {
        if (e is ApiException) {
            val code = e.statusCode
            val name = CommonStatusCodes.getStatusCodeString(code)
            val detail = e.statusMessage?.takeIf { it.isNotBlank() } ?: e.message.orEmpty()
            return "$prefix [code=$code $name]: $detail"
        }
        return "$prefix: ${e.message}"
    }

    @Suppress("DEPRECATION")
    private fun buildResultDiagnostics(
        resultCode: Int,
        data: Intent?,
        extraDetail: String? = null
    ): String {
        val rcLabel = when (resultCode) {
            Activity.RESULT_OK -> "RESULT_OK(-1)"
            Activity.RESULT_CANCELED -> "RESULT_CANCELED(0)"
            else -> "resultCode=$resultCode"
        }
        val parts = mutableListOf(rcLabel, "pkg=${activity.packageName}")
        runtimeSigningSha1()?.let { parts.add("sha1=$it") }
        if (data == null) {
            parts.add("data=null")
        } else {
            val bundle = data.extras
            if (bundle == null || bundle.isEmpty) {
                parts.add("extras=empty")
            } else {
                val summary = bundle.keySet().joinToString(",") { key ->
                    val raw = runCatching { bundle.get(key) }.getOrNull()
                    val safeVal = if (key.contains("token", ignoreCase = true)) "<redacted>" else raw.toString()
                    "$key=$safeVal"
                }
                parts.add("extras={$summary}")
            }
        }
        if (!extraDetail.isNullOrBlank()) parts.add(extraDetail)
        return parts.joinToString("; ")
    }

    @Suppress("DEPRECATION")
    private fun runtimeSigningSha1(): String? {
        return runCatching {
            val pm = activity.packageManager
            val certBytes = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                val info = pm.getPackageInfo(activity.packageName, PackageManager.GET_SIGNING_CERTIFICATES)
                info.signingInfo?.apkContentsSigners?.firstOrNull()?.toByteArray()
            } else {
                val info = pm.getPackageInfo(activity.packageName, PackageManager.GET_SIGNATURES)
                info.signatures?.firstOrNull()?.toByteArray()
            } ?: return null
            val digest = MessageDigest.getInstance("SHA-1").digest(certBytes)
            digest.joinToString(":") { b -> "%02X".format(b.toInt() and 0xff) }
        }.getOrNull()
    }

    fun dispose() {
        disposed = true
        pendingAuthResult?.error("CANCELLED", "Activity終了", null)
        pendingAuthResult = null
        mainHandler.removeCallbacksAndMessages(null)
        channel.setMethodCallHandler(null)
    }

    companion object {
        const val CHANNEL_NAME = "com.oquno.respeaker_clip_transcriber/google_drive_auth"
        const val DRIVE_FILE_SCOPE = "https://www.googleapis.com/auth/drive.file"
        private const val REQ_GOOGLE_DRIVE_AUTH = 4103
    }
}
