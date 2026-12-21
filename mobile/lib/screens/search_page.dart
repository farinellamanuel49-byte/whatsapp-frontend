import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../api_client.dart';
import '../download_manager.dart';
import '../player_service.dart';
import '../screens/settings_dialog.dart';
import '../widgets/add_to_playlist.dart';
import '../youtube_music_service.dart';

/// Scheda "Cerca": ricerca per titolo o link diretto, poi avvia il download.
class SearchPage extends StatefulWidget {
  const SearchPage({super.key});

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  final _controller = TextEditingController();
  bool _urlMode = false;
  bool _streamMode = false;
  bool _audio = true;
  int _quality = 720;
  bool _busy = false;
  bool? _apiOnline;
  String? _message;
  bool _messageError = false;
  List<YtTrack> _streamResults = const [];
  bool _streamSearching = false;
  String? _streamPlayingId;

  @override
  void initState() {
    super.initState();
    _checkHealth();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _checkHealth() async {
    final api = context.read<ApiClient>();
    api.syncBaseUrl();
    final ok = await api.health();
    if (mounted) setState(() => _apiOnline = ok);
  }

  Future<void> _searchStream() async {
    final yt = context.read<YouTubeMusicService>();
    final q = _controller.text.trim();
    if (q.isEmpty || _streamSearching) return;
    setState(() {
      _streamSearching = true;
      _streamResults = const [];
      _message = null;
    });
    final results = await yt.searchTracks(q);
    if (!mounted) return;
    setState(() {
      _streamSearching = false;
      _streamResults = results;
      if (results.isEmpty) {
        _message = yt.lastError.isNotEmpty
            ? yt.lastError
            : 'Nessun brano trovato';
        _messageError = true;
      }
    });
  }

  Future<void> _playStream(YtTrack track) async {
    final yt = context.read<YouTubeMusicService>();
    final player = context.read<PlayerService>();
    final i = _streamResults.indexWhere((e) => e.videoId == track.videoId);
    setState(() => _streamPlayingId = track.videoId);
    final ok = await player.playStreamQueue(
        _streamResults, i < 0 ? 0 : i, yt.streamUrl);
    if (!mounted) return;
    setState(() => _streamPlayingId = null);
    if (!ok) {
      final err = player.playbackError ??
          (yt.lastError.isEmpty ? 'Stream non disponibile' : yt.lastError);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(err)));
    }
  }

  Future<void> _download() async {
    final value = _controller.text.trim();
    if (value.isEmpty) {
      setState(() {
        _message = 'Inserisci un titolo o un link.';
        _messageError = true;
      });
      return;
    }
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final dm = context.read<DownloadManager>();
      await dm.start(
        query: _urlMode ? null : value,
        url: _urlMode ? value : null,
        audio: _audio,
        quality: _audio ? 0 : _quality,
      );
      if (mounted) {
        setState(() {
          _message = 'Download avviato: $value';
          _messageError = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _message = e.toString();
          _messageError = true;
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Sceriffo Music'),
        actions: [
          IconButton(
            icon: const Icon(Icons.settings_outlined),
            onPressed: () => showSettingsDialog(context),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          Row(
            children: [
              _ModeChip(
                label: 'Ricerca',
                selected: !_urlMode && !_streamMode,
                onTap: () => setState(() {
                  _urlMode = false;
                  _streamMode = false;
                }),
              ),
              const SizedBox(width: 8),
              _ModeChip(
                label: 'Link diretto',
                selected: _urlMode,
                onTap: () => setState(() {
                  _urlMode = true;
                  _streamMode = false;
                }),
              ),
              if (context.watch<YouTubeMusicService>().supported)
                _ModeChip(
                  label: 'Stream Sceriffo Music',
                  selected: _streamMode,
                  onTap: () => setState(() {
                    _streamMode = true;
                    _urlMode = false;
                    _streamResults = const [];
                  }),
                ),
              const Spacer(),
              _HealthPill(
                online: _apiOnline,
                onRetry: _checkHealth,
              ),
            ],
          ),
          const SizedBox(height: 20),
          TextField(
            controller: _controller,
            decoration: InputDecoration(
              labelText: _urlMode ? 'Link (YouTube, Instagram, TikTok…)' : 'Titolo di ricerca',
              hintText: _urlMode
                  ? 'https://www.youtube.com/watch?v=…'
                  : 'es. Artist - Titolo',
              border: const OutlineInputBorder(),
              prefixIcon: const Icon(Icons.search),
            ),
            onSubmitted: (_) =>
                _streamMode ? _searchStream() : _download(),
          ),
          const SizedBox(height: 16),
          if (_streamMode) ...[
            FilledButton.icon(
              onPressed: _streamSearching ? null : _searchStream,
              icon: _streamSearching
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.play_arrow),
              label: const Text('Cerca su Sceriffo Music'),
            ),
            const SizedBox(height: 8),
            ..._streamResults.map((t) => Card(
                  margin: const EdgeInsets.symmetric(vertical: 4),
                  child: ListTile(
                    dense: true,
                    leading: ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: SizedBox(
                        width: 44,
                        height: 44,
                        child: _streamPlayingId == t.videoId
                            ? const Center(
                                child: SizedBox(
                                  width: 20,
                                  height: 20,
                                  child: CircularProgressIndicator(strokeWidth: 2),
                                ),
                              )
                            : t.thumb.isNotEmpty
                                ? Image.network(t.thumb,
                                    fit: BoxFit.cover,
                                    errorBuilder: (_, __, ___) =>
                                        const Icon(Icons.music_note, size: 20))
                                : const Icon(Icons.music_note, size: 20),
                      ),
                    ),
                    title: Text(t.title,
                        maxLines: 1, overflow: TextOverflow.ellipsis),
                    subtitle: Text(
                      '${t.artist}${t.duration.isNotEmpty ? ' · ${t.duration}' : ''}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          icon: const Icon(Icons.playlist_add, size: 20),
                          tooltip: 'Aggiungi a playlist',
                          onPressed: () => addYtTrackToPlaylist(context, t),
                        ),
                        IconButton(
                          icon: const Icon(Icons.download_outlined, size: 20),
                          tooltip: 'Scarica',
                          onPressed: () {
                            _controller.text = '${t.artist} - ${t.title}';
                            setState(() {
                              _streamMode = false;
                              _urlMode = false;
                              _audio = true;
                            });
                            _download();
                          },
                        ),
                      ],
                    ),
                    onTap: () => _playStream(t),
                  ),
                )),
          ] else
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment(value: true, label: Text('Audio')),
                  ButtonSegment(value: false, label: Text('Video')),
                ],
                selected: {_audio},
                onSelectionChanged: (s) => setState(() => _audio = s.first),
              ),
              if (!_audio)
                SegmentedButton<int>(
                  segments: const [
                    ButtonSegment(value: 360, label: Text('360p')),
                    ButtonSegment(value: 720, label: Text('720p')),
                    ButtonSegment(value: 1080, label: Text('1080p')),
                  ],
                  selected: {_quality},
                  onSelectionChanged: (s) => setState(() => _quality = s.first),
                ),
              FilledButton.icon(
                onPressed: _busy ? null : _download,
                icon: _busy
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.download),
                label: const Text('Scarica'),
              ),
            ],
          ),
          if (_message != null) ...[
            const SizedBox(height: 16),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: _messageError
                    ? Colors.red.withValues(alpha: .08)
                    : Colors.green.withValues(alpha: .08),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: _messageError
                      ? Colors.red.withValues(alpha: .3)
                      : Colors.green.withValues(alpha: .3),
                ),
              ),
              child: Text(
                _message!,
                style: TextStyle(
                  color: _messageError ? Colors.red.shade200 : Colors.green.shade200,
                  fontSize: 13,
                ),
              ),
            ),
          ],
          const SizedBox(height: 24),
          const Text(
            'I file vengono salvati nella app e sono riproducibili dalla scheda Download.\n'
            'Su iOS puoi anche riprodurre in streaming la tua libreria Apple Music.',
            style: TextStyle(color: Colors.white54, fontSize: 12.5, height: 1.5),
          ),
        ],
      ),
    );
  }
}

class _ModeChip extends StatelessWidget {
  const _ModeChip({required this.label, required this.selected, required this.onTap});
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return ChoiceChip(
      label: Text(label),
      selected: selected,
      onSelected: (_) => onTap(),
    );
  }
}

class _HealthPill extends StatelessWidget {
  const _HealthPill({required this.online, required this.onRetry});
  final bool? online;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final (label, color) = switch (online) {
      true => ('API online', Colors.green),
      false => ('API offline', Colors.red),
      null => ('verifica…', Colors.orange),
    };
    return ActionChip(
      avatar: Icon(Icons.circle, size: 10, color: color),
      label: Text(label, style: const TextStyle(fontSize: 12)),
      onPressed: onRetry,
    );
  }
}
