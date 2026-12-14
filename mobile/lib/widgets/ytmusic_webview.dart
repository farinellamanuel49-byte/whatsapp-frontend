import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../youtube_music_service.dart';

/// Webview nascosta sempre attiva su music.youtube.com: le chiamate
/// InnerTube del servizio partono da qui così i cookie di sessione
/// Google sono allegati automaticamente (e si rinnovano da soli).
class YTMusicHiddenWebview extends StatelessWidget {
  const YTMusicHiddenWebview({super.key, required this.service});

  final YouTubeMusicService service;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 1,
      height: 1,
      child: IgnorePointer(
        child: InAppWebView(
          initialUrlRequest: URLRequest(
            url: WebUri('https://music.youtube.com'),
          ),
          initialSettings: InAppWebViewSettings(
            javaScriptEnabled: true,
            domStorageEnabled: true,
            thirdPartyCookiesEnabled: true,
            transparentBackground: true,
          ),
          onWebViewCreated: (c) => service.attachController(c),
          onLoadStop: (c, url) {
            c.evaluateJavascript(
              source:
                  "window.flutter_inappwebview.callHandler('ytmPageReady')",
            );
          },
        ),
      ),
    );
  }
}
