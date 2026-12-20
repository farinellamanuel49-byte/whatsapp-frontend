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
/// Brano del catalogo YouTube Music (risultato di ricerca).
class YtTrack {
  YtTrack({
    required this.videoId,
    required this.title,
    this.artist = '',
    this.duration = '',
  });
  final String videoId;
  final String title;
  final String artist;
  final String duration;
}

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
  /// Preferisce SAPISID (quello atteso da SAPISIDHASH), fallback __Secure-3PAPISID.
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
      return plain ?? secure3 ?? '';
    } catch (_) {
      return '';
    }
  }

  /// X-Goog-Visitor-Id richiesto da InnerTube: si ricava da VISITOR_INFO1_LIVE.
  static Future<String> readVisitorId() async {
    try {
      final cookies = await CookieManager.instance()
          .getCookies(url: WebUri(_origin));
      for (final c in cookies) {
        if (c.name == 'VISITOR_INFO1_LIVE') return c.value;
      }
    } catch (_) {}
    return '';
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
    // Rilegge il sapisid fresco dai cookie: i valori ruotano e il formato
    // preferito (SAPISID) può cambiare — auto-correzione senza relogin.
    final freshSapisid = await readSapisidFromCookies();
    if (freshSapisid.isNotEmpty && freshSapisid != sapisid) {
      sapisid = freshSapisid;
      final p = await SharedPreferences.getInstance();
      await p.setString(_kSapisid, sapisid);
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
    final visitorId = await readVisitorId();
    // Escape per l'interpolazione in stringa JS.
    final jsBody = body.replaceAll('\\', '\\\\').replaceAll("'", "\\'");
    final jsAuth = auth.replaceAll('\\', '\\\\').replaceAll("'", "\\'");
    final jsUrl = url.replaceAll('\\', '\\\\').replaceAll("'", "\\'");
    final visitorHeader = visitorId.isEmpty
        ? ''
        : "'X-Goog-Visitor-Id': '$visitorId',";
    const marker = '__ytmRes__';
    final source = '''
      window.$marker = null;
      fetch('$jsUrl', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          'Authorization': '$jsAuth',
          'X-Youtube-Client-Name': '67',
          'X-Youtube-Client-Version': '$_clientVersion',
          'X-Goog-AuthUser': '0',
          $visitorHeader
        },
        body: '$jsBody',
        credentials: 'include',
      }).then(r => r.text().then(t => {
          window.$marker = JSON.stringify({status: r.status, body: t});
        })).catch(e => { window.$marker = JSON.stringify({status: 0, body: JSON.stringify({__err: String(e)})}); });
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
      final envelope = jsonDecode(raw);
      if (envelope is! Map<String, dynamic>) {
        lastError = '$label: risposta non JSON';
        return null;
      }
      final status = envelope['status'];
      final bodyStr = '${envelope['body']}';
      if (status is int && status >= 400) {
        lastError = '$label HTTP $status';
        return null;
      }
      if (bodyStr.contains('__err')) {
        lastError = '$label: errore fetch webview';
        return null;
      }
      final decoded = jsonDecode(bodyStr);
      if (decoded is Map<String, dynamic>) {
        final err = decoded['error'];
        if (err is Map<String, dynamic>) {
          lastError = '$label: ${err['message'] ?? err['code'] ?? 'errore API'}';
          return null;
        }
        return decoded;
      }
      lastError = '$label: risposta non JSON';
      return null;
    } catch (e) {
      lastError = '$label: $e';
      return null;
    }
  }

  /// Cerca un brano nel catalogo YouTube Music e ritorna il videoId.
  Future<String?> searchSongId(String query) async {
    if (!configured) {
      lastError = 'Account Google non collegato (Impostazioni → YouTube Music)';
      return null;
    }
    final data = await _post('search', {'query': query}, label: 'Search');
    if (data == null) return null;
    final id = _findFirstVideoId(data);
    if (id == null) lastError = 'Nessun brano trovato per "$query"';
    return id;
  }

  /// Cerca nel catalogo YT Music e ritorna una lista di brani.
  Future<List<YtTrack>> searchTracks(String query) async {
    if (!configured) {
      lastError = 'Account Google non collegato (Impostazioni → YouTube Music)';
      return const [];
    }
    final data = await _post('search', {'query': query}, label: 'Search');
    if (data == null) return const [];
    return _parseSearchResults(data);
  }

  /// Risolve l'URL audio streamabile di un videoId via endpoint InnerTube
  /// `player`. Sceglie il miglior formato audio non cifrato disponibile.
  /// L'URL googlevideo scade dopo ~6 ore.
  Future<String?> streamUrl(String videoId) async {
    if (!configured) {
      lastError = 'Account Google non collegato';
      return null;
    }
    final data = await _post('player',
        {'videoId': videoId, 'contentCheckOk': true, 'racyCheckOk': true},
        label: 'Player');
    if (data == null) return null;
    return _pickAudioUrl(data);
  }

  /// Estrae la migliore URL audio da streamingData.adaptiveFormats.
  /// Preferisce audio/mp4 (AAC) poi audio/webm (Opus); salta i formati
  /// con signatureCipher (richiederebbero deobfuscation JS).
  String? _pickAudioUrl(Map<String, dynamic> data) {
    final streaming = data['streamingData'];
    if (streaming is! Map<String, dynamic>) {
      lastError = 'Nessun formato stream (video non riproducibile)';
      return null;
    }
    final formats = streaming['adaptiveFormats'];
    if (formats is! List) {
      lastError = 'Nessun formato stream';
      return null;
    }
    String? best;
    var bestScore = -1;
    for (final f in formats) {
      if (f is! Map<String, dynamic>) continue;
      final mime = '${f['mimeType'] ?? ''}';
      if (!mime.startsWith('audio/')) continue;
      final url = f['url'];
      if (url is! String || url.isEmpty) continue; // skip signatureCipher
      var score = 0;
      if (mime.contains('mp4')) score += 2;
      if (mime.contains('webm')) score += 1;
      final br = f['bitrate'] is int ? f['bitrate'] as int : 0;
      score = score * 100000000 + br;
      if (score > bestScore) {
        bestScore = score;
        best = url;
      }
    }
    if (best == null) {
      lastError = 'Nessun formato audio diretto (tutti cifrati)';
      return null;
    }
    return best;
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
    if (!configured || query.trim().isEmpty) {
      if (!configured) {
        lastError = 'Account Google non collegato (Impostazioni → YouTube Music)';
      }
      return false;
    }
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

  /// Cerca il videoId del brano nel JSON annidato della risposta search.
  /// Priorità: playlistItemData (formato delle righe brano nei shelf di
  /// YT Music) > watchEndpoint > videoId generico. Evita di beccare videoId
  /// di podcast/artisti/annunci che non vanno nei "Brani piaciuti".
  String? _findFirstVideoId(dynamic node) {
    final songRows = <String>[];
    final watchIds = <String>[];
    final anyIds = <String>[];
    _collectVideoIds(node, songRows, watchIds, anyIds);
    if (songRows.isNotEmpty) return songRows.first;
    if (watchIds.isNotEmpty) return watchIds.first;
    if (anyIds.isNotEmpty) return anyIds.first;
    return null;
  }

  void _collectVideoIds(dynamic node, List<String> songRows,
      List<String> watchIds, List<String> anyIds) {
    if (node is Map<String, dynamic>) {
      final playlistItem = node['playlistItemData'];
      if (playlistItem is Map<String, dynamic>) {
        final pvid = playlistItem['videoId'];
        if (pvid is String && pvid.isNotEmpty) songRows.add(pvid);
      }
      final watch = node['watchEndpoint'];
      if (watch is Map<String, dynamic>) {
        final wvid = watch['videoId'];
        if (wvid is String && wvid.isNotEmpty) watchIds.add(wvid);
      }
      final vid = node['videoId'];
      if (vid is String && vid.isNotEmpty) anyIds.add(vid);
      for (final v in node.values) {
        _collectVideoIds(v, songRows, watchIds, anyIds);
      }
    } else if (node is List) {
      for (final v in node) {
        _collectVideoIds(v, songRows, watchIds, anyIds);
      }
    }
  }

  /// Estrae i brani dai risultati della search WEB_REMIX.
  /// Le righe brano sono `musicResponsiveListItemRenderer` con
  /// playlistItemData.videoId + title/subtitle/lengthText.
  List<YtTrack> _parseSearchResults(Map<String, dynamic> data) {
    final tracks = <YtTrack>[];
    final seen = <String>{};
    _walkSearch(data, tracks, seen);
    return tracks;
  }

  void _walkSearch(dynamic node, List<YtTrack> out, Set<String> seen) {
    if (node is Map<String, dynamic>) {
      final playlistItem = node['playlistItemData'];
      if (playlistItem is Map<String, dynamic>) {
        final vid = playlistItem['videoId'];
        if (vid is String &&
            vid.isNotEmpty &&
            seen.add(vid) &&
            node['title'] is Map<String, dynamic>) {
          final title = _runsText(node['title']);
          if (title.isNotEmpty) {
            out.add(YtTrack(
              videoId: vid,
              title: title,
              artist: _artistText(node),
              duration: _durationText(node),
            ));
          }
        }
      }
      // musicCardShelfRenderer / tile renderers con videoId diretto
      final watch = node['watchEndpoint'];
      if (watch is Map<String, dynamic> &&
          watch['videoId'] is String &&
          node['title'] is Map<String, dynamic>) {
        final vid = watch['videoId'] as String;
        if (vid.isNotEmpty && seen.add(vid)) {
          final title = _runsText(node['title']);
          if (title.isNotEmpty) {
            out.add(YtTrack(
              videoId: vid,
              title: title,
              artist: _artistText(node),
              duration: _durationText(node),
            ));
          }
        }
      }
      for (final v in node.values) {
        _walkSearch(v, out, seen);
      }
    } else if (node is List) {
      for (final v in node) {
        _walkSearch(v, out, seen);
      }
    }
  }

  String _runsText(dynamic node) {
    if (node is! Map<String, dynamic>) return '';
    final runs = node['runs'];
    if (runs is! List) return '';
    return runs
        .whereType<Map<String, dynamic>>()
        .map((r) => '${r['text'] ?? ''}')
        .join()
        .trim();
  }

  /// Artista: prova longBylineText, poi subtitle (salta i separatori "•").
  String _artistText(Map<String, dynamic> node) {
    for (final key in ['longBylineText', 'shortBylineText', 'subtitle']) {
      final t = _runsText(node[key]);
      if (t.isNotEmpty) {
        return t
            .split('•')
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty)
            .join(' · ');
      }
    }
    return '';
  }

  /// Durata: lengthText oppure fixedColumns[0].musicResponsiveListItemFixedColumnRenderer.text.
  String _durationText(Map<String, dynamic> node) {
    final lt = _runsText(node['lengthText']);
    if (lt.isNotEmpty) return lt;
    final cols = node['fixedColumns'];
    if (cols is List && cols.isNotEmpty) {
      final col = cols.first;
      if (col is Map<String, dynamic>) {
        final inner = col.values.first;
        if (inner is Map<String, dynamic>) {
          return _runsText(inner['text']);
        }
      }
    }
    return '';
  }
}
