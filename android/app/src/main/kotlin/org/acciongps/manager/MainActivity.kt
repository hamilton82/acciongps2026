package org.acciongps.manager

import android.app.NotificationChannel
import android.app.NotificationManager
import android.os.Build
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterFragmentActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Canal de notificaciones por defecto de FCM (lo declara el
        // AndroidManifest como default_notification_channel_id). Se crea
        // aqui en nativo para no depender de plugins de terceros.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "acciongps/notifications")
            .setMethodCallHandler { call, result ->
                if (call.method == "createHighImportanceChannel") {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        val channel = NotificationChannel(
                            "high_importance_channel",
                            "Notificaciones importantes",
                            NotificationManager.IMPORTANCE_HIGH
                        )
                        channel.description = "Notificaciones de Accion GPS"
                        getSystemService(NotificationManager::class.java)
                            .createNotificationChannel(channel)
                    }
                    result.success(true)
                } else {
                    result.notImplemented()
                }
            }
    }
}
