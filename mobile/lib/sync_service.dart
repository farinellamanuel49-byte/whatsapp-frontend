import 'dart:convert';
import 'dart:io' show File, Platform, WebSocket;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import 'config.dart';

/// Client per la sync_api.py sul Raspberry Pi: upload file audio,
/// lancio di `rustunes sync` verso l'iPhone via WireGuard/Tailscale.
class SyncService extends ChangeNotifier {
  SyncService(this.settings);

  final Settings settings;

  Dio? _dio;
  Dio get dio {
    final base = settings.syncServerUrl.trim();
    _dio ??= Dio(
      BaseOptions(
        baseUrl: base,
        connectTimeout: const Duration(seconds: 15),
        receiveTimeout: const Duration(minutes: 5),
        sendTimeout: const Duration(minutes: 10),
        headers: {'Authorization': 'Bearer ${settings.syncToken}'},
      ),
    );
    return _dio!;
  }

  /// La sync via Pi è solo per iOS (inietta nella libreria Music).
  bool get supported => Platform.isIOS;

  bool get configured =>
      supported &&
      settings.syncServerUrl.trim().isNotEmpty &&
      settings.syncToken.trim().isNotEmpty;

  /// Verifica che il server Pi sia raggiungibile.
  Future<bool> health() async {
    if (!configured) return false;
    try {
      final r = await dio.get<Map<String, dynamic>>('/api/sync/health');
      return r.data?['ok'] == true;
    } catch (_) {
      return false;
    }
  }

  /// Device visibili dal Pi su Wi-Fi (`rustunes device list`).
  Future<Map<String, dynamic>> devices() async {
    if (!configured) return {'devices': []};
    try {
      final r = await dio.get<Map<String, dynamic>>('/api/sync/devices');
      return r.data ?? {};
    } catch (e) {
      return {'error': e.toString()};
    }
  }

  /// Carica un file audio sul Pi (POST `/api/sync/files/<name>`).
  Future<void> uploadFile(String localPath, String remoteName) async {
    if (!configured) throw StateError('Sync server non configurato');
    final f = File(localPath);
    if (!await f.exists()) throw StateError('File non trovato');
    final length = await f.length();
    await dio.post<void>(
      '/api/sync/files/${Uri.encodeComponent(remoteName)}',
      data: f.openRead(),
      options: Options(
        headers: {
          'Content-Type': 'application/octet-stream',
          'Content-Length': length,
        },
      ),
    );
  }

  /// Lancia `rustunes push` sul Pi verso l'iPhone (POST /api/sync).
  /// L'output live arriva su [progressStream].
  Future<void> runSync() async {
    if (!configured) throw StateError('Sync server non configurato');
    await dio.post<Map<String, dynamic>>(
      '/api/sync',
      data: {'action': 'sync'},
    );
  }

  /// Stream WebSocket con l'output live di rustunes.
  /// Eventi: {"type":"status"|"start"|"log"|"done","data":...}
  Stream<Map<String, dynamic>> progressStream() async* {
    if (!configured) return;
    var base = settings.syncServerUrl.trim();
    if (base.endsWith('/')) base = base.substring(0, base.length - 1);
    final wsBase = base.startsWith('https')
        ? 'wss${base.substring(5)}'
        : 'ws${base.substring(4)}';
    final uri = Uri.parse('$wsBase/api/sync/progress');
    final ws = await WebSocket.connect(uri.toString(), headers: {
      'Authorization': 'Bearer ${settings.syncToken}',
    });
    await for (final msg in ws) {
      if (msg is String) {
        try {
          final j = jsonDecode(msg);
          if (j is Map<String, dynamic>) yield j;
          if (j is Map && j['type'] == 'done') break;
        } catch (_) {}
      }
    }
    await ws.close();
  }

  /// Stato dell'ultimo run di rustunes.
  Future<Map<String, dynamic>> status() async {
    if (!configured) return {'status': 'not_configured'};
    try {
      final r = await dio.get<Map<String, dynamic>>('/api/sync/status');
      return r.data ?? {};
    } catch (e) {
      return {'status': 'error', 'output': e.toString()};
    }
  }

  /// Upload + sync in un colpo solo (usato dopo ogni download).
  Future<void> uploadAndSync(String localPath, String remoteName) async {
    await uploadFile(localPath, remoteName);
    await runSync();
  }
}
