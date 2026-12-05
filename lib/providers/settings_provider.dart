import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

class SettingsProvider extends ChangeNotifier {
  bool killSwitch = true;
  bool autoConnect = false;
  bool notificationsEnabled = true;

  // Network settings: applied the next time the VPN connects.
  int vpnMtu = 1280;
  String socksListenAddress = '127.0.0.1';
  int socksListenPort = 10880;

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    killSwitch = prefs.getBool('kill_switch') ?? true;
    autoConnect = prefs.getBool('auto_connect') ?? false;
    notificationsEnabled = prefs.getBool('notifications') ?? true;
    final savedMtu = prefs.getInt('vpn_mtu') ?? 1280;
    vpnMtu = [1280, 1350, 1400, 1500].contains(savedMtu)
        ? savedMtu
        : 1280;
    socksListenAddress =
        prefs.getString('socks_listen_address') ?? '127.0.0.1';
    final savedPort = prefs.getInt('socks_listen_port') ?? 10880;
    socksListenPort = savedPort >= 1024 && savedPort <= 65535
        ? savedPort
        : 10880;
    notifyListeners();
  }

  Future<void> setVpnMtu(int value) async {
    if (![1280, 1350, 1400, 1500].contains(value)) return;
    vpnMtu = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('vpn_mtu', value);
    notifyListeners();
  }

  Future<void> setSocksListenAddress(String value) async {
    final normalized = value.trim();
    if (normalized != '127.0.0.1' && normalized != '0.0.0.0') return;
    socksListenAddress = normalized;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('socks_listen_address', normalized);
    notifyListeners();
  }

  Future<void> setSocksListenPort(int value) async {
    if (value < 1024 || value > 65535) return;
    socksListenPort = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('socks_listen_port', value);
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

  Future<void> setNotifications(bool v) async {
    notificationsEnabled = v;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('notifications', v);
    notifyListeners();
  }
}
