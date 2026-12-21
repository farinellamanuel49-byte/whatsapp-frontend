import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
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
    this.thumb = '',
  });
  final String videoId;
  final String title;
  final String artist;
  final String duration;
  final String thumb;
}

/// Tile navigabile: playlist, artista, mood, genere.
class YtTile {
  YtTile({required this.title, this.subtitle = '', this.browseId, this.playlistId, this.thumb = ''});
  final String title;
  final String subtitle;
  final String? browseId;
  final String? playlistId;
  final String thumb;

  bool get isPlaylist => playlistId != null;
}

/// Sezione della home YT Music: titolo + brani + tile.
class YtSection {
  YtSection({required this.title, this.tracks = const [], this.tiles = const []});
  final String title;
  final List<YtTrack> tracks;
  final List<YtTile> tiles;
}

class YouTubeMusicService extends ChangeNotifier {
  YouTubeMusicService();

  static const _kSapisid = 'ytmusic_sapisid';
  static const _origin = 'https://music.youtube.com';
  static const _apiKey = 'AIzaSyC9XL3ZjWddXya6X74dJoCTL-WEYFDNX30';
  static const _clientVersion = '1.20260707.12.00';
  // Client ANDROID per l'endpoint player: restituisce streamingData con
  // URL audio diretti (WEB_REMIX risponde UNPLAYABLE).
  static const _androidClientVersion = '20.10.38';

  String sapisid = '';
  int syncedCount = 0;
  int failedCount = 0;
  String lastError = '';

  InAppWebViewController? _controller;
  bool _pageReady = false;
  Completer<void>? _pageCompleter;

