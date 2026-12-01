import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import 'providers/vpn_provider.dart';
import 'providers/server_provider.dart';
import 'providers/settings_provider.dart';
import 'providers/stats_provider.dart';
import 'screens/main_shell.dart';
import 'services/notification_service.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    statusBarIconBrightness: Brightness.light,
    systemNavigationBarColor: Color(0xFF080D0B),
    systemNavigationBarIconBrightness: Brightness.light,
  ));
  await NotificationService.initialize();
  runApp(MultiProvider(
    providers: [
      ChangeNotifierProvider(create: (_) => ServerProvider()..loadServers()),
      ChangeNotifierProvider(create: (_) => SettingsProvider()..load()),
      ChangeNotifierProvider(create: (_) => StatsProvider()..load()),
      ChangeNotifierProvider(create: (_) => VpnProvider()),
    ],
    child: const DnsttVpnApp(),
  ));
}

class DnsttVpnApp extends StatelessWidget {
  const DnsttVpnApp({super.key});
  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsProvider>();
    const green = Color(0xFF25D366);
    const background = Color(0xFF080D0B);
    return MaterialApp(
      title: 'ETUZA TUNNEL PLUS',
      debugShowCheckedModeBanner: false,
      themeMode: settings.darkMode ? ThemeMode.dark : ThemeMode.light,
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.light,
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF138A48), brightness: Brightness.light),
        scaffoldBackgroundColor: const Color(0xFFF3F7F4),
      ),
      darkTheme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorScheme: ColorScheme.fromSeed(seedColor: green, brightness: Brightness.dark, primary: green, surface: const Color(0xFF111B16)),
        scaffoldBackgroundColor: background,
        cardColor: const Color(0xFF111B16),
        dividerColor: const Color(0xFF26372D),
        appBarTheme: const AppBarTheme(backgroundColor: background, foregroundColor: Colors.white, elevation: 0, centerTitle: false),
        navigationBarTheme: const NavigationBarThemeData(
          backgroundColor: Color(0xFF0D1510),
          indicatorColor: Color(0xFF1B3B27),
          labelTextStyle: WidgetStatePropertyAll(TextStyle(fontSize: 10, fontWeight: FontWeight.w600)),
        ),
      ),
      home: const MainShell(),
    );
  }
}
