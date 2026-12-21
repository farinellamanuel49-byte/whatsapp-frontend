import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../playlist_service.dart';
import '../youtube_music_service.dart';

/// Mostra il selettore playlist e aggiunge un brano YouTube Music
/// in streaming (con metadati: titolo, artista, copertina).
Future<void> addYtTrackToPlaylist(BuildContext context, YtTrack track) async {
  final svc = context.read<PlaylistService>();
  if (svc.playlists.isEmpty) {
    // Nessuna playlist: se ne crea una al volo.
    final created = await _createPlaylist(context);
    if (created == null || !context.mounted) return;
    svc.addStreamTrack(created, track);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Aggiunto a "${created.name}"')),
    );
    return;
  }
  final entryId = Playlist.streamId(track.videoId);
  final chosen = await showModalBottomSheet<Object>(
    context: context,
    builder: (ctx) => SafeArea(
      child: ListView(
        shrinkWrap: true,
        children: [
          const Padding(
            padding: EdgeInsets.all(16),
            child: Text('Aggiungi a playlist',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
          ),
          ListTile(
            leading: const Icon(Icons.add, color: Color(0xFF4FE3C0)),
            title: const Text('Nuova playlist'),
            onTap: () => Navigator.pop(ctx, '__new__'),
          ),
          const Divider(height: 1),
          ...svc.playlists.map(
            (p) => ListTile(
              leading: const Icon(Icons.queue_music,
                  color: Color(0xFF4FE3C0)),
              title: Text(p.name),
              subtitle: Text('${p.trackIds.length} brani'),
              trailing: p.trackIds.contains(entryId)
                  ? const Icon(Icons.check, color: Colors.green)
                  : null,
              onTap: () => Navigator.pop(ctx, p),
            ),
          ),
        ],
      ),
    ),
  );
  if (!context.mounted) return;
  if (chosen == '__new__') {
    final created = await _createPlaylist(context);
    if (created != null && context.mounted) {
      context.read<PlaylistService>().addStreamTrack(created, track);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Aggiunto a "${created.name}"')),
      );
    }
    return;
  }
  if (chosen is Playlist) {
    context.read<PlaylistService>().addStreamTrack(chosen, track);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Aggiunto a "${chosen.name}"')),
    );
  }
}

Future<Playlist?> _createPlaylist(BuildContext context) async {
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
  if (name == null || !context.mounted) return null;
  return context.read<PlaylistService>().create(name);
}
