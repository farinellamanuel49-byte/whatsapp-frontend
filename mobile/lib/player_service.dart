import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

import 'youtube_music_service.dart';

/// Traccia pronta per la riproduzione: file locale oppure URL di streaming.
class LocalTrack {
  LocalTrack({required this.id, required this.title, this.filePath, this.uri,
      this.headers});
  final String id;
  final String title;
  final String? filePath;
  final String? uri;
  final Map<String, String>? headers;

  bool get isRemote => uri != null;
}

/// Voce di una coda mista: file locale ([filePath]) oppure brano
/// YouTube Music in streaming ([videoId], URL risolto lazy).
class QueueEntry {
  QueueEntry({
    required this.id,
    required this.title,
    this.filePath,
    this.videoId,
    this.thumb = '',
    this.headers,
  });
  final String id;
  final String title;
  final String? filePath;
  final String? videoId;
  final String thumb;
  final Map<String, String>? headers;

  bool get isStream => videoId != null;
}

/// Modalità ripetizione: come nei servizi di streaming.
enum RepeatMode { off, all, one }

/// Player audio per i brani scaricati. Supporta coda, shuffle e repeat.
/// Su iOS può convivere con MusicKit: quando parti Apple Music la coda
/// locale viene messa in pausa.
class PlayerService extends ChangeNotifier {
  final AudioPlayer player = AudioPlayer();

  PlayerService() {
    player.currentIndexStream.listen((i) {
      if (i != null && i != index) {
        index = i;
        notifyListeners();
      }
    });
    player.playerStateStream.listen((s) {
      if (s.processingState == ProcessingState.completed) {
        _onStreamEnded();
      }
    });
  }

  // --- Coda mista lazy (YouTube Music + file locali) ---
  // Le voci si caricano una alla volta: i brani streaming risolvono
  // l'URL solo quando tocca a loro, i file locali si aprono al volo.
  List<QueueEntry>? _streamQueue;
  int _streamIndex = -1;
  Future<String?> Function(String videoId)? _streamResolver;

  List<QueueEntry>? get streamQueue => _streamQueue;

  /// Voce di una coda mista: file locale oppure brano YT Music.
  static QueueEntry localEntry(String id, String title, String filePath) =>
      QueueEntry(id: id, title: title, filePath: filePath);

  static QueueEntry ytEntry(YtTrack t) => QueueEntry(
        id: t.videoId,
        title: '${t.title} — ${t.artist}',
        videoId: t.videoId,
        thumb: t.thumb,
        headers: _ytStreamHeaders,
      );

  /// Header per gli URL googlevideo: stesso User-Agent del client
  /// ANDROID usato per risolvere il flusso.
  static const _ytStreamHeaders = {
    'User-Agent':
        'com.google.android.youtube/20.10.38 (Linux; U; Android 11) gzip',
  };

  /// Riproduce in streaming una lista di brani YT Music con coda
  /// sequenziale. Ritorna true se la riproduzione è partita.
  /// [resolver] converte videoId → URL audio (es. ytMusic.streamUrl).
  Future<bool> playStreamQueue(
    List<YtTrack> tracks,
    int start,
    Future<String?> Function(String videoId) resolver,
  ) =>
      playSmartQueue(
          tracks.map(ytEntry).toList(), start: start, resolver: resolver);

  /// Riproduce una coda mista (file locali + streaming YT Music)
  /// con caricamento lazy delle voci. Ritorna true se è partito
  /// almeno un brano.
  Future<bool> playSmartQueue(
    List<QueueEntry> entries, {
    int start = 0,
    Future<String?> Function(String videoId)? resolver,
  }) async {
    if (entries.isEmpty) return false;
    _streamQueue = List.of(entries);
    _streamIndex = start.clamp(0, entries.length - 1);
    _streamResolver = resolver;
    return _playCurrentStream();
  }

  Future<bool> _playCurrentStream() async {
    final queue = _streamQueue;
    if (queue == null || _streamIndex < 0 || _streamIndex >= queue.length) {
      return false;
    }
    final e = queue[_streamIndex];
    final LocalTrack track;
    playbackError = null;
    if (e.filePath != null) {
      track = LocalTrack(id: e.id, title: e.title, filePath: e.filePath);
    } else {
      final resolver = _streamResolver;
      final vid = e.videoId;
      if (resolver == null || vid == null) return false;
      final url = await resolver(vid);
      if (url == null) {
        // Brano non risolvibile: salta al successivo
        return _skipStreamForward();
      }
      track = LocalTrack(
          id: e.id,
          title: e.title,
          uri: url,
          headers: e.headers ?? _ytStreamHeaders);
    }
    // Con coda lazy la ripetizione "tutto" la gestisce _onStreamEnded:
    // just_audio deve restare in LoopMode.off altrimenti riavvia il
    // singolo brano all'infinito. Solo "uno" usa il loop nativo.
    await player.setLoopMode(
        repeatMode == RepeatMode.one ? LoopMode.one : LoopMode.off);
    await playQueue([track], fromStream: true);
    // Se il caricamento è fallito (URL scaduto, 403, codec) salta
    // al brano successivo invece di restare in silenzio.
    if (playbackError != null) return _skipStreamForward();
    return true;
  }

  Future<bool> _skipStreamForward() async {
    final queue = _streamQueue;
    if (queue == null) return false;
    while (_streamIndex + 1 < queue.length) {
      _streamIndex++;
      if (await _playCurrentStream()) return true;
    }
    if (repeatMode == RepeatMode.all && queue.isNotEmpty) {
      _streamIndex = 0;
      return _playCurrentStream();
    }
    _streamQueue = null;
    _streamIndex = -1;
    return false;
  }

