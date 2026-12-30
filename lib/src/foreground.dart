import 'package:flutter_foreground_task/flutter_foreground_task.dart';

/// Keep the BLE link alive in the background via a foreground service.
/// The actual work runs in the main isolate; this just holds the service
/// notification so Android does not kill the app.
Future<void> initForegroundService() async {
  FlutterForegroundTask.init(
    androidNotificationOptions: AndroidNotificationOptions(
      channelId: 'respeaker_clip_transcriber',
      channelName: 'reSpeaker Clip Transcriber',
      channelDescription: 'reSpeaker Clip との接続を維持します',
      channelImportance: NotificationChannelImportance.LOW,
      priority: NotificationPriority.LOW,
    ),
    iosNotificationOptions: const IOSNotificationOptions(),
    foregroundTaskOptions: ForegroundTaskOptions(
      eventAction: ForegroundTaskEventAction.nothing(),
      autoRunOnBoot: false,
      allowWakeLock: true,
    ),
  );
}

Future<void> startForegroundService() async {
  if (await FlutterForegroundTask.isRunningService) return;
  await FlutterForegroundTask.startService(
    serviceId: 256,
    notificationTitle: 'reSpeaker Clip Transcriber',
    notificationText: 'Clipのボタン録音を待っています',
    callback: _startCallback,
  );
}

Future<void> updateForegroundNotification(String text) async {
  try {
    if (!await FlutterForegroundTask.isRunningService) return;
    await FlutterForegroundTask.updateService(
      notificationTitle: 'reSpeaker Clip Transcriber',
      notificationText: text,
    );
  } catch (_) {}
}

@pragma('vm:entry-point')
void _startCallback() {
  FlutterForegroundTask.setTaskHandler(_NoopTaskHandler());
}

class _NoopTaskHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {}

  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onDestroy(DateTime timestamp) async {}
}
