import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_appauth/flutter_appauth.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'config.dart';
import 'download_manager.dart';
import 'playlist_service.dart';

/// Account Sceriffo Music: registrazione/login diretto + sync
/// playlist sul server (82.223.13.114:8090/account). Login social
/// attivi: Google e Microsoft.
class AccountService extends ChangeNotifier {
  AccountService(this._settings);

  final Settings _settings;
  static const _kToken = 'sceriffo_account_token';
  static const _kUser = 'sceriffo_account_user';

  /// Web client ID di Google Cloud (quello di tipo "Applicazione web"),
  /// usato come serverClientId per ottenere l'ID token. Passabile a
  /// build-time con --dart-define=GOOGLE_SERVER_CLIENT_ID=...
  static const _googleServerClientId = String.fromEnvironment(
      'GOOGLE_SERVER_CLIENT_ID',
      defaultValue:
          '405846189224-r9b7dc6c7tsptai26em3rqfdfldgctqa.apps.googleusercontent.com');
  static bool _googleInit = false;

  /// Azure AD app registration (public client). Client ID di
  /// portal.azure.com → App registrations.
  static const _msClientId = String.fromEnvironment(
      'MICROSOFT_CLIENT_ID',
      defaultValue: '3f82ebec-6a9b-413c-bb14-d694167f4a8e');
  static const _msRedirect = 'sceriffoauth://oauth';
  final FlutterAppAuth _appAuth = FlutterAppAuth();

  String? _token;
  Map<String, dynamic>? _user;
  bool _busy = false;
  String? _error;

  bool get isLoggedIn => _token != null && _user != null;
  bool get busy => _busy;
  String? get error => _error;
  Map<String, dynamic>? get user => _user;
  String get displayName {
    final u = _user;
    if (u == null) return '';
    final fn = '${u['firstName'] ?? ''} ${u['lastName'] ?? ''}'.trim();
    return fn.isNotEmpty ? fn : '${u['username'] ?? ''}';
  }

  Future<void> init() async {
    final p = await SharedPreferences.getInstance();
    final token = p.getString(_kToken);
    _token = (token == null || token.isEmpty) ? null : token;
    final raw = p.getString(_kUser);
    if (raw != null) {
      try {
        final u = jsonDecode(raw);
        _user = (u is Map && u.isNotEmpty)
            ? Map<String, dynamic>.from(u)
            : null;
      } catch (_) {}
    }
    if (_token == null) _user = null;
    notifyListeners();
  }

  /// L'account API gira come processo Node standalone sulla porta
  /// 8090 dello stesso host dell'API download (baseUrl senza porta).
  Dio _dio() {
    final base = _settings.baseUrl;
    final uri = Uri.tryParse(base);
    final accountBase = (uri != null && uri.hasScheme)
        ? uri.replace(port: 8090).toString()
        : '$base:8090';
    return Dio(BaseOptions(
      baseUrl: accountBase,
      connectTimeout: const Duration(seconds: 15),
      receiveTimeout: const Duration(seconds: 30),
    ));
  }

  Options? get _auth =>
      _token == null ? null : Options(headers: {'Authorization': 'Bearer $_token'});

