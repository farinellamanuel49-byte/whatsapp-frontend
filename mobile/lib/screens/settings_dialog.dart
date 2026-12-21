import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../account_service.dart';
import '../config.dart';
import '../screens/account_page.dart';
import '../widgets/ytmusic_login.dart';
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
  late final TextEditingController _sapisid;
  late bool _syncAuto;

  @override
  void initState() {
    super.initState();
    final s = context.read<Settings>();
    _baseUrl = TextEditingController(text: s.baseUrl);
    _syncUrl = TextEditingController(text: s.syncServerUrl);
    _syncToken = TextEditingController(text: s.syncToken);
    _sapisid = TextEditingController();
    _syncAuto = s.syncAutoUpload;
  }

  @override
  void dispose() {
    _baseUrl.dispose();
    _syncUrl.dispose();
    _syncToken.dispose();
    _sapisid.dispose();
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
    await showYTMusicLogin(context, yt);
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
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.person_outline,
                  color: Color(0xFF4FE3C0)),
              title: const Text('Account Sceriffo Music',
                  style: TextStyle(fontWeight: FontWeight.w600)),
              subtitle: const Text('Login e sincronizzazione playlist'),
              trailing: context.watch<AccountService>().isLoggedIn
                  ? const Icon(Icons.check_circle,
                      color: Colors.greenAccent, size: 20)
                  : null,
              onTap: () {
                Navigator.of(context).pop();
                Navigator.of(context, rootNavigator: true).push(
                  MaterialPageRoute(builder: (_) => const AccountPage()),
                );
              },
            ),
            const Divider(),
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
                child: Text('Sceriffo Music',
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
                      onPressed: _connectYouTubeMusic,
                      icon: const Icon(Icons.login, size: 18),
                      label: const Text('Collega account Google'),
                    ),
                    const SizedBox(height: 12),
                    const Divider(),
                    const SizedBox(height: 4),
                    const Text(
                      'Oppure incolla il cookie SAPISID (per stream/search):',
                      style: TextStyle(fontSize: 11, color: Colors.white54),
                    ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _sapisid,
                            obscureText: true,
                            decoration: const InputDecoration(
                              isDense: true,
                              hintText: 'SAPISID=...',
                              border: OutlineInputBorder(),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        FilledButton.tonal(
                          onPressed: () async {
                            final v = _sapisid.text.trim();
                            if (v.isEmpty) return;
                            // Accetta sia "SAPISID=xxx" sia il valore puro.
                            final value =
                                v.contains('=') ? v.split('=').sublist(1).join('=') : v;
                            await yt.saveSession(value);
                            if (context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(content: Text('Cookie salvato')),
                              );
                            }
                          },
                          child: const Text('Usa'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    const Text(
                      'Chrome → music.youtube.com → F12 → Application → Cookies → copia SAPISID. Vale per stream e ricerca (non per i like).',
                      style: TextStyle(fontSize: 10, color: Colors.white38),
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
