package com.oquno.respeaker_clip_transcriber

import android.content.Intent
import com.oquno.respeaker_clip_transcriber.export.BatteryAlertChannel
import com.oquno.respeaker_clip_transcriber.export.ExportChannel
import com.oquno.respeaker_clip_transcriber.export.GoogleDriveAuthChannel
import com.oquno.respeaker_clip_transcriber.localtranscriber.LocalTranscriberChannel
import com.oquno.respeaker_clip_transcriber.localtranscriber.TinyAsrChannel
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    private var localTranscriberChannel: LocalTranscriberChannel? = null
    private var tinyAsrChannel: TinyAsrChannel? = null
    private var exportChannel: ExportChannel? = null
    private var googleDriveAuthChannel: GoogleDriveAuthChannel? = null
    private var batteryAlertChannel: BatteryAlertChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        localTranscriberChannel?.dispose()
        localTranscriberChannel = LocalTranscriberChannel(
            context = applicationContext,
            messenger = flutterEngine.dartExecutor.binaryMessenger
        )
        tinyAsrChannel?.dispose()
        tinyAsrChannel = TinyAsrChannel(
            context = applicationContext,
            messenger = flutterEngine.dartExecutor.binaryMessenger
        )
        exportChannel?.dispose()
        exportChannel = ExportChannel(
            activity = this,
            messenger = flutterEngine.dartExecutor.binaryMessenger
        )
        googleDriveAuthChannel?.dispose()
        googleDriveAuthChannel = GoogleDriveAuthChannel(
            activity = this,
            messenger = flutterEngine.dartExecutor.binaryMessenger
        )
        batteryAlertChannel?.dispose()
        batteryAlertChannel = BatteryAlertChannel(
            context = applicationContext,
            messenger = flutterEngine.dartExecutor.binaryMessenger
        )
    }

    @Deprecated("Platform Activity result API")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (exportChannel?.onActivityResult(requestCode, resultCode, data) == true) {
            return
        }
        if (googleDriveAuthChannel?.onActivityResult(requestCode, resultCode, data) == true) {
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onDestroy() {
        localTranscriberChannel?.dispose()
        localTranscriberChannel = null
        tinyAsrChannel?.dispose()
        tinyAsrChannel = null
        exportChannel?.dispose()
        exportChannel = null
        googleDriveAuthChannel?.dispose()
        googleDriveAuthChannel = null
        batteryAlertChannel?.dispose()
        batteryAlertChannel = null
        super.onDestroy()
    }
}
