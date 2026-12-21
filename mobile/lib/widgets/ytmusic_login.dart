import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../youtube_music_service.dart';

/// Login Google una tantum per YouTube Music: apre music.youtube.com in
/// una webview, l'utente effettua il login, poi salviamo il sapisid dai
/// cookie. I cookie restano nel CookieManager condiviso e la webview
/// nascosta li usa per tutte le chiamate InnerTube.
Future<void> showYTMusicLogin(BuildContext context,
    YouTubeMusicService service) {
  return showDialog<void>(
    context: context,
    builder: (_) => _YTMusicLoginDialog(service: service),
  );
}

class _YTMusicLoginDialog extends StatefulWidget {
  const _YTMusicLoginDialog({required this.service});
  final YouTubeMusicService service;

  @override
  State<_YTMusicLoginDialog> createState() => _YTMusicLoginDialogState();
}

class _YTMusicLoginDialogState extends State<_YTMusicLoginDialog> {
  bool _checking = false;
  String? _error;

  Future<void> _checkCookies() async {
    setState(() {
      _checking = true;
      _error = null;
    });
    final sapisid = await YouTubeMusicService.readSapisidFromCookies();
    if (!mounted) return;
    if (sapisid.isNotEmpty) {
      await widget.service.saveSession(sapisid);
      if (mounted) Navigator.of(context).pop();
      return;
    }
    setState(() {
      _checking = false;
      _error = 'Login non completato: completa l\'accesso Google e riprova.';
    });
  }

  @override
  Widget build(BuildContext context) {
    return Dialog.fullscreen(
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Collega Sceriffo Music'),
          actions: [
            TextButton(
              onPressed: _checking ? null : _checkCookies,
              child: const Text('Ho fatto il login'),
            ),
          ],
        ),
        body: Column(
          children: [
            if (_error != null)
              Padding(
                padding: const EdgeInsets.all(8),
                child: Text(_error!,
                    style: const TextStyle(color: Colors.redAccent)),
              ),
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Text(
                'Accedi con il tuo account Google. Al termine tocca '
                '"Ho fatto il login" in alto.',
                style: TextStyle(fontSize: 12, color: Colors.white70),
              ),
            ),
            Expanded(
              child: InAppWebView(
                initialUrlRequest: URLRequest(
                  url: WebUri('https://music.youtube.com'),
                ),
                initialSettings: InAppWebViewSettings(
                  javaScriptEnabled: true,
                  domStorageEnabled: true,
                  thirdPartyCookiesEnabled: true,
                ),
                onLoadStop: (c, url) async {
                  final u = url?.toString() ?? '';
                  if (u.startsWith('https://music.youtube.com') &&
                      !u.contains('ServiceLogin') &&
                      !u.contains('accounts.google')) {
                    // Possibile login completato: verifica i cookie.
                    await _checkCookies();
                  }
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