  Future<void> _onStreamEnded() async {
    final queue = _streamQueue;
    if (queue == null) return;
    if (_streamIndex + 1 < queue.length) {
      _streamIndex++;
      await _playCurrentStream();
    } else if (repeatMode == RepeatMode.all && queue.isNotEmpty) {
      _streamIndex = 0;
      await _playCurrentStream();
    } else {
      _streamQueue = null;
      _streamIndex = -1;
    }
  }

  List<LocalTrack> queue = const [];
  int index = -1;

  /// Ultimo errore di caricamento/riproduzione (PlayerException di
  /// just_audio). Viene mostrato in UI quando lo stream non parte.
  String? playbackError;

  RepeatMode repeatMode = RepeatMode.off;
  bool _shuffleEnabled = false;

  Stream<Duration> get positionStream => player.positionStream;
  Stream<Duration?> get durationStream => player.durationStream;
  Stream<PlayerState> get playerStateStream => player.playerStateStream;
  Stream<int?> get currentIndexStream => player.currentIndexStream;
  Stream<bool> get shuffleStream => player.shuffleModeEnabledStream;
  Stream<LoopMode> get loopModeStream => player.loopModeStream;

  bool get hasTrack => index >= 0 && index < queue.length;
  LocalTrack? get current => hasTrack ? queue[index] : null;

  Future<void> playQueue(List<LocalTrack> tracks,
      {int start = 0, bool fromStream = false}) async {
    if (tracks.isEmpty) return;
    if (!fromStream) {
      _streamQueue = null;
      _streamIndex = -1;
      _streamResolver = null;
    }
    playbackError = null;
    queue = List.of(tracks);
    try {
      await player.setAudioSources(
        tracks.map((t) => _sourceFor(t)).toList(),
        initialIndex: start.clamp(0, tracks.length - 1),
        initialPosition: Duration.zero,
      );
      index = start.clamp(0, tracks.length - 1);
      notifyListeners();
      await player.play();
    } catch (e) {
      playbackError = '$e';
      notifyListeners();
    }
  }

  AudioSource _sourceFor(LocalTrack t) {
    if (t.uri != null) {
      return AudioSource.uri(Uri.parse(t.uri!),
          tag: t.id, headers: t.headers);
    }
    return AudioSource.file(t.filePath!, tag: t.id);
  }

  /// Riproduce in streaming un URL remoto (es. YouTube Music).
  /// Accoda opzionalmente altri URL per la coda "a seguire".
  Future<void> playStream(String id, String title, String url,
      {List<LocalTrack>? upNext}) async {
    final tracks = <LocalTrack>[
      LocalTrack(id: id, title: title, uri: url),
      if (upNext != null) ...upNext,
    ];
    await playQueue(tracks);
  }

  Future<void> playAt(int i) async {
    if (i < 0 || i >= queue.length) return;
    index = i;
    await player.seek(Duration.zero, index: i);
    notifyListeners();
    await player.play();
  }

  Future<void> toggle() async {
    if (player.playing) {
      await player.pause();
    } else {
      await player.play();
    }
  }

  Future<void> next() async {
    // Coda lazy (YT Music / mista): la coda non è in just_audio,
    // si avanza un elemento alla volta.
    if (_streamQueue != null) {
      final q = _streamQueue!;
      if (_streamIndex + 1 < q.length) {
        _streamIndex++;
        await _playCurrentStream();
      } else if (repeatMode == RepeatMode.all && q.isNotEmpty) {
        _streamIndex = 0;
        await _playCurrentStream();
      }
      return;
    }
    if (!player.hasNext) return;
    await player.seekToNext();
  }

  Future<void> previous() async {
    if (_streamQueue != null) {
      if (player.position.inSeconds > 3) {
        await player.seek(Duration.zero);
        return;
      }
      if (_streamIndex > 0) {
        _streamIndex--;
        await _playCurrentStream();
      } else {
        await player.seek(Duration.zero);
      }
      return;
    }
    if (player.position.inSeconds > 3 || !player.hasPrevious) {
      await player.seek(Duration.zero);
      return;
    }
    await player.seekToPrevious();
  }

  /// Shuffle on/off sulle sorgenti correnti (come Spotify).
  Future<void> toggleShuffle() async {
    _shuffleEnabled = !_shuffleEnabled;
    await player.setShuffleModeEnabled(_shuffleEnabled);
    notifyListeners();
  }

  /// Cicla la modalità ripetizione: off → tutto → uno → off.
  Future<void> cycleRepeat() async {
    repeatMode = switch (repeatMode) {
      RepeatMode.off => RepeatMode.all,
      RepeatMode.all => RepeatMode.one,
      RepeatMode.one => RepeatMode.off,
    };
    // Se c'è una coda lazy attiva, "tutto" non va a just_audio
    // (riavvierebbe il singolo brano): lo gestisce _onStreamEnded.
    final streaming = _streamQueue != null;
    await player.setLoopMode(switch (repeatMode) {
      RepeatMode.off => LoopMode.off,
      RepeatMode.all => streaming ? LoopMode.off : LoopMode.all,
      RepeatMode.one => LoopMode.one,
    });
    notifyListeners();
  }

  Future<void> seek(Duration position) => player.seek(position);

  Future<void> stop() async {
    _streamQueue = null;
    _streamIndex = -1;
    _streamResolver = null;
    await player.stop();
    index = -1;
    queue = const [];
    repeatMode = RepeatMode.off;
    _shuffleEnabled = false;
    await player.setLoopMode(LoopMode.off);
    await player.setShuffleModeEnabled(false);
    notifyListeners();
  }

  @override
  void dispose() {
    player.dispose();
    super.dispose();
  }
}
