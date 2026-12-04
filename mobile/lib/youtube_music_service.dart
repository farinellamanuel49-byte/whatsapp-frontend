import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Credenziali restituite da [YouTubeMusicService.beginConnect].
class YTMusicDeviceAuth {
  const YTMusicDeviceAuth({
    required this.userCode,
    required this.deviceCode,
    required this.verificationUrl,
    required this.interval,
    required this.expiresAt,
  });

  final String userCode;
  final String deviceCode;
  final String verificationUrl;
  final Duration interval;
  final DateTime expiresAt;
}

/// Sincronizzazione con YouTube Music via InnerTube (API interna) + OAuth 2.0
/// device flow. L'utente collega il proprio account Google una sola volta:
/// l'app ottiene un refresh token che non scade e genera da sola gli access
/// token. Funziona su Android e iOS.
///
/// ATTENZIONE: InnerTube non è un'API pubblica — può cambiare o
/// fallire senza preavviso ed è contro i ToS di YouTube.
class YouTubeMusicService extends ChangeNotifier {
  YouTubeMusicService();

  // OAuth client "TVs and Limited Input devices" del progetto Google Cloud
  // dell'app. Il device flow è pensato per client installati.
  static const _clientId =
      '405846189224-3e3q60q09t3tadiq9tk34ce2pvleovb6.apps.googleusercontent.com';
  static const _clientSecret = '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';
  static const _scope = 'https://www.googleapis.com/auth/youtube';
  static const _deviceCodeUrl =
      'https://www.youtube.com/o/oauth2/device/code';
  static const _tokenUrl = 'https://oauth2.googleapis.com/token';

  static const _kRefreshToken = 'ytmusic_refresh_token';
  static const _kAccessToken = 'ytmusic_access_token';
  static const _kAccessExpiry = 'ytmusic_access_expiry';

  static const _origin = 'https://music.youtube.com';
  static const _clientVersion = '7.20241201';

