import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../download_manager.dart';
import '../player_service.dart';
import '../playlist_service.dart';
import '../youtube_music_service.dart';

/// Scheda "Playlist": crea e gestisce playlist di brani scaricati.
class PlaylistsPage extends StatelessWidget {
  const PlaylistsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final playlists = context.watch<PlaylistService>();

    return Scaffold(
      appBar: AppBar(
        title: const Text('Playlist'),
        actions: [
          IconButton(
            tooltip: 'Nuova playlist',
            icon: const Icon(Icons.add),
            onPressed: () => _createPlaylist(context),
          ),
        ],
      ),
      body: playlists.playlists.isEmpty
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.queue_music, size: 64, color: Colors.white24),
                  const SizedBox(height: 12),
                  const Text(
                    'Nessuna playlist.\nCrea la prima e aggiungi i brani scaricati.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.white54),
                  ),
                  const SizedBox(height: 16),
                  FilledButton.icon(
                    icon: const Icon(Icons.add),
                    label: const Text('Crea playlist'),
                    onPressed: () => _createPlaylist(context),
                  ),
                ],
              ),
            )
          : ListView.builder(
              padding: const EdgeInsets.all(12),
              itemCount: playlists.playlists.length,
              itemBuilder: (context, i) {
                final p = playlists.playlists[i];
                return Card(
                  margin: const EdgeInsets.only(bottom: 8),
                  child: ListTile(
                    leading: const Icon(Icons.queue_music,
                        color: Color(0xFF4FE3C0)),
                    title: Text(p.name,
                        style: const TextStyle(fontWeight: FontWeight.w600)),
                    subtitle: Text('${p.trackIds.length} brani'),
                    trailing: PopupMenuButton<String>(
                      onSelected: (v) async {
                        if (v == 'rename') {
                          await _renamePlaylist(context, p);
                        } else if (v == 'delete') {
                          await _deletePlaylist(context, p);
                        }
                      },
                      itemBuilder: (_) => const [
                        PopupMenuItem(value: 'rename', child: Text('Rinomina')),
                        PopupMenuItem(value: 'delete', child: Text('Elimina')),
                      ],
                    ),
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => PlaylistDetailPage(playlist: p),
                      ),
                    ),
                  ),
                );
              },
            ),
    );
  }

  Future<void> _createPlaylist(BuildContext context) async {
    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Nuova playlist'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'Nome playlist'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Annulla'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text),
            child: const Text('Crea'),
          ),
        ],
      ),
    );
    if (name != null) {
      context.read<PlaylistService>().create(name);
    }
  }

  Future<void> _renamePlaylist(
      BuildContext context, Playlist playlist) async {
    final controller = TextEditingController(text: playlist.name);
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Rinomina playlist'),
        content: TextField(controller: controller, autofocus: true),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Annulla'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text),
            child: const Text('Salva'),
          ),
        ],
      ),
    );
    if (name != null) {
      await context.read<PlaylistService>().rename(playlist, name);
    }
  }

  Future<void> _deletePlaylist(
      BuildContext context, Playlist playlist) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Eliminare "${playlist.name}"?'),
        content: const Text('I brani scaricati non verranno toccati.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Annulla'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Elimina'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await context.read<PlaylistService>().delete(playlist);
      if (context.mounted) Navigator.of(context).maybePop();
    }
  }
}

/// Una voce mostrata nel dettaglio playlist: download locale oppure
/// brano YouTube Music in streaming.
class _PlaylistEntry {
  _PlaylistEntry({
    required this.storageId,
    required this.title,
    required this.subtitle,
    this.thumb = '',
    this.download,
    this.yt,
  });
  final String storageId;
  final String title;
  final String subtitle;
  final String thumb;
  final DownloadItem? download;
  final YtTrack? yt;

  bool get isStream => yt != null;
}

/// Dettaglio di una playlist: brani (download + streaming),
/// riproduzione, shuffle, rimozione.
class PlaylistDetailPage extends StatelessWidget {
  const PlaylistDetailPage({super.key, required this.playlist});
  final Playlist playlist;

  /// Voci visibili nell'ordine della playlist. I download non più
  /// presenti vengono saltati (restano in coda come "stale").
  List<_PlaylistEntry> _entries(BuildContext context) {
    final dm = context.read<DownloadManager>();
    final out = <_PlaylistEntry>[];
    for (final id in playlist.trackIds) {
      final vid = Playlist.videoIdOf(id);
      if (vid != null) {
        final t = playlist.ytTrackOf(id);
        out.add(_PlaylistEntry(
          storageId: id,
          title: t?.title ?? 'Brano Sceriffo Music',
          subtitle: [
            if ((t?.artist ?? '').isNotEmpty) t!.artist,
            if ((t?.duration ?? '').isNotEmpty) t!.duration,
            'Streaming',
          ].join(' · '),
          thumb: t?.thumb ?? '',
          yt: t ??
              YtTrack(videoId: vid, title: 'Brano Sceriffo Music'),
        ));
      } else {
        final item = dm.items
            .where((e) => e.id == id && e.finished && e.filePath != null)
            .firstOrNull;
        if (item != null) {
          out.add(_PlaylistEntry(
            storageId: id,
            title: item.fileName ?? item.label,
            subtitle: '${item.label} · Download',
            download: item,
          ));
        }
      }
    }
    return out;
  }

