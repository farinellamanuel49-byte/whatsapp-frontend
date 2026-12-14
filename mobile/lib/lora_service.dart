import 'dart:convert';

import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import 'sync_service.dart';

/// Lora — sincronizzazione con Apple Music senza Apple Developer account.
///
/// Usa la sessione web di music.apple.com (login Apple ID normale) e
/// chiama l'API privata del web player (amp-api.music.apple.com). I
/// token vengono intercettati dalle richieste che la pagina fa
/// (hook fetch/XHR iniettato a document-start): il media-user-token
/// è un header che la web app pone su ogni chiamata amp-api.
///
/// Fase 1: login + intercettazione token + test di lettura.
/// Fase 2: ricerca catalogo e aggiunta brani in libreria.
class LoraService extends ChangeNotifier {
  LoraService([this.sync]);

  /// Se configurato, le chiamate amp-api passano dal server Pi
  /// (/api/lora/*) invece che dalla webview. Il token resta catturato
  /// qui: ogni utente fa il proprio login Apple Music.
  final SyncService? sync;

  /// Developer JWT pubblico del web player (kid WebPlayKid). Rotta
  /// ogni ~2 mesi: lo rileviamo dalla pagina, questo è fallback.
  static const _fallbackJwt =
      'eyJ0eXAiOiJKV1QiLCJhbGciOiJFUzI1NiIsImtpZCI6IldlYlBsYXlLaWQifQ'
      '.eyJpc3MiOiJBTVBXZWJQbGF5IiwiaWF0IjoxNzkzOTAwNzA4LCJleHAiOjE3OTk5'
      'NDg3MDgsInJvb3RfaHR0cHNfb3JpZ2luIjpbImFwcGxlLmNvbSJdfQ'
      '.7L-PYJHjO8PpFdhKS-OSkf_snyFvg5cq-JDERUs_N_UcUX9Vk0kf1WLatgDeEvhB'
      '_Arg1b5Tl-99G1v6hUwH0A';

  InAppWebViewController? _controller;
  bool _probing = false;

  /// Token per utente intercettato dalle richieste della pagina.
  String? mediaUserToken;

  /// Developer JWT (trovato nella pagina o fallback statico).
  String? developerToken;

  String status = 'non configurato';
  final List<String> log = [];

  bool get connected =>
      mediaUserToken != null && (developerToken ?? _fallbackJwt).isNotEmpty;

  /// Script iniettato a document-start: monkeypatch di fetch e XHR
  /// per catturare gli header media-user-token e authorization che la
  /// web app pone sulle chiamate amp-api.
  static const _hookJs = r'''
(function(){
  if (window.__loraHooked) return; window.__loraHooked = true;
  window.__loraMut = null; window.__loraJwt = null;
  function grab(h){
    try{
      var mut = null, jwt = null;
      if (h && typeof h.get === 'function') {
        mut = h.get('media-user-token') || h.get('Media-User-Token');
        var az = h.get('authorization') || '';
        if (az.indexOf('Bearer ') === 0) jwt = az.slice(7);
      } else if (h) {
        for (var k in h) {
          if (/media-user-token/i.test(k)) mut = h[k];
          if (/^authorization$/i.test(k) && String(h[k]).indexOf('Bearer ')===0)
            jwt = String(h[k]).slice(7);
        }
      }
      if (mut && !window.__loraMut) window.__loraMut = mut;
      if (jwt && jwt.indexOf('eyJ') === 0 && !window.__loraJwt) window.__loraJwt = jwt;
    }catch(e){}
  }
  var of = window.fetch;
  if (of) window.fetch = function(u, o){
    try{ if (o && o.headers) grab(o.headers); }catch(e){}
    return of.apply(this, arguments);
  };
  var os = XMLHttpRequest.prototype.setRequestHeader;
  XMLHttpRequest.prototype.setRequestHeader = function(k, v){
    try{
      if (/media-user-token/i.test(k) && !window.__loraMut) window.__loraMut = v;
      if (/^authorization$/i.test(k) && String(v).indexOf('Bearer ')===0 && !window.__loraJwt)
        window.__loraJwt = String(v).slice(7);
    }catch(e){}
    return os.apply(this, arguments);
  };
})();
''';

  /// Configurazione webview: carica music.apple.com con hook a
  /// document-start. Chiamare una volta e usare il controller
  /// restituito nel widget InAppWebView.
  InAppWebViewSettings get settings => InAppWebViewSettings(
        javaScriptEnabled: true,
        domStorageEnabled: true,
        sharedCookiesEnabled: true,
        thirdPartyCookiesEnabled: true,
      );

