import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../download_manager.dart';
import '../player_service.dart';
import '../youtube_music_service.dart';
import '../widgets/add_to_playlist.dart';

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

  Future<void> _play(YtTrack t, List<YtTrack> sectionTracks) async {
    final yt = context.read<YouTubeMusicService>();
    final player = context.read<PlayerService>();
    final tracks = sectionTracks.isEmpty ? [t] : sectionTracks;
    final i = tracks.indexWhere((e) => e.videoId == t.videoId);
    setState(() => _playingId = t.videoId);
    final ok = await player.playStreamQueue(
        tracks, i < 0 ? 0 : i, yt.streamUrl);
    if (!mounted) return;
    setState(() => _playingId = null);
    if (!ok) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(yt.lastError.isEmpty
            ? 'Stream non disponibile'
            : yt.lastError),
      ));
    }
  }

  /// Aggiunge il brano in streaming a una playlist (o ne crea una).
  void _addToPlaylist(YtTrack t) => addYtTrackToPlaylist(context, t);

  /// Download opzionale del brano (per l'ascolto offline).
  Future<void> _downloadTrack(YtTrack t) async {
    final dm = context.read<DownloadManager>();
    final query = t.artist.isNotEmpty ? '${t.artist} - ${t.title}' : t.title;
    try {
      await dm.start(query: query, audio: true);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Download avviato: $query')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Download fallito: $e')),
        );
      }
    }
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
                      onDownload: _downloadTrack,
                      onPlaylist: _addToPlaylist,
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
    required this.onDownload,
    required this.onPlaylist,
  });
  final YtSection section;
  final String? playingId;
  final void Function(YtTrack, List<YtTrack>) onPlay;
  final void Function(YtTile) onTile;
  final void Function(YtTrack) onDownload;
  final void Function(YtTrack) onPlaylist;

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
          SizedBox(
            height: 190,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: section.tiles.length,
              separatorBuilder: (_, __) => const SizedBox(width: 10),
              itemBuilder: (context, i) {
                final t = section.tiles[i];
                return _TileCard(tile: t, onTap: () => onTile(t));
              },
            ),
          ),
        if (section.tracks.isNotEmpty)
          ...section.tracks.take(15).map((t) => ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: SizedBox(
                    width: 44,
                    height: 44,
                    child: t.thumb.isNotEmpty
                        ? Image.network(t.thumb,
                            fit: BoxFit.cover,
                            errorBuilder: (_, __, ___) => _thumbPlaceholder())
                        : _thumbPlaceholder(),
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
                      onPressed: () => onPlaylist(t),
                    ),
                    IconButton(
                      icon: const Icon(Icons.download_outlined, size: 20),
                      tooltip: 'Scarica per offline',
                      onPressed: () => onDownload(t),
                    ),
                  ],
                ),
                onTap: () => onPlay(t, section.tracks),
              )),
        const SizedBox(height: 8),
      ],
    );
  }
}

Widget _thumbPlaceholder() => Container(
      color: const Color(0xFF1E2A2E),
      child: const Icon(Icons.music_note, color: Colors.white24, size: 20),
    );

/// Card stile YouTube Music: copertina quadrata + titolo + sottotitolo.
class _TileCard extends StatelessWidget {
  const _TileCard({required this.tile, required this.onTap});
  final YtTile tile;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 150,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: AspectRatio(
                aspectRatio: 1,
                child: tile.thumb.isNotEmpty
                    ? Image.network(tile.thumb,
                        fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) => _thumbPlaceholder())
                    : _thumbPlaceholder(),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              tile.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
            if (tile.subtitle.isNotEmpty)
              Text(
                tile.subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 11, color: Colors.white54),
              ),
          ],
        ),
      ),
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
    final i = _tracks.indexWhere((e) => e.videoId == t.videoId);
    setState(() => _playingId = t.videoId);
    final ok = await player.playStreamQueue(
        _tracks, i < 0 ? 0 : i, yt.streamUrl);
    if (!mounted) return;
    setState(() => _playingId = null);
    if (!ok) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(yt.lastError.isEmpty
            ? 'Stream non disponibile'
            : yt.lastError),
      ));
    }
  }

  /// Download opzionale del brano (per l'ascolto offline).
  Future<void> _download(YtTrack t) async {
    final dm = context.read<DownloadManager>();
    final query = t.artist.isNotEmpty ? '${t.artist} - ${t.title}' : t.title;
    try {
      await dm.start(query: query, audio: true);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Download avviato: $query')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Download fallito: $e')),
        );
      }
    }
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
                      contentPadding: EdgeInsets.zero,
                      leading: ClipRRect(
                        borderRadius: BorderRadius.circular(6),
                        child: SizedBox(
                          width: 44,
                          height: 44,
                          child: t.thumb.isNotEmpty
                              ? Image.network(t.thumb,
                                  fit: BoxFit.cover,
                                  errorBuilder: (_, __, ___) =>
                                      _thumbPlaceholder())
                              : _thumbPlaceholder(),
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
                            onPressed: () =>
                                addYtTrackToPlaylist(context, t),
                          ),
                          IconButton(
                            icon:
                                const Icon(Icons.download_outlined, size: 20),
                            tooltip: 'Scarica per offline',
                            onPressed: () => _download(t),
                          ),
                        ],
                      ),
                      onTap: () => _play(t),
                    );
                  },
                ),
    );
  }
}