  /// Voci come QueueEntry per la riproduzione lazy mista.
  List<QueueEntry> _queueEntries(List<_PlaylistEntry> entries) => entries
      .map((e) => e.yt != null
          ? PlayerService.ytEntry(e.yt!)
          : PlayerService.localEntry(
              e.storageId, e.title, e.download!.filePath!))
      .toList();

  Future<void> _playAll(BuildContext context,
      {bool shuffle = false, int? start}) async {
    final entries = _entries(context);
    if (entries.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Nessun brano disponibile in playlist.')),
      );
      return;
    }
    final player = context.read<PlayerService>();
    final hasStream = entries.any((e) => e.isStream);
    if (!hasStream) {
      // Solo file locali: coda completa in just_audio (seek/next reali).
      final tracks = entries
          .map((e) => LocalTrack(
                id: e.storageId,
                title: e.title,
                filePath: e.download!.filePath!,
              ))
          .toList();
      await player.playQueue(tracks, start: start ?? 0);
      if (shuffle) await player.toggleShuffle();
    } else {
      // Mista o solo streaming: caricamento lazy, URL risolti uno alla volta.
      final yt = context.read<YouTubeMusicService>();
      final ok = await player.playSmartQueue(
        _queueEntries(entries),
        start: start ?? 0,
        resolver: yt.streamUrl,
      );
      if (!ok && context.mounted) {
        final err = player.playbackError ??
            (yt.lastError.isEmpty
                ? 'Nessun brano riproducibile.'
                : yt.lastError);
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(err)));
        return;
      }
    }
    // Play-all torna alla lista; il play di un singolo brano no.
    if (context.mounted && start == null) {
      Navigator.of(context).maybePop();
    }
  }

  @override
  Widget build(BuildContext context) {
    context.watch<PlaylistService>(); // rebuild su modifiche playlist
    final entries = _entries(context);

    return Scaffold(
      appBar: AppBar(
        title: Text(playlist.name),
        actions: [
          IconButton(
            tooltip: 'Riproduci in ordine',
            icon: const Icon(Icons.play_arrow),
            onPressed: () => _playAll(context),
          ),
          IconButton(
            tooltip: 'Riproduci casuale',
            icon: const Icon(Icons.shuffle),
            onPressed: () => _playAll(context, shuffle: true),
          ),
        ],
      ),
      body: entries.isEmpty
          ? Center(
              child: Text(
                'Playlist vuota.\nAggiungi brani streaming dalle sezioni\nSceriffo Music o download dalla scheda Download.',
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white54),
              ),
            )
          : ReorderableListView.builder(
              padding: const EdgeInsets.all(12),
              itemCount: entries.length,
              onReorder: (oldI, newI) {
                final orderedIds = entries.map((e) => e.storageId).toList();
                if (newI > oldI) newI--;
                final moved = orderedIds.removeAt(oldI);
                orderedIds.insert(newI, moved);
                context
                    .read<PlaylistService>()
                    .reorderVisible(playlist, orderedIds);
              },
              itemBuilder: (context, i) {
                final e = entries[i];
                return Card(
                  key: ValueKey(e.storageId),
                  margin: const EdgeInsets.only(bottom: 6),
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: SizedBox(
                        width: 44,
                        height: 44,
                        child: e.thumb.isNotEmpty
                            ? Image.network(e.thumb,
                                fit: BoxFit.cover,
                                errorBuilder: (_, __, ___) => const Icon(
                                    Icons.music_note,
                                    color: Colors.white24,
                                    size: 20))
                            : Icon(
                                e.isStream
                                    ? Icons.stream
                                    : Icons.music_note,
                                color: const Color(0xFF4FE3C0),
                                size: 20,
                              ),
                      ),
                    ),
                    title: Text(e.title,
                        maxLines: 1, overflow: TextOverflow.ellipsis),
                    subtitle: Text(e.subtitle,
                        maxLines: 1,
                        style: const TextStyle(
                            fontSize: 11, color: Colors.white54)),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          icon: const Icon(Icons.play_arrow, size: 20),
                          onPressed: () => _playAll(context, start: i),
                        ),
                        IconButton(
                          icon: const Icon(Icons.remove_circle_outline,
                              size: 20, color: Colors.redAccent),
                          onPressed: () => context
                              .read<PlaylistService>()
                              .removeTrack(playlist, e.storageId),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
    );
  }
}
