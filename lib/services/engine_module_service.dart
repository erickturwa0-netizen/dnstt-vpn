import 'dart:async';
import 'package:flutter/services.dart';

class EngineModuleService {
  static const MethodChannel _methods = MethodChannel('com.dnstt.vpn/engine');
  static const EventChannel _events = EventChannel('com.dnstt.vpn/engine-events');

  Stream<Map<String, dynamic>> get progress => _events.receiveBroadcastStream().map(
        (event) => Map<String, dynamic>.from(event as Map),
      );

  Future<List<Map<String, dynamic>>> list() async {
    final value = await _methods.invokeMethod<List<dynamic>>('getEngineModuleStatuses');
    return (value ?? const <dynamic>[])
        .map((item) => Map<String, dynamic>.from(item as Map))
        .toList(growable: false);
  }

  Future<void> download(String engineId) async {
    await _methods.invokeMethod<bool>(
      'downloadEngineModule',
      <String, dynamic>{'engineId': engineId},
    );
  }

  Future<void> remove(String engineId) async {
    await _methods.invokeMethod<bool>(
      'removeEngineModule',
      <String, dynamic>{'engineId': engineId},
    );
  }
}