  final Dio _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 15),
    receiveTimeout: const Duration(seconds: 30),
  ));
  String _visitorId = '';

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

  Map<String, dynamic> _context(
          {String? clientName, String? clientVersion}) =>
      {
        'client': {
          'clientName': clientName ?? 'WEB_REMIX',
          'clientVersion': clientVersion ?? _clientVersion,
          'hl': 'it',
          'gl': 'IT',
          if ((clientName ?? 'WEB_REMIX') == 'ANDROID')
            'androidSdkVersion': 30,
        },
        'user': <String, dynamic>{},
      };

  /// POST InnerTube. Prima prova HTTP diretto (funziona per tutte le
  /// letture con il solo SAPISID); se fallisce riprova dentro la webview
  /// (necessaria per le scritture che richiedono i cookie PSIDTS).
  Future<Map<String, dynamic>?> _post(
      String path, Map<String, dynamic> extra,
      {String label = 'API',
      String? clientName,
      String? clientVersion,
      String? clientId}) async {
    if (!configured) {
      lastError = 'Account Google non collegato';
      return null;
    }
    // Rilegge il sapisid fresco dai cookie se la webview è loggata.
    final freshSapisid = await readSapisidFromCookies();
    if (freshSapisid.isNotEmpty && freshSapisid != sapisid) {
      sapisid = freshSapisid;
      final p = await SharedPreferences.getInstance();
      await p.setString(_kSapisid, sapisid);
    }
    lastError = '';
    final direct = await _postDirect(path, extra,
        label: label,
        clientName: clientName,
        clientVersion: clientVersion,
        clientId: clientId);
    if (direct != null) return direct;
    final web = await _postWebview(path, extra,
        label: label,
        clientName: clientName,
        clientVersion: clientVersion,
        clientId: clientId);
    if (web != null) lastError = '';
    return web;
  }

  /// POST InnerTube via HTTP diretto: SAPISIDHASH + cookie SAPISID.
  /// Funziona per search/browse/player (letture); le scritture
  /// (like/playlist) di solito richiedono i cookie PSIDTS → webview.
  Future<Map<String, dynamic>?> _postDirect(
      String path, Map<String, dynamic> extra,
      {String label = 'API',
      String? clientName,
      String? clientVersion,
      String? clientId}) async {
    try {
      await _ensureVisitorId();
      final body = jsonEncode({
        'context': _context(clientName: clientName, clientVersion: clientVersion),
        ...extra,
      });
      final resp = await _dio.post<String>(
        '$_origin/youtubei/v1/$path',
        queryParameters: {'alt': 'json', 'key': _apiKey},
        data: body,
        options: Options(
          headers: {
            'Content-Type': 'application/json',
            'Authorization': _authHeader(),
            'X-Youtube-Client-Name': clientId ?? '67',
            'X-Youtube-Client-Version':
                clientVersion ?? _clientVersion,
            'X-Goog-AuthUser': '0',
            if (_visitorId.isNotEmpty) 'X-Goog-Visitor-Id': _visitorId,
            'Cookie': 'SAPISID=$sapisid; __Secure-3PAPISID=$sapisid',
            'Origin': _origin,
            'Referer': '$_origin/',
          },
        ),
      );
      final text = resp.data ?? '';
      if (resp.statusCode != null && resp.statusCode! >= 400) {
        lastError = '$label HTTP ${resp.statusCode}';
        return null;
      }
      final decoded = jsonDecode(text);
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

  /// X-Goog-Visitor-Id: lo ottiene una tantum da music.youtube.com
  /// (cookie VISITOR_INFO1_LIVE) e lo riusa per tutte le chiamate.
  Future<void> _ensureVisitorId() async {
    if (_visitorId.isNotEmpty) return;
    try {
      final resp = await _dio.get<String>(
        _origin,
        options: Options(
          headers: {'Cookie': 'SAPISID=$sapisid'},
          followRedirects: true,
        ),
      );
      final cookies = resp.headers['set-cookie'];
      if (cookies != null) {
        for (final c in cookies) {
          if (c.startsWith('VISITOR_INFO1_LIVE=')) {
            final value = c.split(';').first.split('=').sublist(1).join('=');
            if (value.isNotEmpty) _visitorId = value;
            break;
          }
        }
      }
    } catch (_) {}
  }

  /// POST InnerTube eseguito dentro la webview: i cookie di sessione
  /// vengono allegati automaticamente dal browser context.
  Future<Map<String, dynamic>?> _postWebview(
      String path, Map<String, dynamic> extra,
      {String label = 'API',
      String? clientName,
      String? clientVersion,
      String? clientId}) async {
    if (!await _ensurePage()) return null;
    final c = _controller!;
    final body = jsonEncode({
      'context': _context(clientName: clientName, clientVersion: clientVersion),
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
          'X-Youtube-Client-Name': '${clientId ?? '67'}',
          'X-Youtube-Client-Version': '${clientVersion ?? _clientVersion}',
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
      lastError = 'Account Google non collegato (Impostazioni → Sceriffo Music)';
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
      lastError = 'Account Google non collegato (Impostazioni → Sceriffo Music)';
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
        label: 'Player',
        clientName: 'ANDROID',
        clientVersion: _androidClientVersion,
        clientId: '3');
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

  // ---------- Browse: home, classifiche, playlist, generi ----------

  /// Home di YouTube Music: sezioni con classifiche, mood, nuovi brani.
  Future<List<YtSection>> home() => _browseSections('FEmusic_home');

  /// Classifiche Top 100.
  Future<List<YtSection>> charts() => _browseSections('FEmusic_charts');

  /// Brani "Mi piace" (Liked Music).
  Future<List<YtSection>> likedSongs() => _browseSections('VLLM');

  /// I nuovi rilasci.
  Future<List<YtSection>> newReleases() => _browseSections('FEmusic_new_releases');

  /// Generi e mood.
  Future<List<YtSection>> moodsAndGenres() =>
      _browseSections('FEmusic_moods_and_genres');

  /// Una playlist o pagina specifica (browseId o playlistId).
  Future<List<YtSection>> browsePage(String browseId) =>
      _browseSections(browseId);

  Future<List<YtSection>> _browseSections(String browseId) async {
    if (!configured) {
      lastError = 'Account Google non collegato';
      return const [];
    }
    final data = await _post('browse', {'browseId': browseId}, label: 'Browse');
    if (data == null) return const [];
    return _parseSections(data);
  }

  /// Estrae le sezioni da una risposta browse: ogni sectionListRenderer
  /// content diventa una YtSection con header + contenuto.
  List<YtSection> _parseSections(Map<String, dynamic> data) {
    final sections = <YtSection>[];
    _walkSections(data, sections);
    return sections;
  }

  void _walkSections(dynamic node, List<YtSection> out) {
    if (node is Map<String, dynamic>) {
      // sectionListRenderer.contents[] → ognuno è una sezione
      final contents = node['contents'];
      if (node.containsKey('header') || contents is List) {
        final header = _sectionTitle(node);
        if (header.isNotEmpty || contents is List) {
          final tracks = <YtTrack>[];
          final tiles = <YtTile>[];
          final seen = <String>{};
          if (contents is List) {
            for (final c in contents) {
              _extractItems(c, tracks, tiles, seen);
            }
          } else {
            _extractItems(node, tracks, tiles, seen);
          }
          if (tracks.isNotEmpty || tiles.isNotEmpty) {
            out.add(YtSection(title: header, tracks: tracks, tiles: tiles));
          }
        }
      }
      for (final v in node.values) {
        _walkSections(v, out);
      }
    } else if (node is List) {
      for (final v in node) {
        _walkSections(v, out);
      }
    }
  }

  String _sectionTitle(Map<String, dynamic> node) {
    final header = node['header'];
    if (header is Map<String, dynamic>) {
      // musicCarouselShelfBasicHeaderRenderer / musicDetailHeaderRenderer
      for (final key in ['title', 'headerTitle']) {
        final t = _runsText(header[key]);
        if (t.isNotEmpty) return t;
      }
      final title = header['title'];
      if (title is Map<String, dynamic>) {
        final t = _runsText(title);
        if (t.isNotEmpty) return t;
      }
    }
    return '';
  }

  /// Estrae brani e tile da un nodo (griglia, carousel, shelf…).
  void _extractItems(dynamic node, List<YtTrack> tracks, List<YtTile> tiles,
      Set<String> seen) {
    if (node is Map<String, dynamic>) {
      // Tile: musicTwoRowItemRenderer, musicNavigationButtonRenderer
      final tile = _parseTile(node);
      if (tile != null) {
        tiles.add(tile);
        // non ritornare: il tile può contenere anche tracci
      }
      // Brano: musicResponsiveListItemRenderer e simili
      final track = _extractTrack(node);
      if (track != null && seen.add('t${track.videoId}')) {
        tracks.add(track);
      }
      for (final v in node.values) {
        _extractItems(v, tracks, tiles, seen);
      }
    } else if (node is List) {
      for (final v in node) {
        _extractItems(v, tracks, tiles, seen);
      }
    }
  }

  /// Estrae l'URL thumbnail cercando 'thumbnails' dentro node['thumbnail']
  /// (gestisce sia thumbnail.thumbnails sia thumbnail.musicThumbnailRenderer.thumbnail.thumbnails).
  /// Sceglie la taglia ~400px.
  String _thumbUrl(dynamic node) {
    if (node is! Map<String, dynamic>) return '';
    final thumbs = _findThumbnails(node['thumbnail']);
    if (thumbs == null || thumbs.isEmpty) return '';
    Map<String, dynamic>? best;
    var bestDiff = 1 << 30;
    for (final t in thumbs) {
      if (t is! Map<String, dynamic>) continue;
      final w = t['width'] is int ? t['width'] as int : 0;
      final url = '${t['url'] ?? ''}';
      if (url.isEmpty) continue;
      final diff = (w - 400).abs();
      if (diff < bestDiff) {
        bestDiff = diff;
        best = t;
      }
    }
    return best == null ? '' : '${best['url']}';
  }

  List<dynamic>? _findThumbnails(dynamic node, [int depth = 0]) {
    if (node is! Map<String, dynamic> || depth > 4) return null;
    final thumbs = node['thumbnails'];
    if (thumbs is List) return thumbs;
    for (final v in node.values) {
      final found = _findThumbnails(v, depth + 1);
      if (found != null) return found;
    }
    return null;
  }

  /// Testo di una colonna flexColumns/fixedColumns: cols[i].<renderer>.text.runs
  String _columnText(Map<String, dynamic> node, String key, int index) {
    final cols = node[key];
    if (cols is! List || index >= cols.length) return '';
    final col = cols[index];
    if (col is! Map<String, dynamic> || col.isEmpty) return '';
    final inner = col.values.first;
    if (inner is! Map<String, dynamic>) return '';
    return _runsText(inner['text']);
  }

  /// Costruisce una YtTrack da un musicResponsiveListItemRenderer o simile.
  /// Formati supportati: vecchio (title/subtitle/lengthText) e nuovo
  /// WEB_REMIX (flexColumns = titolo/artista, fixedColumns = durata).
  YtTrack? _extractTrack(Map<String, dynamic> node) {
    String? vid;
    final pi = node['playlistItemData'];
    if (pi is Map<String, dynamic> && pi['videoId'] is String) {
      vid = pi['videoId'] as String;
    }
    if (vid == null || vid.isEmpty) {
      final w = node['watchEndpoint'];
      if (w is Map<String, dynamic> && w['videoId'] is String) {
        vid = w['videoId'] as String;
      }
    }
    if (vid == null || vid.isEmpty) return null;
    var title = _runsText(node['title']);
    if (title.isEmpty) title = _columnText(node, 'flexColumns', 0);
    if (title.isEmpty) return null;
    var artist = _artistText(node);
    if (artist.isEmpty) artist = _columnText(node, 'flexColumns', 1);
    var duration = _durationText(node);
    if (duration.isEmpty) duration = _columnText(node, 'fixedColumns', 0);
    return YtTrack(
      videoId: vid,
      title: title,
      artist: artist,
      duration: duration,
      thumb: _thumbUrl(node),
    );
  }

  /// Tile da musicTwoRowItemRenderer e simili.
  YtTile? _parseTile(Map<String, dynamic> node) {
    final title = _runsText(node['title']);
    if (title.isEmpty) return null;
    String? browseId;
    String? playlistId;
    String subtitle = '';
    // navigationEndpoint.browseEndpoint.browseId | watchPlaylistEndpoint.playlistId
    final nav = node['navigationEndpoint'];
    if (nav is Map<String, dynamic>) {
      final be = nav['browseEndpoint'];
      if (be is Map<String, dynamic> && be['browseId'] is String) {
        browseId = be['browseId'] as String;
      }
      final wpe = nav['watchPlaylistEndpoint'];
      if (wpe is Map<String, dynamic> && wpe['playlistId'] is String) {
        playlistId = wpe['playlistId'] as String;
      }
      final we = nav['watchEndpoint'];
      if (we is Map<String, dynamic> && we['videoId'] is String) {
        // tile che punta a un video → lo trattiamo come tile senza azione
        browseId = null;
      }
    }
    // thumbnailOverlay oraPlaying o subtitle
    subtitle = _runsText(node['subtitle']);
    if (subtitle.isEmpty) subtitle = _runsText(node['secondSubtitle']);
    if (browseId == null && playlistId == null) {
      // tile senza navigazione (es. testo) — skip
      return null;
    }
    return YtTile(
        title: title,
        subtitle: subtitle,
        browseId: browseId,
        playlistId: playlistId,
        thumb: _thumbUrl(node));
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
        lastError = 'Account Google non collegato (Impostazioni → Sceriffo Music)';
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
      final track = _extractTrack(node);
      if (track != null && seen.add('t${track.videoId}')) {
        out.add(track);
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
