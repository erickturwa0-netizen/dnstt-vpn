import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'providers/vpn_provider.dart';
import 'providers/server_provider.dart';
import 'providers/settings_provider.dart';
import 'providers/stats_provider.dart';
import 'screens/main_shell.dart';
import 'services/notification_service.dart';
import 'services/app_update_service.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    statusBarIconBrightness: Brightness.light,
  ));
  await Supabase.initialize(
    url: 'https://vfdiuratrukfsubwldaq.supabase.co',
    publishableKey: 'sb_publishable_t_cOZ0Z0Z9QlIRQF-2YaLA_xJvLHxc8',
  );
  await NotificationService.initialize();
  await NotificationService.requestPermission();
  final vpnProvider = VpnProvider();
  final serverProvider = ServerProvider();
  serverProvider.onRemoteServerRemoved = vpnProvider.disconnectIfServerRemoved;
  runApp(MultiProvider(
    providers: [
      ChangeNotifierProvider<ServerProvider>.value(value: serverProvider..loadServers()),
      ChangeNotifierProvider(create: (_) => SettingsProvider()..load()),
      ChangeNotifierProvider(create: (_) => StatsProvider()..load()),
      ChangeNotifierProvider<VpnProvider>.value(value: vpnProvider),
    ],
    child: const DnsttVpnApp(),
  ));
}

class DnsttVpnApp extends StatefulWidget {
  const DnsttVpnApp({super.key});
  @override
  State<DnsttVpnApp> createState() => _DnsttVpnAppState();
}

class _DnsttVpnAppState extends State<DnsttVpnApp> {
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  late final AppUpdateService _updates;

  @override
  void initState() {
    super.initState();
    _updates = AppUpdateService(_navigatorKey);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _updates.start();
      Future<void>.delayed(const Duration(milliseconds: 900), () {
        if (mounted) _showCommunityDialog();
      });
    });
  }

  void _showCommunityDialog() {
    final context = _navigatorKey.currentState?.overlay?.context;
    if (context == null) return;
    showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (dialogContext) => AlertDialog(
        title: const Text('JOIN ETUZA COMMUNITY'),
        content: const Text('Join our official community to receive updates, server news and support.'),
        actions: [
          TextButton(
            onPressed: () async {
              await launchUrl(Uri.parse('https://t.me/udp_vpns'), mode: LaunchMode.externalApplication);
            },
            child: const Text('TELEGRAM JOIN'),
          ),
          FilledButton(
            onPressed: () async {
              await launchUrl(Uri.parse('https://whatsapp.com/channel/0029Vb9bk9I1XquXh1ddas3Y'), mode: LaunchMode.externalApplication);
            },
            child: const Text('WHATSAPP JOIN'),
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _updates.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    navigatorKey: _navigatorKey,
    title: 'ETUZA TUNNEL PLUS',
    debugShowCheckedModeBanner: false,
    themeMode: ThemeMode.dark,
    theme: ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF168BFF), brightness: Brightness.dark,
        primary: const Color(0xFF168BFF), secondary: const Color(0xFF00D5FF), surface: const Color(0xFF101827)),
      scaffoldBackgroundColor: const Color(0xFF080B12),
      appBarTheme: const AppBarTheme(backgroundColor: Color(0xFF080B12), elevation: 0, centerTitle: true),
      navigationBarTheme: const NavigationBarThemeData(
        backgroundColor: Color(0xFF101827),
        indicatorColor: Color(0x33168BFF),
        labelTextStyle: WidgetStatePropertyAll(TextStyle(fontSize: 10, fontWeight: FontWeight.w500)),
      ),
    ),
    home: const MainShell(),
  );
}
