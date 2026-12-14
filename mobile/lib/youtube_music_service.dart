import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Sincronizzazione con YouTube Music via InnerTube (API interna).
///
/// Auth: login Google una tantum in una webview (CookieManager condiviso).
/// Le chiamate youtubei partono da una webview nascosta su
/// music.youtube.com, quindi i cookie di sessione (SAPISID, PSIDTS…)
/// sono allegati automaticamente e sempre freschi — niente copia manuale.
/// L'header Authorization è SAPISIDHASH calcolato dal __Secure-3PAPISID.
///
/// ATTENZIONE: InnerTube non è un'API pubblica — può cambiare o
/// fallire senza preavviso ed è contro i ToS di YouTube.
class YouTubeMusicService extends ChangeNotifier {
  YouTubeMusicService();

  static const _kSapisid = 'ytmusic_sapisid';
  static const _origin = 'https://music.youtube.com';
  static const _apiKey = 'AIzaSyC9XL3ZjWddXya6X74dJoCTL-WEYFDNX30';
  static const _clientVersion = '1.20260707.12.00';

  String sapisid = '';
  int syncedCount = 0;
  int failedCount = 0;
  String lastError = '';

  InAppWebViewController? _controller;
  bool _pageReady = false;
  Completer<void>? _pageCompleter;

  bool get configured => sapisid.trim().isNotEmpty;
  bool get supported => !kIsWeb;

  Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    sapisid = p.getString(_kSapisid) ?? '';
    notifyListeners();
  }

  /// Salva il sapisid estratto dai cookie dopo il login webview.
  Future<void> saveSession(String value) async {
    sapisid = value.trim();
    final p = await SharedPreferences.getInstance();
    await p.setString(_kSapisid, sapisid);
    _pageReady = false;
    notifyListeners();
  }

  Future<void> disconnect() async {
    sapisid = '';
    final p = await SharedPreferences.getInstance();
    await p.remove(_kSapisid);
    notifyListeners();
  }

  /// Lettura cookie da CookieManager (inclusi gli HttpOnly).
  /// Ritorna il primo tra __Secure-3PAPISID e SAPISID.
  static Future<String> readSapisidFromCookies() async {
    try {
      final cookies = await CookieManager.instance()
          .getCookies(url: WebUri(_origin));
      String? secure3;
      String? plain;
      for (final c in cookies) {
        if (c.name == '__Secure-3PAPISID') secure3 = c.value;
        if (c.name == 'SAPISID') plain = c.value;
      }
      return secure3 ?? plain ?? '';
    } catch (_) {
      return '';
    }
  }

  /// Chiamato dalla webview nascosta quando il controller è pronto.
  void attachController(InAppWebViewController c) {
    _controller = c;
    c.addJavaScriptHandler(
      handlerName: 'ytmPageReady',
      callback: (_) {
        _pageReady = true;
        _pageCompleter?.complete();
        _pageCompleter = null;
      },
    );
  }

  /// Garantisce che la webview sia su music.youtube.com e pronta.
  Future<bool> _ensurePage() async {
    final c = _controller;
    if (c == null) {
      lastError = 'Webview non inizializzata';
      return false;
    }
    try {
      final host = await c.evaluateJavascript(
          source: 'window.location.host');
      if ('$host' != 'music.youtube.com') {
        _pageReady = false;
        _pageCompleter = Completer<void>();
        await c.loadUrl(urlRequest: URLRequest(url: WebUri(_origin)));
        await _pageCompleter!.future.timeout(const Duration(seconds: 30));
      }
      return _pageReady;
    } catch (e) {
      lastError = 'Webview: $e';
      return false;
    }
  }

  String _authHeader() {
    final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final input = '$ts $sapisid $_origin';
    final hash = sha1.convert(utf8.encode(input)).toString();
    return 'SAPISIDHASH ${ts}_$hash';
  }

  Map<String, dynamic> _context() => {
        'client': {
          'clientName': 'WEB_REMIX',
          'clientVersion': _clientVersion,
          'hl': 'it',
          'gl': 'IT',
        },
        'user': <String, dynamic>{},
      };

  /// POST InnerTube eseguito dentro la webview: i cookie di sessione
  /// vengono allegati automaticamente dal browser context.
  Future<Map<String, dynamic>?> _post(
      String path, Map<String, dynamic> extra,
      {String label = 'API'}) async {
    if (!configured) {
      lastError = 'Account Google non collegato';
      return null;
    }
    if (!await _ensurePage()) return null;
    final c = _controller!;
    final body = jsonEncode({
      'context': _context(),
      ...extra,
    });
    final url =
        '$_origin/youtubei/v1/$path?alt=json&key=$_apiKey';
    final auth = _authHeader();
    // Escape per l'interpolazione in stringa JS.
    final jsBody = body.replaceAll('\\', '\\\\').replaceAll("'", "\\'");
    final jsAuth = auth.replaceAll('\\', '\\\\').replaceAll("'", "\\'");
    final jsUrl = url.replaceAll('\\', '\\\\').replaceAll("'", "\\'");
    const marker = '__ytmRes__';
    final source = '''
      window.$marker = null;
      fetch('$jsUrl', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          'Authorization': '$jsAuth',
        },
        body: '$jsBody',
        credentials: 'include',
      }).then(r => r.text()).then(t => { window.$marker = t; })
        .catch(e => { window.$marker = JSON.stringify({__err: String(e)}); });
      'sent';
    ''';
    try {
      await c.evaluateJavascript(source: source);
      String? raw;
      for (var i = 0; i < 60; i++) {
        await Future.delayed(const Duration(milliseconds: 250));
        final v = await c.evaluateJavascript(
            source: 'window.$marker');
        if (v != null && '$v' != 'null') {
          raw = '$v';
          break;
        }
      }
      if (raw == null) {
        lastError = '$label: timeout risposta webview';
        return null;
      }
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) return decoded;
      lastError = '$label: risposta non JSON';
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
    final data = await _post('like/like',
        {'target': {'videoId': videoId}}, label: 'Like');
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

  /// Cerca il primo videoId nel JSON annidato della risposta search.
  /// WEB_REMIX usa playlistItemData.videoId, ma accettiamo qualunque
  /// videoId_/watchEndpoint presente (robustezza ai cambi di formato).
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
