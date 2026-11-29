import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:permission_handler/permission_handler.dart';

class NotificationService {
  static final FlutterLocalNotificationsPlugin _plugin = FlutterLocalNotificationsPlugin();
  static const String channelId = 'vpn_service';
  static const String channelName = 'VPN Service';

  static Future<void> initialize() async {
    const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
    await _plugin.initialize(const InitializationSettings(android: androidInit));
    const channel = AndroidNotificationChannel(
      channelId, channelName,
      description: 'VPN status', importance: Importance.high,
    );
    await _plugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
        ?.createNotificationChannel(channel);
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: channelId,
        channelName: channelName,
        channelDescription: 'VPN Service',
        channelImportance: NotificationChannelImportance.HIGH,
        priority: NotificationPriority.HIGH,
        isSticky: true,
      ),
      iosNotificationOptions: const IOSNotificationOptions(),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.repeat(5000),
        autoRunOnBoot: false,
        allowWakeLock: true,
        allowWifiLock: true,
      ),
    );
  }

  static Future<bool> requestPermission() async {
    if (await Permission.notification.isGranted) return true;
    return (await Permission.notification.request()).isGranted;
  }

  static Future<void> showConnecting(String serverName) async {
    await FlutterForegroundTask.startService(
      notificationTitle: 'VPN Connecting...',
      notificationText: 'Connecting to $serverName | SSH + DNSTT',
      callback: startCallback,
    );
  }

  static Future<void> showConnected(String serverName) async {
    await FlutterForegroundTask.startService(
      notificationTitle: 'VPN Connected',
      notificationText: 'Connected to $serverName | SSH + DNSTT',
      notificationButtons: [const NotificationButton(id: 'DISCONNECT', text: 'DISCONNECT')],
      callback: startCallback,
    );
  }

  static Future<void> showConnectedSuccess(String serverName) async {
    await _plugin.show(1001, 'VPN Connected Successfully', 'Connected to $serverName',
      const NotificationDetails(android: AndroidNotificationDetails(
        channelId, channelName, importance: Importance.high, priority: Priority.high,
      )));
  }

  static Future<void> showError(String message) async {
    await _plugin.show(1002, 'VPN Error', message,
      const NotificationDetails(android: AndroidNotificationDetails(
        channelId, channelName, importance: Importance.high, priority: Priority.high,
      )));
  }

  static Future<void> showDisconnected() async {
    try {
      await FlutterForegroundTask.updateService(
        notificationTitle: 'VPN Disconnected',
        notificationText: 'Tap to Connect',
      );
    } catch (_) {}
  }

  static Future<void> stop() async {
    await FlutterForegroundTask.stopService();
  }
}

@pragma('vm:entry-point')
void startCallback() {
  FlutterForegroundTask.setTaskHandler(VpnTaskHandler());
}

class VpnTaskHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {}
  @override
  void onRepeatEvent(DateTime timestamp) {}
  @override
  Future<void> onDestroy(DateTime timestamp) async {}
  @override
  void onNotificationButtonPressed(String id) {
    if (id == 'DISCONNECT') {
      FlutterForegroundTask.sendDataToMain({'action': 'DISCONNECT'});
    }
  }
  @override
  void onNotificationPressed() {
    FlutterForegroundTask.launchApp('/');
  }
}
