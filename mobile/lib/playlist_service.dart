import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import 'youtube_music_service.dart';

/// Una playlist contiene gli id dei DownloadItem (solo brani scaricati)
/// più eventuali brani in streaming YouTube Music, salvati come
/// 'yt:<videoId>' in [trackIds] con i metadati in [ytMeta].
class Playlist {
  Playlist({required this.id, required this.name, List<String>? trackIds})
      : trackIds = trackIds ?? [];

  final String id;
  String name;
  final List<String> trackIds;

  /// Metadati dei brani streaming: videoId → {title, artist, duration, thumb}.
  final Map<String, Map<String, String>> ytMeta = {};

  /// Vero se [id] è un brano in streaming YouTube Music.
  static bool isStreamId(String id) => id.startsWith('yt:');

  static String streamId(String videoId) => 'yt:$videoId';

  /// videoId di una voce 'yt:...' (null se non è streaming).
  static String? videoIdOf(String id) =>
      isStreamId(id) ? id.substring(3) : null;

  /// Ricostruisce il YtTrack di una voce streaming, se i metadati ci sono.
  YtTrack? ytTrackOf(String id) {
    final vid = videoIdOf(id);
    if (vid == null) return null;
    final m = ytMeta[vid];
    if (m == null) return null;
    return YtTrack(
      videoId: vid,
      title: m['title'] ?? '',
      artist: m['artist'] ?? '',
      duration: m['duration'] ?? '',
      thumb: m['thumb'] ?? '',
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'trackIds': trackIds,
        'ytMeta': ytMeta,
      };

  factory Playlist.fromJson(Map<String, dynamic> j) {
    final p = Playlist(
      id: j['id'] as String,
      name: j['name'] as String? ?? 'Playlist',
      trackIds: (j['trackIds'] as List?)?.cast<String>() ?? [],
    );
    final meta = j['ytMeta'];
    if (meta is Map) {
      meta.forEach((k, v) {
        if (v is Map) {
          p.ytMeta['$k'] = v.map((a, b) => MapEntry('$a', '$b'));
        }
      });
    }
    return p;
  }
}

/// Gestisce playlist locali persistite in documents/playlists.json.
class PlaylistService extends ChangeNotifier {
  final List<Playlist> playlists = [];
  final _uuid = const Uuid();
  File? _file;
  Timer? _timer;

  Future<void> init() async {
    final docs = await getApplicationDocumentsDirectory();
    _file = File('${docs.path}${Platform.pathSeparator}playlists.json');
    try {
      final raw = await _file!.readAsString();
      final list = (jsonDecode(raw) as List).cast<Map<String, dynamic>>();
      playlists
        ..clear()
        ..addAll(list.map(Playlist.fromJson));
    } catch (_) {}
    notifyListeners();
  }

  void _persist() {
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 400), () async {
      try {
        await _file?.writeAsString(
            jsonEncode(playlists.map((p) => p.toJson()).toList()));
      } catch (_) {}
    });
  }

  Playlist create(String name) {
    final p = Playlist(id: _uuid.v4(), name: name.trim().isEmpty ? 'Playlist' : name.trim());
    playlists.add(p);
    notifyListeners();
    _persist();
    return p;
  }

  Future<void> rename(Playlist p, String name) async {
    p.name = name.trim().isEmpty ? p.name : name.trim();
    notifyListeners();
    _persist();
  }

  Future<void> delete(Playlist p) async {
    playlists.remove(p);
    notifyListeners();
    _persist();
  }

  void addTrack(Playlist p, String trackId) {
    if (p.trackIds.contains(trackId)) return;
    p.trackIds.add(trackId);
    notifyListeners();
    _persist();
  }

  /// Aggiunge un brano in streaming YouTube Music (con i suoi metadati).
  void addStreamTrack(Playlist p, YtTrack t) {
    final id = Playlist.streamId(t.videoId);
    if (p.trackIds.contains(id)) return;
    p.trackIds.add(id);
    p.ytMeta[t.videoId] = {
      'title': t.title,
      'artist': t.artist,
      'duration': t.duration,
      'thumb': t.thumb,
    };
    notifyListeners();
    _persist();
  }

  /// Importa una playlist dal cloud (Account Sceriffo Music):
  /// upsert per id, sostituisce le voci streaming con quelle cloud
  /// e mantiene i download locali esistenti.
  Playlist importCloudPlaylist(
      String id, String name, List<YtTrack> ytTracks) {
    var p = playlists.where((e) => e.id == id).firstOrNull;
    final isNew = p == null;
    p ??= Playlist(id: id, name: name.isEmpty ? 'Playlist' : name);
    if (isNew) playlists.add(p);
    p.name = name.isEmpty ? p.name : name;
    p.trackIds.removeWhere(Playlist.isStreamId);
    p.ytMeta.clear();
    for (final t in ytTracks) {
      final sid = Playlist.streamId(t.videoId);
      if (p.trackIds.contains(sid)) continue;
      p.trackIds.add(sid);
      p.ytMeta[t.videoId] = {
        'title': t.title,
        'artist': t.artist,
        'duration': t.duration,
        'thumb': t.thumb,
      };
    }
    notifyListeners();
    _persist();
    return p;
  }

  /// Vero se il brano (download o streaming) è in almeno una playlist.
  bool containsEntry(String trackId) =>
      playlists.any((p) => p.trackIds.contains(trackId));

  void removeTrack(Playlist p, String trackId) {
    p.trackIds.remove(trackId);
    notifyListeners();
    _persist();
  }

  /// Riordina la playlist dato l'ordine dei soli brani visibili
  /// (quelli ancora presenti tra i download). Gli id non più
  /// validi vengono mantenuti in coda.
  void reorderVisible(Playlist p, List<String> orderedVisibleIds) {
    final stale = p.trackIds
        .where((id) => !orderedVisibleIds.contains(id))
        .toList();
    p.trackIds
      ..clear()
      ..addAll(orderedVisibleIds)
      ..addAll(stale);
    notifyListeners();
    _persist();
  }

  /// Sposta un brano dentro la playlist (per riordino manuale).
  void moveTrack(Playlist p, int oldIndex, int newIndex) {
    if (newIndex > oldIndex) newIndex--;
    final id = p.trackIds.removeAt(oldIndex);
    p.trackIds.insert(newIndex.clamp(0, p.trackIds.length), id);
    notifyListeners();
    _persist();
  }

  /// True se il brano è in almeno una playlist.
  bool containsTrack(String trackId) =>
      playlists.any((p) => p.trackIds.contains(trackId));

  List<Playlist> playlistsOf(String trackId) =>
      playlists.where((p) => p.trackIds.contains(trackId)).toList();

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}
