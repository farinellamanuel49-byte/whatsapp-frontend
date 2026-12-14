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

  // ---------------- Lora / Apple Music via Pi ----------------

  Map<String, dynamic> _loraAuth(String mediaUserToken, String? developerToken) => {
        'media_user_token': mediaUserToken,
        'developer_token': developerToken,
      };

  /// Cerca canzoni nel catalogo Apple Music tramite il Pi.
  /// Ritorna la lista dei brani (fields come da /api/lora/search).
  Future<List<Map<String, dynamic>>> loraSearch(
      String term, String mediaUserToken, String? developerToken) async {
    if (!configured) return const [];
    try {
      final r = await dio.post<Map<String, dynamic>>('/api/lora/search',
          data: {
            ..._loraAuth(mediaUserToken, developerToken),
            'term': term,
          });
      final songs = r.data?['songs'];
      if (songs is List) {
        return songs.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
      }
      return const [];
    } catch (_) {
      return const [];
    }
  }

  /// Aggiunge id catalogo Apple Music alla libreria utente via Pi.
  /// Ritorna il numero di brani aggiunti (0 = fallito/non trovato).
  Future<int> loraAddToLibrary(
      List<String> ids, String mediaUserToken, String? developerToken) async {
    if (!configured || ids.isEmpty) return 0;
    try {
      final r = await dio.post<Map<String, dynamic>>('/api/lora/library',
          data: {
            ..._loraAuth(mediaUserToken, developerToken),
            'ids': ids,
          });
      return (r.data?['added'] as num?)?.toInt() ?? 0;
    } catch (_) {
      return 0;
    }
  }

  /// Cerca + aggiunge in un colpo solo (il Pi prende il primo risultato).
  Future<int> loraSyncQuery(
      String query, String mediaUserToken, String? developerToken) async {
    if (!configured || query.trim().isEmpty) return 0;
    try {
      final r = await dio.post<Map<String, dynamic>>('/api/lora/library',
          data: {
            ..._loraAuth(mediaUserToken, developerToken),
            'query': query.trim(),
          });
      return (r.data?['added'] as num?)?.toInt() ?? 0;
    } catch (_) {
      return 0;
    }
  }
}
