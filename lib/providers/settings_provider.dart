import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

class SettingsProvider extends ChangeNotifier {
  bool killSwitch = true;
  bool autoConnect = false;
  bool notificationsEnabled = true;
  bool darkMode = true;

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    killSwitch = prefs.getBool('kill_switch') ?? true;
    autoConnect = prefs.getBool('auto_connect') ?? false;
    notificationsEnabled = prefs.getBool('notifications') ?? true;
    darkMode = prefs.getBool('dark_mode') ?? true;
    notifyListeners();
  }

  Future<void> setKillSwitch(bool v) async {
    killSwitch = v;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('kill_switch', v);
    notifyListeners();
  }

  Future<void> setAutoConnect(bool v) async {
    autoConnect = v;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('auto_connect', v);
    notifyListeners();
  }

  Future<void> setDarkMode(bool v) async {
    darkMode = v;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('dark_mode', v);
    notifyListeners();
  }

  Future<void> setNotifications(bool v) async {
    notificationsEnabled = v;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('notifications', v);
    notifyListeners();
  }
}
