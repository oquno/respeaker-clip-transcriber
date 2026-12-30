# Keep app entry points, providers, and MethodChannel bridges.
-keep class com.oquno.respeaker_clip_transcriber.** { *; }

# Keep plugin entry points invoked via reflection/manifest; library AARs ship their own consumer rules.
-keep class com.pravera.flutter_foreground_task.service.** { *; }
-keep class com.pravera.flutter_foreground_task.models.** { *; }
-keep class com.it_nomads.fluttersecurestorage.** { *; }

# Ignore missing optional references from unused transitive SDK features (OTA/WiFi).
-dontwarn no.nordicsemi.**
-dontwarn io.runtime.mcumgr.**
-dontwarn com.alternadom.wifiiot.**