  final Dio _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 15),
    receiveTimeout: const Duration(seconds: 30),
    headers: {'Content-Type': 'application/json'},
  ));

  String refreshToken = '';
  String _accessToken = '';
  DateTime _accessExpiry = DateTime.fromMillisecondsSinceEpoch(0);
  int syncedCount = 0;
  int failedCount = 0;
  String lastError = '';

  bool get configured => refreshToken.trim().isNotEmpty;
  bool get supported => !kIsWeb;

  Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    refreshToken = p.getString(_kRefreshToken) ?? '';
    _accessToken = p.getString(_kAccessToken) ?? '';
    _accessExpiry = DateTime.fromMillisecondsSinceEpoch(
        p.getInt(_kAccessExpiry) ?? 0);
    notifyListeners();
  }

  /// Passo 1 del device flow: ottiene il codice da mostrare all'utente.
  Future<YTMusicDeviceAuth> beginConnect() async {
    final res = await _dio.post<String>(
      _deviceCodeUrl,
      data: {
        'client_id': _clientId,
        'scope': _scope,
      },
      options: Options(
        contentType: Headers.formUrlEncodedContentType,
      ),
    );
    final j = jsonDecode(res.data ?? '{}') as Map<String, dynamic>;
    return YTMusicDeviceAuth(
      userCode: j['user_code'] as String,
      deviceCode: j['device_code'] as String,
      verificationUrl: j['verification_url'] as String? ??
          'https://www.google.com/device',
      interval: Duration(seconds: (j['interval'] as num? ?? 5).toInt()),
      expiresAt: DateTime.now().add(
          Duration(seconds: (j['expires_in'] as num? ?? 1800).toInt())),
    );
  }

  /// Passo 2: polling del token endpoint fino a quando l'utente completa
  /// l'autorizazione su verificationUrl. Ritorna null se scade/rifiuta.
  Future<bool> completeConnect(YTMusicDeviceAuth auth) async {
    while (DateTime.now().isBefore(auth.expiresAt)) {
      await Future.delayed(auth.interval);
      try {
        final res = await _dio.post<String>(
          _tokenUrl,
          data: {
            'client_id': _clientId,
            'client_secret': _clientSecret,
            'grant_type': 'http://oauth.net/grant_type/device/1.0',
            'code': auth.deviceCode,
          },
          options: Options(
            contentType: Headers.formUrlEncodedContentType,
          ),
        );
        final j = jsonDecode(res.data ?? '{}') as Map<String, dynamic>;
        final rt = j['refresh_token'] as String?;
        if (rt != null && rt.isNotEmpty) {
          refreshToken = rt;
          _storeTokens(j);
          notifyListeners();
          return true;
        }
      } on DioException catch (e) {
        final body = e.response?.data?.toString() ?? '';
        // authorization_pending / slow_down → continua il polling
        if (!body.contains('authorization_pending') &&
            !body.contains('slow_down')) {
          lastError = 'OAuth: $body';
          return false;
        }
      }
    }
    lastError = 'Codice scaduto: riprova la connessione';
    return false;
  }

  Future<void> disconnect() async {
    refreshToken = '';
    _accessToken = '';
    _accessExpiry = DateTime.fromMillisecondsSinceEpoch(0);
    final p = await SharedPreferences.getInstance();
    await p.remove(_kRefreshToken);
    await p.remove(_kAccessToken);
    await p.remove(_kAccessExpiry);
    notifyListeners();
  }

  Future<void> _storeTokens(Map<String, dynamic> j) async {
    _accessToken = j['access_token'] as String? ?? _accessToken;
    final expiresIn = (j['expires_in'] as num? ?? 3600).toInt();
    _accessExpiry =
        DateTime.now().add(Duration(seconds: expiresIn - 60));
    final p = await SharedPreferences.getInstance();
    await p.setString(_kRefreshToken, refreshToken);
    await p.setString(_kAccessToken, _accessToken);
    await p.setInt(_kAccessExpiry, _accessExpiry.millisecondsSinceEpoch);
  }

  /// Access token valido, rinnovato via refresh_token se scaduto.
  Future<String?> _ensureAccessToken() async {
    if (_accessToken.isNotEmpty && DateTime.now().isBefore(_accessExpiry)) {
      return _accessToken;
    }
    if (refreshToken.isEmpty) return null;
    try {
      final res = await _dio.post<String>(
        _tokenUrl,
        data: {
          'client_id': _clientId,
          'client_secret': _clientSecret,
          'grant_type': 'refresh_token',
          'refresh_token': refreshToken,
        },
        options: Options(contentType: Headers.formUrlEncodedContentType),
      );
      final j = jsonDecode(res.data ?? '{}') as Map<String, dynamic>;
      if (j['refresh_token'] is String) {
        refreshToken = j['refresh_token'] as String;
      }
      await _storeTokens(j);
      return _accessToken.isEmpty ? null : _accessToken;
    } on DioException catch (e) {
      lastError =
          'Refresh token HTTP ${e.response?.statusCode ?? '-'}: ${_short(e.response?.data?.toString() ?? e.message ?? 'errore')}';
      return null;
    }
  }

  Map<String, dynamic> _context() => {
        'client': {
          'clientName': 'TVHTML5',
          'clientVersion': _clientVersion,
        },
        'user': <String, dynamic>{},
      };

  Future<Map<String, dynamic>?> _post(String path, Map<String, dynamic> body,
      {String label = 'API'}) async {
    final token = await _ensureAccessToken();
    if (token == null) {
      lastError = 'Account Google non collegato o sessione scaduta';
      return null;
    }
    try {
      final res = await _dio.post<Map<String, dynamic>>(
        '$_origin/youtubei/v1/$path',
        data: {'context': _context(), ...body},
        options: Options(headers: {
          'Authorization': 'Bearer $token',
          'X-Goog-AuthUser': '0',
          'Origin': _origin,
          'Referer': '$_origin/',
          'X-Origin': _origin,
        }),
      );
      return res.data;
    } on DioException catch (e) {
      lastError = '$label HTTP ${e.response?.statusCode ?? '-'}: '
          '${_short(e.response?.data?.toString() ?? e.message ?? 'errore di rete')}';
      return null;
    } catch (e) {
      lastError = '$label: $e';
      return null;
    }
  }

  /// Cerca un brano nel catalogo YouTube Music e ritorna il videoId.
  Future<String?> searchSongId(String query) async {
    if (!configured) return null;
    final data = await _post('search', {'query': query}, label: 'Search');
    if (data == null) return null;
    final id = _findFirstVideoId(data);
    if (id == null) lastError = 'Nessun brano trovato per "$query"';
    return id;
  }

  /// Aggiunge un videoId ai "Brani piaciuti" (Liked Music) di YT Music.
  Future<bool> likeSong(String videoId) async {
    if (!configured) return false;
    final data =
        await _post('like/like', {'target': {'videoId': videoId}}, label: 'Like');
    return data != null;
  }

  /// Flusso completo: query → videoId → like. Ritorna true se riuscito.
  Future<bool> syncQuery(String query) async {
    if (!configured || query.trim().isEmpty) return false;
    final id = await searchSongId(query.trim());
    if (id == null) {
      failedCount++;
      notifyListeners();
      return false;
    }
    final ok = await likeSong(id);
    if (ok) {
      syncedCount++;
    } else {
      failedCount++;
    }
    notifyListeners();
    return ok;
  }

  static String _short(String s) =>
      s.length > 200 ? '${s.substring(0, 200)}…' : s;

  /// Cerca il primo videoId nel JSON annidato della risposta search.
  /// WEB_REMIX usa playlistItemData.videoId, TVHTML5 usa
  /// lockupViewModel → watchEndpoint.videoId.
  String? _findFirstVideoId(dynamic node) {
    if (node is Map<String, dynamic>) {
      final vid = node['videoId'];
      if (vid is String && vid.isNotEmpty) return vid;
      final watch = node['watchEndpoint'];
      if (watch is Map<String, dynamic>) {
        final wvid = watch['videoId'];
        if (wvid is String && wvid.isNotEmpty) return wvid;
      }
      final playlistItem = node['playlistItemData'];
      if (playlistItem is Map<String, dynamic>) {
        final pvid = playlistItem['videoId'];
        if (pvid is String && pvid.isNotEmpty) return pvid;
      }
      for (final v in node.values) {
        final found = _findFirstVideoId(v);
        if (found != null) return found;
      }
    } else if (node is List) {
      for (final v in node) {
        final found = _findFirstVideoId(v);
        if (found != null) return found;
      }
    }
    return null;
  }
}