  List<UserScript> get _scripts => [
        UserScript(
          source: _hookJs,
          injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
        ),
      ];

  /// UserScript a document-start per InAppWebView (tipo richiesto:
  /// UnmodifiableListView).
  UnmodifiableListView<UserScript> get initialUserScripts =>
      UnmodifiableListView(_scripts);

  void onControllerCreated(InAppWebViewController c) {
    _controller = c;
  }

  /// Legge i token catturati dalla pagina e fa un test API.
  Future<bool> probe() async {
    if (_probing) return connected;
    _probing = true;
    status = 'analisi sessione…';
    notifyListeners();
    try {
      final c = _controller;
      if (c == null) {
        status = 'webview non pronta';
        return false;
      }

      // Attende che la pagina faccia chiamate amp-api (avviene da sola
      // al caricamento: recommendations, suggestions, me/...).
      String? mut;
      String? jwt;
      for (var i = 0; i < 10; i++) {
        await Future.delayed(const Duration(seconds: 1));
        final r = await c.evaluateJavascript(
            source: 'JSON.stringify({mut:window.__loraMut||null,jwt:window.__loraJwt||null,url:location.href})');
        final s = r is String ? r : jsonEncode(r);
        Map<String, dynamic> data;
        try {
          data = jsonDecode(s) as Map<String, dynamic>;
        } catch (_) {
          continue;
        }
        _log('poll $i: url=${data['url']}');
        if (data['jwt'] is String && (data['jwt'] as String).isNotEmpty) {
          jwt = data['jwt'] as String;
        }
        if (data['mut'] is String && (data['mut'] as String).isNotEmpty) {
          mut = data['mut'] as String;
          break;
        }
      }

      developerToken = (jwt != null && jwt.isNotEmpty) ? jwt : _fallbackJwt;
      mediaUserToken = mut;

      _log('jwt: ${jwt == null ? 'fallback statico' : 'dalla pagina (${jwt.length} char)'}');
      _log('mut: ${mut == null ? 'NON trovato' : 'trovato (${mut.length} char)'}');

      if (developerToken != null) await _testApi();

      status = connected ? 'connesso' : 'login richiesto';
      notifyListeners();
      return connected;
    } catch (e) {
      status = 'errore probe: $e';
      _log('probe fallito: $e');
      notifyListeners();
      return false;
    } finally {
      _probing = false;
    }
  }

  /// Test GET /v1/me/account su amp-api con i token trovati.
  Future<void> _testApi() async {
    final mutHeader =
        mediaUserToken != null ? "'media-user-token':'$mediaUserToken'," : '';
    final js = '''
fetch('https://amp-api.music.apple.com/v1/me/account?l=en',{
  credentials:'include',
  headers:{
    'authorization':'Bearer $developerToken',
    $mutHeader
    'x-apple-client-version':'2646.4.0-external',
    'Origin':'https://music.apple.com'
  }
}).then(function(r){return r.text().then(function(t){
  window.__loraApiResult=JSON.stringify({status:r.status,body:t.slice(0,400)});
})}).catch(function(e){window.__loraApiResult=JSON.stringify({status:-1,body:String(e)})});
'launched'
''';
    try {
      await _controller?.evaluateJavascript(source: js);
      String? result;
      for (var i = 0; i < 8; i++) {
        await Future.delayed(const Duration(milliseconds: 800));
        final r = await _controller?.evaluateJavascript(
            source: 'window.__loraApiResult||null');
        if (r != null && r is! String || (r is String && r != 'null')) {
          result = r is String ? r : jsonEncode(r);
          break;
        }
      }
      _log('API /me/account → ${result ?? 'nessuna risposta'}');
    } catch (e) {
      _log('test API fallito: $e');
    }
  }

  void disconnect() {
    mediaUserToken = null;
    developerToken = null;
    status = 'disconnesso';
    notifyListeners();
  }

  // ---------------- Fase 2: API ----------------

  static const _storefront = 'it';
  static const _clientVersion = '2646.4.0-external';