  Future<bool> _call(Future<Response> Function(Dio dio) fn) async {
    _busy = true;
    _error = null;
    notifyListeners();
    try {
      await fn(_dio());
      return true;
    } on DioException catch (e) {
      final data = e.response?.data;
      _error = data is Map && data['error'] != null
          ? data['error'].toString()
          : (e.message ?? 'Errore di rete');
      return false;
    } catch (e) {
      _error = e.toString();
      return false;
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<bool> register({
    required String firstName,
    required String lastName,
    required String birthDate,
    required String username,
    required String email,
    required String password,
    required String passwordConfirm,
  }) async {
    final ok = await _call((dio) => dio.post('/account/register', data: {
          'firstName': firstName,
          'lastName': lastName,
          'birthDate': birthDate,
          'username': username,
          'email': email,
          'password': password,
          'passwordConfirm': passwordConfirm,
        }));
    if (!ok) return false;
    // La risposta è già stata consumata da _call? No: _call non ritorna
    // i dati. Rifaccio la login per ottenere token+user.
    return login(usernameOrEmail: username, password: password);
  }

  Future<bool> login({
    required String usernameOrEmail,
    required String password,
  }) async {
    _busy = true;
    _error = null;
    notifyListeners();
    try {
      final r = await _dio().post<Map<String, dynamic>>(
        '/account/login',
        data: {
          'usernameOrEmail': usernameOrEmail,
          'password': password,
        },
      );
      final data = r.data ?? {};
      _token = data['token'] as String?;
      _user = data['user'] as Map<String, dynamic>?;
      final p = await SharedPreferences.getInstance();
      await p.setString(_kToken, _token ?? '');
      await p.setString(_kUser, jsonEncode(_user ?? {}));
      return isLoggedIn;
    } on DioException catch (e) {
      final d = e.response?.data;
      _error = d is Map && d['error'] != null
          ? d['error'].toString()
          : (e.message ?? 'Errore di rete');
      return false;
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  /// Login con Google: google_sign_in → ID token → backend verifica
  /// e crea/collega l'account Sceriffo Music.
  Future<bool> loginGoogle() async {
    if (_googleServerClientId.isEmpty) {
      _error = 'Login Google non configurato (manca web client ID)';
      notifyListeners();
      return false;
    }
    String? idToken;
    try {
      if (!_googleInit) {
        await GoogleSignIn.instance.initialize(
            serverClientId: _googleServerClientId);
        _googleInit = true;
      }
      final account = await GoogleSignIn.instance.authenticate();
      idToken = account.authentication.idToken;
    } on GoogleSignInException catch (e) {
      // Cancelled dall'utente: nessun errore da mostrare.
      if (e.code == GoogleSignInExceptionCode.canceled) return false;
      _error = 'Google Sign-In: ${e.description ?? e.code.name}';
      notifyListeners();
      return false;
    } catch (e) {
      _error = 'Google Sign-In: $e';
      notifyListeners();
      return false;
    }
    if (idToken == null) {
      _error = 'Google non ha restituito il token';
      notifyListeners();
      return false;
    }

    _busy = true;
    _error = null;
    notifyListeners();
    try {
      final r = await _dio().post<Map<String, dynamic>>(
        '/account/oauth/google',
        data: {'idToken': idToken},
      );
      final data = r.data ?? {};
      _token = data['token'] as String?;
      _user = data['user'] as Map<String, dynamic>?;
      final p = await SharedPreferences.getInstance();
      await p.setString(_kToken, _token ?? '');
      await p.setString(_kUser, jsonEncode(_user ?? {}));
      return isLoggedIn;
    } on DioException catch (e) {
      final d = e.response?.data;
      _error = d is Map && d['error'] != null
          ? d['error'].toString()
          : (e.message ?? 'Errore di rete');
      return false;
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  /// Login Microsoft: OAuth2 + PKCE diretto con Azure AD
  /// (public client, niente secret). L'app ottiene code+verifier e li
  /// manda al backend che scambia il code e valida l'identità.
  Future<bool> loginMicrosoft() async {
    if (_msClientId.isEmpty) {
      _error = 'Login Microsoft non configurato (manca client ID)';
      notifyListeners();
      return false;
    }
    late final AuthorizationResponse result;
    try {
      result = await _appAuth.authorize(
        AuthorizationRequest(
          _msClientId,
          _msRedirect,
          serviceConfiguration: AuthorizationServiceConfiguration(
            authorizationEndpoint:
                'https://login.microsoftonline.com/common/oauth2/v2.0/authorize',
            tokenEndpoint:
                'https://login.microsoftonline.com/common/oauth2/v2.0/token',
          ),
          issuer: 'https://login.microsoftonline.com/common/v2.0',
          scopes: const ['openid', 'profile', 'email'],
          promptValues: const ['select_account'],
        ),
      );
    } on FlutterAppAuthUserCancelledException {
      return false;
    } catch (e) {
      _error = 'Microsoft Sign-In: $e';
      notifyListeners();
      return false;
    }
    final code = result.authorizationCode;
    final verifier = result.codeVerifier;
    if (code == null || verifier == null) {
      _error = 'Microsoft non ha restituito il codice';
      notifyListeners();
      return false;
    }

    _busy = true;
    _error = null;
    notifyListeners();
    try {
      final r = await _dio().post<Map<String, dynamic>>(
        '/account/oauth/microsoft/exchange',
        data: {'code': code, 'codeVerifier': verifier},
      );
      final data = r.data ?? {};
      _token = data['token'] as String?;
      _user = data['user'] as Map<String, dynamic>?;
      final p = await SharedPreferences.getInstance();
      await p.setString(_kToken, _token ?? '');
      await p.setString(_kUser, jsonEncode(_user ?? {}));
      return isLoggedIn;
    } on DioException catch (e) {
      final d = e.response?.data;
      _error = d is Map && d['error'] != null
          ? d['error'].toString()
          : (e.message ?? 'Errore di rete');
      return false;
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<void> logout() async {
    try {
      await _dio().post('/account/logout', options: _auth);
    } catch (_) {}
    _token = null;
    _user = null;
    final p = await SharedPreferences.getInstance();
    await p.remove(_kToken);
    await p.remove(_kUser);
    notifyListeners();
  }

  // ---------- Sync playlist ----------

  /// Serializza le playlist locali in payload cloud:
  /// voci streaming complete + voci download come riferimento testuale.
  List<Map<String, dynamic>> buildPayload(
      List<Playlist> playlists, List<DownloadItem> downloads) {
    final byId = {for (final d in downloads) d.id: d};
    return playlists.map((p) {
      final entries = <Map<String, dynamic>>[];
      for (final id in p.trackIds) {
        final vid = Playlist.videoIdOf(id);
        if (vid != null) {
          final t = p.ytTrackOf(id);
          entries.add({
            'type': 'yt',
            'videoId': vid,
            'title': t?.title ?? '',
            'artist': t?.artist ?? '',
            'duration': t?.duration ?? '',
            'thumb': t?.thumb ?? '',
          });
        } else {
          final d = byId[id];
          entries.add({
            'type': 'local',
            'title': d?.fileName ?? d?.label ?? id,
            'artist': d?.label ?? '',
          });
        }
      }
      return {'id': p.id, 'name': p.name, 'entries': entries};
    }).toList();
  }

  /// Upload di tutte le playlist sul server.
  Future<String?> syncUpload(
      List<Playlist> playlists, List<DownloadItem> downloads) async {
    if (!isLoggedIn) return 'Account non collegato';
    _busy = true;
    _error = null;
    notifyListeners();
    try {
      final r = await _dio().put<Map<String, dynamic>>(
        '/account/playlists',
        data: {'playlists': buildPayload(playlists, downloads)},
        options: _auth,
      );
      final n = (r.data?['count'] as num?)?.toInt() ?? playlists.length;
      return 'Caricate $n playlist sul cloud';
    } on DioException catch (e) {
      final d = e.response?.data;
      return d is Map && d['error'] != null
          ? d['error'].toString()
          : (e.message ?? 'Errore di rete');
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  /// Download delle playlist dal server. Ritorna le playlist cloud;
  /// l'importazione vera e propria la fa la UI (serve PlaylistService).
  Future<List<Map<String, dynamic>>?> syncDownload() async {
    if (!isLoggedIn) return null;
    _busy = true;
    _error = null;
    notifyListeners();
    try {
      final r = await _dio().get<Map<String, dynamic>>(
        '/account/playlists',
        options: _auth,
      );
      final list = r.data?['playlists'];
      if (list is! List) return const [];
      return list.cast<Map<String, dynamic>>();
    } on DioException catch (e) {
      final d = e.response?.data;
      _error = d is Map && d['error'] != null
          ? d['error'].toString()
          : (e.message ?? 'Errore di rete');
      return null;
    } finally {
      _busy = false;
      notifyListeners();
    }
  }
}
