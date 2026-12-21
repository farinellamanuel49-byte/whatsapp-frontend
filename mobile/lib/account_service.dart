import 'dart:convert';

import 'package:app_links/app_links.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_appauth/flutter_appauth.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import 'config.dart';
import 'download_manager.dart';
import 'playlist_service.dart';

/// Account Sceriffo Music: registrazione/login diretto + sync
/// playlist sul server (82.223.13.114/api/account). I login social
/// (Google, Microsoft, Facebook, X, Instagram, LinkedIn) saranno
/// attivi quando il backend avrà le credenziali OAuth configurate.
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

  /// Meta app (developers.facebook.com). App ID è pubblico, la secret
  /// resta solo sul backend.
  static const _fbAppId = String.fromEnvironment(
      'FACEBOOK_APP_ID', defaultValue: '');
  static const _fbRedirect =
      'https://farinellamanuel49-byte.github.io/whatsapp-frontend/fb-callback.html';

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
    _token = p.getString(_kToken);
    final raw = p.getString(_kUser);
    if (raw != null) {
      try {
        _user = jsonDecode(raw) as Map<String, dynamic>;
      } catch (_) {}
    }
    notifyListeners();

    // Deep link di ritorno dai login OAuth social:
    // il backend risponde sceriffo://auth?token=...&user={...}
    final appLinks = AppLinks();
    appLinks.uriLinkStream.listen(_handleAuthLink);
    final initial = await appLinks.getInitialLink();
    if (initial != null) _handleAuthLink(initial);
  }

  /// Login social via browser (Microsoft, Facebook, X, LinkedIn):
  /// apre /api/account/oauth/<provider>/start sul backend, che
  /// reindirizza al provider; al ritorno il backend ci rimanda qui
  /// con sceriffo://auth?token=... Il token arriva via deep link.
  Future<bool> loginWithProvider(String provider) async {
    final url = Uri.parse(
        '${_settings.baseUrl}/api/account/oauth/$provider/start');
    try {
      final ok = await launchUrl(url,
          mode: LaunchMode.externalApplication);
      if (!ok) {
        _error = 'Impossibile aprire il browser';
        notifyListeners();
        return false;
      }
      return true;
    } catch (e) {
      _error = 'Login $provider: $e';
      notifyListeners();
      return false;
    }
  }

  void _handleAuthLink(Uri uri) {
    if (uri.scheme != 'sceriffo' || uri.host != 'auth') return;
    final token = uri.queryParameters['token'];
    if (token == null || token.isEmpty) {
      final err = uri.queryParameters['error'];
      if (err != null && err.isNotEmpty) {
        _error = 'Login social fallito: $err';
        notifyListeners();
      }
      return;
    }
    try {
      final userRaw = uri.queryParameters['user'];
      _token = token;
      _user = userRaw != null
          ? jsonDecode(Uri.decodeComponent(userRaw)) as Map<String, dynamic>
          : {};
    } catch (_) {
      _error = 'Login social: risposta non valida';
      notifyListeners();
      return;
    }
    SharedPreferences.getInstance().then((p) async {
      await p.setString(_kToken, _token!);
      await p.setString(_kUser, jsonEncode(_user));
    });
    _error = null;
    notifyListeners();
  }

  Dio _dio() => Dio(BaseOptions(
        baseUrl: _settings.baseUrl,
        connectTimeout: const Duration(seconds: 15),
        receiveTimeout: const Duration(seconds: 30),
      ));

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
    final ok = await _call((dio) => dio.post('/api/account/register', data: {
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
        '/api/account/login',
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
        '/api/account/oauth/google',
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
        '/api/account/oauth/microsoft/exchange',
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

  /// Login Facebook: dialog OAuth di Meta nel browser. Il redirect
  /// deve essere HTTPS quindi passa dalla pagina bounce su GitHub
  /// Pages che riporta a sceriffoauth://oauth; il backend scambia il
  /// code con App Secret e legge il profilo Graph.
  Future<bool> loginFacebook() async {
    if (_fbAppId.isEmpty) {
      _error = 'Login Facebook non configurato (manca app ID)';
      notifyListeners();
      return false;
    }
    late final AuthorizationResponse result;
    try {
      result = await _appAuth.authorize(
        AuthorizationRequest(
          _fbAppId,
          _fbRedirect,
          serviceConfiguration: AuthorizationServiceConfiguration(
            authorizationEndpoint:
                'https://www.facebook.com/v21.0/dialog/oauth',
            // Mai usato: lo scambio code→token lo fa il backend.
            tokenEndpoint:
                'https://graph.facebook.com/v21.0/oauth/access_token',
          ),
          scopes: const ['public_profile', 'email'],
        ),
      );
    } on FlutterAppAuthUserCancelledException {
      return false;
    } catch (e) {
      _error = 'Facebook Sign-In: $e';
      notifyListeners();
      return false;
    }
    final code = result.authorizationCode;
    final verifier = result.codeVerifier;
    if (code == null) {
      _error = 'Facebook non ha restituito il codice';
      notifyListeners();
      return false;
    }

    _busy = true;
    _error = null;
    notifyListeners();
    try {
      final r = await _dio().post<Map<String, dynamic>>(
        '/api/account/oauth/facebook/exchange',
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
      await _dio().post('/api/account/logout', options: _auth);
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
        '/api/account/playlists',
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
        '/api/account/playlists',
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