  /// Esegue una chiamata amp-api dentro la webview (i cookie di
  /// sessione vanno automaticamente) e ritorna il JSON parsato.
  Future<Map<String, dynamic>?> _api(
      String method, String path, {String? body}) async {
    final c = _controller;
    if (c == null) return null;
    final bodyJs = body != null ? "body:JSON.stringify($body)," : '';
    final js = '''
window.__loraCallResult=null;
fetch('https://amp-api.music.apple.com$path',{
  method:'$method',
  credentials:'include',
  headers:{
    'authorization':'Bearer $developerToken',
    ${mediaUserToken != null ? "'media-user-token':'$mediaUserToken'," : ''}
    'x-apple-client-version':'$_clientVersion',
    'Origin':'https://music.apple.com',
    'Content-Type':'application/json'
  },
  $bodyJs
}).then(function(r){return r.text().then(function(t){
  window.__loraCallResult=JSON.stringify({status:r.status,body:t.slice(0,20000)});
})}).catch(function(e){window.__loraCallResult=JSON.stringify({status:-1,body:String(e)})});
'ok'
''';
    await c.evaluateJavascript(source: js);
    for (var i = 0; i < 15; i++) {
      await Future.delayed(const Duration(milliseconds: 700));
      final r = await c.evaluateJavascript(
          source: 'window.__loraCallResult||null');
      if (r == null || r == 'null') continue;
      try {
        final env = jsonDecode(r is String ? r : jsonEncode(r))
            as Map<String, dynamic>;
        final inner = jsonDecode(env['body'] as String? ?? '{}');
        _log('${method.toUpperCase()} $path → ${env['status']}');
        return {'status': env['status'], 'data': inner};
      } catch (_) {
        continue;
      }
    }
    _log('$method $path → timeout');
    return null;
  }

  bool get _usePi => sync?.configured ?? false;
  bool get _hasToken => mediaUserToken != null && mediaUserToken!.isNotEmpty;

  /// Cerca nel catalogo Apple Music canzoni per testo libero.
  /// Ritorna fino a 5 risultati [{id,title,artist,album,artwork}].
  Future<List<Map<String, dynamic>>> searchSongs(String term) async {
    if (!connected) return const [];
    if (_usePi && _hasToken) {
      return sync!.loraSearch(term, mediaUserToken!, developerToken);
    }
    final q = Uri.encodeQueryComponent(term);
    final r = await _api(
        'GET',
        '/v1/catalog/$_storefront/search?term=$q&types=songs&limit=5&l=$_storefront');
    final data = r?['data'] as Map<String, dynamic>?;
    final songs =
        (data?['results'] as Map<String, dynamic>?)?['songs']
                as Map<String, dynamic>?;
    final list = (songs?['data'] as List?) ?? const [];
    return list
        .whereType<Map>()
        .map((e) {
          final attrs = e['attributes'] as Map<String, dynamic>? ?? {};
          final artwork = attrs['artwork'] as Map<String, dynamic>?;
          return <String, dynamic>{
            'id': e['id'],
            'title': attrs['name'],
            'artist': attrs['artistName'],
            'album': attrs['albumName'],
            'artwork': artwork?['url'],
          };
        })
        .toList();
  }

  /// Aggiunge canzoni catalogo alla libreria (POST /v1/me/library).
  /// Ritorna true se la richiesta è accettata (202).
  Future<bool> addToLibrary(List<String> songIds) async {
    if (!connected || songIds.isEmpty) return false;
    if (_usePi && _hasToken) {
      final added = await sync!.loraAddToLibrary(
          songIds, mediaUserToken!, developerToken);
      _log('addToLibrary(${songIds.length}) via Pi → $added');
      return added > 0;
    }
    final ids = songIds.map((e) => 'ids[songs]=$e').join('&');
    final r = await _api('POST', '/v1/me/library?$ids&l=$_storefront');
    final status = r?['status'];
    _log('addToLibrary(${songIds.length}) status=$status');
    return status == 200 || status == 202;
  }

  int syncedCount = 0;

  /// Cerca una canzone per testo libero e la aggiunge in libreria.
  /// Ritorna il numero di match trovati (0 = non trovato).
  Future<int> syncQuery(String query) async {
    if (_usePi && _hasToken) {
      final added =
          await sync!.loraSyncQuery(query, mediaUserToken!, developerToken);
      if (added > 0) {
        syncedCount++;
        notifyListeners();
      }
      return added;
    }
    final songs = await searchSongs(query);
    if (songs.isEmpty) return 0;
    final ids = songs
        .take(1)
        .map((e) => e['id']?.toString() ?? '')
        .where((e) => e.isNotEmpty)
        .toList();
    if (ids.isEmpty) return 0;
    final ok = await addToLibrary(ids);
    if (ok) {
      syncedCount++;
      notifyListeners();
    }
    return ok ? ids.length : 0;
  }

  void _log(String msg) {
    log.add('${DateTime.now().toString().substring(11, 19)} $msg');
    if (log.length > 200) log.removeRange(0, log.length - 200);
    notifyListeners();
  }
}
