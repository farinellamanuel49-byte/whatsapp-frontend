import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../player_service.dart';
import '../youtube_music_service.dart';

/// Home dello streaming YouTube Music: sezioni della pagina ufficiale
/// (classifiche, mood, generi, nuovi brani) lette via InnerTube browse.
/// Tap su un brano → streaming immediato; tap su un tile → sezione.
class StreamHomePage extends StatefulWidget {
  const StreamHomePage({super.key});

  @override
  State<StreamHomePage> createState() => _StreamHomePageState();
}

class _StreamHomePageState extends State<StreamHomePage> {
  List<YtSection> _sections = const [];
  bool _loading = true;
  String? _error;
  String? _playingId;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final yt = context.read<YouTubeMusicService>();
    setState(() {
      _loading = true;
      _error = null;
    });
    final sections = await yt.home();
    if (!mounted) return;
    setState(() {
      _loading = false;
      _sections = sections;
      _error = sections.isEmpty ? yt.lastError : null;
    });
  }

  Future<void> _play(YtTrack t) async {
    final yt = context.read<YouTubeMusicService>();
    final player = context.read<PlayerService>();
    setState(() => _playingId = t.videoId);
    final url = await yt.streamUrl(t.videoId);
    if (!mounted) return;
    setState(() => _playingId = null);
    if (url == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(yt.lastError.isNotEmpty
              ? yt.lastError
              : 'Stream non disponibile'),
        ),
      );
      return;
    }
    await player.playStream(t.videoId, '${t.title} — ${t.artist}', url);
  }

  void _openSection(YtTile tile) {
    final browseId = tile.playlistId != null ? 'VL${tile.playlistId}' : tile.browseId;
    if (browseId == null) return;
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => StreamSectionPage(
        title: tile.title,
        browseId: browseId,
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('YouTube Music'),
        actions: [
          IconButton(
            icon: const Icon(Icons.favorite_border),
            tooltip: 'I miei Mi piace',
            onPressed: () => Navigator.of(context).push(MaterialPageRoute(
              builder: (_) => const StreamSectionPage(
                title: 'Mi piace',
                browseId: 'VLLM',
              ),
            )),
          ),
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: _load,
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(_error!, textAlign: TextAlign.center),
                        const SizedBox(height: 12),
                        FilledButton(onPressed: _load, child: const Text('Riprova')),
                      ],
                    ),
                  ),
                )
              : RefreshIndicator(
                  onRefresh: _load,
                  child: ListView.builder(
                    padding: const EdgeInsets.all(12),
                    itemCount: _sections.length,
                    itemBuilder: (context, i) => _SectionView(
                      section: _sections[i],
                      playingId: _playingId,
                      onPlay: _play,
                      onTile: _openSection,
                    ),
                  ),
                ),
    );
  }
}

class _SectionView extends StatelessWidget {
  const _SectionView({
    required this.section,
    required this.playingId,
    required this.onPlay,
    required this.onTile,
  });
  final YtSection section;
  final String? playingId;
  final void Function(YtTrack) onPlay;
  final void Function(YtTile) onTile;

  @override
  Widget build(BuildContext context) {
    if (section.title.isEmpty &&
        section.tracks.isEmpty &&
        section.tiles.isEmpty) {
      return const SizedBox.shrink();
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (section.title.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 16, 4, 8),
            child: Text(
              section.title,
              style: const TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        if (section.tiles.isNotEmpty)
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: section.tiles
                .map((t) => ActionChip(
                      label: Text(t.title,
                          style: const TextStyle(fontSize: 12)),
                      onPressed: () => onTile(t),
                    ))
                .toList(),
          ),
        if (section.tracks.isNotEmpty)
          ...section.tracks.take(15).map((t) => ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: playingId == t.videoId
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.music_note, size: 20),
                title: Text(t.title,
                    maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text(
                  '${t.artist}${t.duration.isNotEmpty ? ' · ${t.duration}' : ''}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                onTap: () => onPlay(t),
              )),
        const SizedBox(height: 8),
      ],
    );
  }
}

/// Pagina di una sezione/playlist: lista di brani streamabili.
class StreamSectionPage extends StatefulWidget {
  const StreamSectionPage({
    super.key,
    required this.title,
    required this.browseId,
  });
  final String title;
  final String browseId;

  @override
  State<StreamSectionPage> createState() => _StreamSectionPageState();
}

class _StreamSectionPageState extends State<StreamSectionPage> {
  List<YtTrack> _tracks = const [];
  bool _loading = true;
  String? _error;
  String? _playingId;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final yt = context.read<YouTubeMusicService>();
    setState(() {
      _loading = true;
      _error = null;
    });
    final sections = await yt.browsePage(widget.browseId);
    if (!mounted) return;
    final tracks = <YtTrack>[];
    final seen = <String>{};
    for (final s in sections) {
      for (final t in s.tracks) {
        if (seen.add(t.videoId)) tracks.add(t);
      }
    }
    setState(() {
      _loading = false;
      _tracks = tracks;
      _error = tracks.isEmpty ? (yt.lastError.isEmpty ? 'Nessun brano' : yt.lastError) : null;
    });
  }

  Future<void> _play(YtTrack t) async {
    final yt = context.read<YouTubeMusicService>();
    final player = context.read<PlayerService>();
    setState(() => _playingId = t.videoId);
    final url = await yt.streamUrl(t.videoId);
    if (!mounted) return;
    setState(() => _playingId = null);
    if (url == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(yt.lastError.isNotEmpty ? yt.lastError : 'Stream non disponibile')),
      );
      return;
    }
    await player.playStream(t.videoId, '${t.title} — ${t.artist}', url);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(child: Text(_error!))
              : ListView.builder(
                  itemCount: _tracks.length,
                  itemBuilder: (context, i) {
                    final t = _tracks[i];
                    return ListTile(
                      dense: true,
                      leading: _playingId == t.videoId
                          ? const SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Text('${i + 1}',
                              style: const TextStyle(color: Colors.white38)),
                      title: Text(t.title,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: Text(
                        '${t.artist}${t.duration.isNotEmpty ? ' · ${t.duration}' : ''}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      onTap: () => _play(t),
                    );
                  },
                ),
    );
  }
}
