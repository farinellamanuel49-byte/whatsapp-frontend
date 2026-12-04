import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../config.dart';
import '../youtube_music_service.dart';

/// Impostazioni: URL del proxy API e (iOS) token Apple Music.
Future<void> showSettingsDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (_) => const _SettingsDialog(),
  );
}

class _SettingsDialog extends StatefulWidget {
  const _SettingsDialog();

  @override
  State<_SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<_SettingsDialog> {
  late final TextEditingController _baseUrl;
  late final TextEditingController _syncUrl;
  late final TextEditingController _syncToken;
  late bool _syncAuto;
  bool _ytBusy = false;
  String? _ytCode;

  @override
  void initState() {
    super.initState();
    final s = context.read<Settings>();
    _baseUrl = TextEditingController(text: s.baseUrl);
    _syncUrl = TextEditingController(text: s.syncServerUrl);
    _syncToken = TextEditingController(text: s.syncToken);
    _syncAuto = s.syncAutoUpload;
  }

  @override
  void dispose() {
    _baseUrl.dispose();
    _syncUrl.dispose();
    _syncToken.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final s = context.read<Settings>();
    await s.setBaseUrl(_baseUrl.text);
    await s.saveSyncConfig(
      serverUrl: _syncUrl.text,
      token: _syncToken.text,
      autoUpload: _syncAuto,
    );
    if (mounted) Navigator.of(context).pop();
  }

  Future<void> _connectYouTubeMusic() async {
    final yt = context.read<YouTubeMusicService>();
    setState(() {
      _ytBusy = true;
      _ytCode = null;
    });
    try {
      final auth = await yt.beginConnect();
      if (!mounted) return;
      setState(() => _ytCode = auth.userCode);
      await launchUrl(Uri.parse(auth.verificationUrl),
          mode: LaunchMode.externalApplication);
      final ok = await yt.completeConnect(auth);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(ok
            ? 'YouTube Music collegato'
            : 'Connessione fallita: ${yt.lastError}'),
      ));
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Errore: $e')));
      }
    } finally {
      if (mounted) setState(() => _ytBusy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isIOS = Platform.isIOS;
    final isAndroid = context.read<YouTubeMusicService>().supported;
    return AlertDialog(
      title: const Text('Impostazioni'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _baseUrl,
              decoration: const InputDecoration(
                labelText: 'URL server API',
                hintText: 'http://192.168.1.10:8080',
              ),
              keyboardType: TextInputType.url,
            ),
            const SizedBox(height: 12),
            if (isIOS)
              const Padding(
                padding: EdgeInsets.only(bottom: 12),
                child: Text(
                  'Apple Music: usa la scheda Lora per collegare il tuo account.',
                  style: TextStyle(fontSize: 12, color: Colors.white54),
                ),
              ),
            if (isAndroid || isIOS) ...[
              const Divider(),
              const Align(
                alignment: Alignment.centerLeft,
                child: Text('YouTube Music',
                    style: TextStyle(fontWeight: FontWeight.w600)),
              ),
              const SizedBox(height: 8),
              Builder(builder: (context) {
                final yt = context.watch<YouTubeMusicService>();
                if (yt.configured) {
                  return Row(
                    children: [
                      const Icon(Icons.check_circle,
                          color: Colors.greenAccent, size: 20),
                      const SizedBox(width: 8),
                      const Expanded(
                        child: Text('Account Google collegato',
                            style: TextStyle(fontSize: 13)),
                      ),
                      TextButton(
                        onPressed: () => yt.disconnect(),
                        child: const Text('Scollega'),
                      ),
                    ],
                  );
                }
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    FilledButton.tonalIcon(
                      onPressed: _ytBusy ? null : _connectYouTubeMusic,
                      icon: _ytBusy
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.link, size: 18),
                      label: Text(_ytBusy
                          ? 'In attesa di autorizzazione…'
                          : 'Collega account Google'),
                    ),
                    if (_ytCode != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(
                          'Codice: $_ytCode — inseriscilo su google.com/device',
                          style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: Colors.amberAccent),
                        ),
                      ),
                    const SizedBox(height: 4),
                    const Text(
                      'Si apre google.com/device: inserisci il codice e '
                      'autorizza una volta sola. I brani scaricati verranno '
                      'aggiunti ai "Mi piace" di YouTube Music.',
                      style:
                          TextStyle(fontSize: 11, color: Colors.white54),
                    ),
                  ],
                );
              }),
            ],
            if (isIOS) ...[
            const Divider(),
            const Align(
              alignment: Alignment.centerLeft,
              child: Text('Sincronizzazione iPhone (server Pi)',
                  style: TextStyle(fontWeight: FontWeight.w600)),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _syncUrl,
              decoration: const InputDecoration(
                labelText: 'URL server sync',
                hintText: 'https://pi.example.com:8787',
              ),
              keyboardType: TextInputType.url,
            ),
            TextField(
              controller: _syncToken,
              decoration: const InputDecoration(
                labelText: 'Token sync',
                hintText: 'SYNC_TOKEN del Pi',
              ),
              obscureText: true,
            ),
            CheckboxListTile(
              value: _syncAuto,
              onChanged: (v) => setState(() => _syncAuto = v ?? true),
              title: const Text('Carica automaticamente i download',
                  style: TextStyle(fontSize: 14)),
              controlAffinity: ListTileControlAffinity.leading,
              contentPadding: EdgeInsets.zero,
            ),
            const Text(
              'I brani scaricati vengono caricati sul Pi e sincronizzati '
              'nella libreria Music dell\'iPhone via rustunes.',
              style: TextStyle(fontSize: 11, color: Colors.white54),
            ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Annulla'),
        ),
        FilledButton(onPressed: _save, child: const Text('Salva')),
      ],
    );
  }
}
