import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:permission_handler/permission_handler.dart';

/// Lightweight notifications (no foreground_task API version coupling).
class NotificationService {
  static final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  static const String channelId = 'vpn_service';
  static const String channelName = 'VPN Service';
  static const int _id = 1;
  static const String updateChannelId = 'etuza_app_updates';

  static Future<void> initialize() async {
    const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
    await _plugin.initialize(
      const InitializationSettings(android: androidInit),
    );
    const channel = AndroidNotificationChannel(
      channelId,
      channelName,
      description: 'VPN status',
      importance: Importance.high,
    );
    await _plugin
        .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>()
        ?.createNotificationChannel(channel);
    const updateChannel = AndroidNotificationChannel(
      updateChannelId,
      'ETUZA app updates',
      description: 'New ETUZA TUNNEL PLUS versions',
      importance: Importance.high,
    );
    await _plugin
        .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>()
        ?.createNotificationChannel(updateChannel);
  }

  static Future<bool> requestPermission() async {
    if (await Permission.notification.isGranted) return true;
    return (await Permission.notification.request()).isGranted;
  }

  static Future<void> _show(String title, String body, {bool ongoing = false}) async {
    await _plugin.show(
      _id,
      title,
      body,
      NotificationDetails(
        android: AndroidNotificationDetails(
          channelId,
          channelName,
          importance: Importance.high,
          priority: Priority.high,
          ongoing: ongoing,
          autoCancel: !ongoing,
        ),
      ),
    );
  }

  static Future<void> showUpdateAvailable(String version) async {
    await _plugin.show(
      2001,
      'ETUZA TUNNEL PLUS update available',
      'Version $version is downloading automatically in the background.',
      const NotificationDetails(
        android: AndroidNotificationDetails(
          updateChannelId,
          'ETUZA app updates',
          importance: Importance.high,
          priority: Priority.high,
          autoCancel: true,
        ),
      ),
    );
  }

  static Future<void> showConnecting(String serverName) async {
    await _show('VPN Connecting...', 'Connecting to $serverName | SSH + DNSTT',
        ongoing: true);
  }

  static Future<void> showConnected(String serverName) async {
    await _show('VPN Connected', 'Connected to $serverName | SSH + DNSTT',
        ongoing: true);
  }

  static Future<void> showConnectedSuccess(String serverName) async {
    await _plugin.show(
      1001,
      'VPN Connected Successfully',
      'Connected to $serverName',
      const NotificationDetails(
        android: AndroidNotificationDetails(
          channelId,
          channelName,
          importance: Importance.high,
          priority: Priority.high,
        ),
      ),
    );
  }

  static Future<void> showError(String message) async {
    await _plugin.show(
      1002,
      'VPN Error',
      message,
      const NotificationDetails(
        android: AndroidNotificationDetails(
          channelId,
          channelName,
          importance: Importance.high,
          priority: Priority.high,
        ),
      ),
    );
  }

  static Future<void> showDisconnected() async {
    await _show('VPN Disconnected', 'Tap to Connect', ongoing: false);
  }

  static Future<void> stop() async {
    await _plugin.cancel(_id);
  }
}
