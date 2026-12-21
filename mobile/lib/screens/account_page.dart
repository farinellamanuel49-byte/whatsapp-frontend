import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../account_service.dart';
import '../download_manager.dart';
import '../playlist_service.dart';
import '../youtube_music_service.dart';

/// Account Sceriffo Music: registrazione diretta (nome, cognome,
/// data di nascita ≥14 anni, username, email, password) e login.
/// Login social con OAuth2 pubblico e gratuito: Google attivo,
/// Microsoft/Facebook/X/LinkedIn in arrivo di credenziali.
/// Da qui si sincronizzano le playlist (nomi + brani) sul cloud.
class AccountPage extends StatefulWidget {
  const AccountPage({super.key});

  @override
  State<AccountPage> createState() => _AccountPageState();
}

class _AccountPageState extends State<AccountPage> {
  bool _registerMode = false;
  bool _obscure = true;
  bool _busy = false;

  final _loginUser = TextEditingController();
  final _loginPass = TextEditingController();

  final _firstName = TextEditingController();
  final _lastName = TextEditingController();
  final _username = TextEditingController();
  final _email = TextEditingController();
  final _birthDate = TextEditingController();
  final _password = TextEditingController();
  final _passwordConfirm = TextEditingController();

  @override
  void dispose() {
    for (final c in [
      _loginUser, _loginPass, _firstName, _lastName, _username,
      _email, _birthDate, _password, _passwordConfirm,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _pickBirthDate() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: DateTime(now.year - 18, now.month, now.day),
      firstDate: DateTime(1900),
      lastDate: now,
      helpText: 'Data di nascita (minimo 14 anni)',
    );
    if (picked != null) {
      _birthDate.text =
          '${picked.year}-${picked.month.toString().padLeft(2, '0')}-${picked.day.toString().padLeft(2, '0')}';
    }
  }

  Future<void> _submit() async {
    final acct = context.read<AccountService>();
    setState(() => _busy = true);
    bool ok;
    if (_registerMode) {
      ok = await acct.register(
        firstName: _firstName.text.trim(),
        lastName: _lastName.text.trim(),
        birthDate: _birthDate.text.trim(),
        username: _username.text.trim(),
        email: _email.text.trim(),
        password: _password.text,
        passwordConfirm: _passwordConfirm.text,
      );
    } else {
      ok = await acct.login(
        usernameOrEmail: _loginUser.text.trim(),
        password: _loginPass.text,
      );
    }
    if (!mounted) return;
    setState(() => _busy = false);
    if (!ok && acct.error != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(acct.error!)));
    }
  }

  Future<void> _loginMicrosoft() async {
    final acct = context.read<AccountService>();
    final ok = await acct.loginMicrosoft();
    if (!mounted) return;
    if (!ok && acct.error != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(acct.error!)));
    }
  }

  /// Login social via browser: apre il provider, il backend riporta
  /// l'esito via deep link sceriffo://auth (AccountService lo gestisce).
  Future<void> _social(String provider, String id) async {
    final acct = context.read<AccountService>();
    final ok = await acct.loginWithProvider(id);
    if (!mounted) return;
    if (!ok && acct.error != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(acct.error!)));
    } else if (ok) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('Completa il login con $provider nel browser')));
    }
  }

  Future<void> _loginGoogle() async {
    final acct = context.read<AccountService>();
    final ok = await acct.loginGoogle();
    if (!mounted) return;
    if (!ok && acct.error != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(acct.error!)));
    }
  }

  Future<void> _loginFacebook() async {
    final acct = context.read<AccountService>();
    final ok = await acct.loginFacebook();
    if (!mounted) return;
    if (!ok && acct.error != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(acct.error!)));
    }
  }

  Future<void> _syncUpload() async {
    final acct = context.read<AccountService>();
    final ps = context.read<PlaylistService>();
    final dm = context.read<DownloadManager>();
    final msg = await acct.syncUpload(ps.playlists, dm.items);
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg ?? 'Errore sync')));
  }

  Future<void> _syncDownload() async {
    final acct = context.read<AccountService>();
    final ps = context.read<PlaylistService>();
    final cloud = await acct.syncDownload();
    if (!mounted) return;
    if (cloud == null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(acct.error ?? 'Download playlist fallito')));
      return;
    }
    var imported = 0;
    var tracks = 0;
    for (final pl in cloud) {
      final id = '${pl['id'] ?? ''}';
      if (id.isEmpty) continue;
      final name = '${pl['name'] ?? 'Playlist'}';
      final ytTracks = <YtTrack>[];
      final entries = pl['entries'];
      if (entries is List) {
        for (final e in entries) {
          if (e is! Map) continue;
          if (e['type'] != 'yt') continue;
          final vid = '${e['videoId'] ?? ''}';
          if (vid.isEmpty) continue;
          ytTracks.add(YtTrack(
            videoId: vid,
            title: '${e['title'] ?? ''}',
            artist: '${e['artist'] ?? ''}',
            duration: '${e['duration'] ?? ''}',
            thumb: '${e['thumb'] ?? ''}',
          ));
        }
      }
      ps.importCloudPlaylist(id, name, ytTracks);
      imported++;
      tracks += ytTracks.length;
    }
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text('Importate $imported playlist ($tracks brani streaming)'),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final acct = context.watch<AccountService>();

    return Scaffold(
      appBar: AppBar(title: const Text('Account Sceriffo Music')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (!acct.isLoggedIn) ...[
            // Login social (placeholder: attivi quando il backend
            // avrà le credenziali OAuth di ogni provider)
            const Text('Accedi con',
                style: TextStyle(color: Colors.white54, fontSize: 13)),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                _SocialButton('Google', Icons.g_mobiledata, _loginGoogle),
                _SocialButton('Microsoft', Icons.window, _loginMicrosoft),
                _SocialButton('Facebook', Icons.facebook, _loginFacebook),
                _SocialButton('X', Icons.close, () => _social('X', 'x')),
                _SocialButton('LinkedIn', Icons.business, () => _social('LinkedIn', 'linkedin')),
              ],
            ),
            const SizedBox(height: 20),
            const Divider(),
            const SizedBox(height: 8),
            SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: false, label: Text('Accedi')),
                ButtonSegment(value: true, label: Text('Registrati')),
              ],
              selected: {_registerMode},
              onSelectionChanged: (s) =>
                  setState(() => _registerMode = s.first),
            ),
            const SizedBox(height: 16),
            if (_registerMode) ...[
              _field(_firstName, 'Nome'),
              _field(_lastName, 'Cognome'),
              _field(_username, 'Username (3-20 caratteri)'),
              _field(_email, 'Email', keyboard: TextInputType.emailAddress),
              InkWell(
                onTap: _pickBirthDate,
                child: InputDecorator(
                  decoration: const InputDecoration(
                    labelText: 'Data di nascita (minimo 14 anni)',
                  ),
                  child: Text(_birthDate.text.isEmpty
                      ? 'Seleziona'
                      : _birthDate.text),
                ),
              ),
              const SizedBox(height: 8),
            ] else
              _field(_loginUser, 'Username o email'),
            _field(_registerMode ? _password : _loginPass,
                'Password',
                obscure: _obscure,
                suffix: IconButton(
                  icon: Icon(
                      _obscure ? Icons.visibility_off : Icons.visibility,
                      size: 20),
                  onPressed: () => setState(() => _obscure = !_obscure),
                )),
            if (_registerMode)
              _field(_passwordConfirm, 'Conferma password', obscure: _obscure),
            const SizedBox(height: 16),
            FilledButton.icon(
              icon: _busy
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.login),
              label: Text(_registerMode ? 'Crea account' : 'Accedi'),
              onPressed: _busy ? null : _submit,
            ),
          ] else ...[
            Card(
              child: ListTile(
                leading: const CircleAvatar(
                  backgroundColor: Color(0xFF1E2A2E),
                  child: Icon(Icons.person, color: Color(0xFF4FE3C0)),
                ),
                title: Text(acct.displayName,
                    style: const TextStyle(fontWeight: FontWeight.w600)),
                subtitle: Text(
                  '${acct.user?['username'] ?? ''} · ${acct.user?['email'] ?? ''}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
            const SizedBox(height: 12),
            Card(
              child: Column(
                children: [
                  ListTile(
                    leading: const Icon(Icons.cloud_upload_outlined,
                        color: Color(0xFF4FE3C0)),
                    title: const Text('Carica playlist sul cloud'),
                    subtitle: const Text('Nomini e brani delle tue playlist'),
                    onTap: acct.busy ? null : _syncUpload,
                  ),
                  const Divider(height: 1),
                  ListTile(
                    leading: const Icon(Icons.cloud_download_outlined,
                        color: Color(0xFF4FE3C0)),
                    title: const Text('Scarica playlist dal cloud'),
                    subtitle: const Text('Ripristina le playlist su questo dispositivo'),
                    onTap: acct.busy ? null : _syncDownload,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              icon: const Icon(Icons.logout),
              label: const Text('Esci'),
              onPressed: acct.busy ? null : acct.logout,
            ),
          ],
        ],
      ),
    );
  }

  Widget _field(TextEditingController c, String label,
          {bool obscure = false, Widget? suffix, TextInputType? keyboard}) =>
      Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: TextField(
          controller: c,
          obscureText: obscure,
          keyboardType: keyboard,
          decoration: InputDecoration(
            labelText: label,
            suffixIcon: suffix,
          ),
        ),
      );
}

class _SocialButton extends StatelessWidget {
  const _SocialButton(this.label, this.icon, this.onTap);
  final String label;
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return ActionChip(
      avatar: Icon(icon, size: 18),
      label: Text(label),
      onPressed: onTap,
    );
  }
}
