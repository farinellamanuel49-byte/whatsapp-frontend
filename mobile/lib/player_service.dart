import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

import 'youtube_music_service.dart';

/// Traccia pronta per la riproduzione: file locale oppure URL di streaming.
class LocalTrack {
  LocalTrack({required this.id, required this.title, this.filePath, this.uri});
  final String id;
  final String title;
  final String? filePath;
  final String? uri;

  bool get isRemote => uri != null;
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

  // --- Coda streaming lazy (YouTube Music) ---
  // Le URL googlevideo vengono risolte una alla volta: niente attesa
  // upfront per playlist lunghe.
  List<YtTrack>? _streamTracks;
  int _streamIndex = -1;
  Future<String?> Function(String videoId)? _streamResolver;

  List<YtTrack>? get streamQueue => _streamTracks;

  /// Riproduce in streaming una lista di brani con coda sequenziale.
  /// [resolver] converte videoId → URL audio (es. ytMusic.streamUrl).
  Future<void> playStreamQueue(
    List<YtTrack> tracks,
    int start,
    Future<String?> Function(String videoId) resolver,
  ) async {
    if (tracks.isEmpty) return;
    _streamTracks = List.of(tracks);
    _streamIndex = start.clamp(0, tracks.length - 1);
    _streamResolver = resolver;
    await _playCurrentStream();
  }

  Future<void> _playCurrentStream() async {
    final tracks = _streamTracks;
    final resolver = _streamResolver;
    if (tracks == null || resolver == null || _streamIndex < 0) return;
    final t = tracks[_streamIndex];
    final url = await resolver(t.videoId);
    if (url == null) {
      // Brano non riproducibile: salta al successivo
      if (_streamIndex + 1 < tracks.length) {
        _streamIndex++;
        await _playCurrentStream();
      }
      return;
    }
    final track = LocalTrack(
      id: t.videoId,
      title: '${t.title} — ${t.artist}',
      uri: url,
    );
    // Con coda streaming la ripetizione "tutto" la gestisce _onStreamEnded:
    // just_audio deve restare in LoopMode.off altrimenti riavvia il singolo
    // brano all'infinito. Solo "uno" usa il loop nativo.
    await player.setLoopMode(
        repeatMode == RepeatMode.one ? LoopMode.one : LoopMode.off);
    await playQueue([track], fromStream: true);
  }

  Future<void> _onStreamEnded() async {
    final tracks = _streamTracks;
    if (tracks == null || _streamResolver == null) return;
    if (_streamIndex + 1 < tracks.length) {
      _streamIndex++;
      await _playCurrentStream();
    } else if (repeatMode == RepeatMode.all) {
      _streamIndex = 0;
      await _playCurrentStream();
    } else {
      _streamTracks = null;
      _streamIndex = -1;
    }
  }

  List<LocalTrack> queue = const [];
  int index = -1;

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
      _streamTracks = null;
      _streamIndex = -1;
    }
    queue = List.of(tracks);
    await player.setAudioSources(
      tracks.map((t) => _sourceFor(t)).toList(),
      initialIndex: start.clamp(0, tracks.length - 1),
      initialPosition: Duration.zero,
    );
    index = start.clamp(0, tracks.length - 1);
    notifyListeners();
    await player.play();
  }

  AudioSource _sourceFor(LocalTrack t) {
    if (t.uri != null) {
      return AudioSource.uri(Uri.parse(t.uri!), tag: t.id);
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
    // Coda streaming YT Music: la coda non è in just_audio, si avanza lazy.
    if (_streamTracks != null && _streamResolver != null) {
      if (_streamIndex + 1 < _streamTracks!.length) {
        _streamIndex++;
        await _playCurrentStream();
      } else if (repeatMode == RepeatMode.all) {
        _streamIndex = 0;
        await _playCurrentStream();
      }
      return;
    }
    if (!player.hasNext) return;
    await player.seekToNext();
  }

  Future<void> previous() async {
    if (_streamTracks != null && _streamResolver != null) {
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
    // Se c'è una coda streaming attiva, "tutto" non va a just_audio
    // (riavvierebbe il singolo brano): lo gestisce _onStreamEnded.
    final streaming = _streamTracks != null;
    await player.setLoopMode(switch (repeatMode) {
      RepeatMode.off => LoopMode.off,
      RepeatMode.all => streaming ? LoopMode.off : LoopMode.all,
      RepeatMode.one => LoopMode.one,
    });
    notifyListeners();
  }

  Future<void> seek(Duration position) => player.seek(position);

  Future<void> stop() async {
    _streamTracks = null;
    _streamIndex = -1;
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
