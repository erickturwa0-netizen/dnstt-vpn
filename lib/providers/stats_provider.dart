import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

class StatsProvider extends ChangeNotifier {
  double totalDownloadMb = 0;
  double totalUploadMb = 0;
  int totalSeconds = 0;
  String? lastServerName;
  String? lastConnectedDate;

  Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    totalDownloadMb = p.getDouble('stat_dl') ?? 0;
    totalUploadMb = p.getDouble('stat_ul') ?? 0;
    totalSeconds = p.getInt('stat_secs') ?? 0;
    lastServerName = p.getString('stat_last_server');
    lastConnectedDate = p.getString('stat_last_date');
    notifyListeners();
  }

  Future<void> recordSession({
    required String serverName,
    required Duration duration,
    required double downloadMb,
    required double uploadMb,
  }) async {
    totalDownloadMb += downloadMb;
    totalUploadMb += uploadMb;
    totalSeconds += duration.inSeconds;
    lastServerName = serverName;
    lastConnectedDate = DateTime.now().toIso8601String();
    final p = await SharedPreferences.getInstance();
    await p.setDouble('stat_dl', totalDownloadMb);
    await p.setDouble('stat_ul', totalUploadMb);
    await p.setInt('stat_secs', totalSeconds);
    await p.setString('stat_last_server', serverName);
    await p.setString('stat_last_date', lastConnectedDate!);
    notifyListeners();
  }

  String get totalTimeFormatted {
    final h = totalSeconds ~/ 3600;
    final m = (totalSeconds % 3600) ~/ 60;
    return '${h}h ${m}m';
  }
}
