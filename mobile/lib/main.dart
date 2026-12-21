import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'account_service.dart';
import 'api_client.dart';
import 'config.dart';
import 'download_manager.dart';
import 'lora_service.dart';
import 'player_service.dart';
import 'playlist_service.dart';
import 'screens/downloads_page.dart';
import 'screens/lora_page.dart';
import 'screens/playlists_page.dart';
import 'screens/search_page.dart';
import 'screens/stream_home_page.dart';
import 'sync_service.dart';
import 'widgets/player_bar.dart';
import 'widgets/ytmusic_webview.dart';
import 'youtube_music_service.dart';

/// Messenger globale: permette di mostrare SnackBar da callback senza
/// BuildContext (es. auto-sync a fine download).
final scaffoldMessengerKey = GlobalKey<ScaffoldMessengerState>();

void showAppSnack(String text, {bool isError = false}) {
  scaffoldMessengerKey.currentState?.showSnackBar(
    SnackBar(
      content: Text(text),
      duration: const Duration(seconds: 8),
      backgroundColor: isError ? Colors.red.shade900 : null,
    ),
  );
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final settings = Settings();
  await settings.load();

  final api = ApiClient(settings);
  final downloads = DownloadManager(api);
  final playlists = PlaylistService();
  final ytMusic = YouTubeMusicService();
  final sync = SyncService(settings);
  final lora = LoraService(sync);
  final account = AccountService(settings);

  // A fine download: upload al Pi (se configurato), poi sync store
  // musicali (YouTube Music Android / Apple Music iOS).
  downloads.onDone = (item) async {
    if (!item.audio || item.filePath == null) return;
    if (sync.configured && settings.syncAutoUpload) {
      try {
        await sync.uploadAndSync(item.filePath!, item.fileName ?? item.id);
      } catch (_) {
        // La sync Pi non deve mai bloccare il flusso principale.
      }
    }
    if (item.syncTerm.isEmpty) return;
    // Lora (sessione web Apple Music) è la via primaria: non richiede
    // Apple Developer account. Fallback: YouTube Music / API ufficiale.
    if (lora.connected) {
      try {
        await lora.syncQuery(item.syncTerm);
      } catch (_) {
        // La sync non deve mai bloccare il flusso principale.
      }
    } else if (ytMusic.supported && ytMusic.configured) {
      final ok = await ytMusic.syncQuery(item.syncTerm);
      final err = ytMusic.lastError;
      showAppSnack(
        ok
            ? 'Sceriffo Music: "${item.syncTerm}" aggiunto ai Mi piace'
            : 'Sceriffo Music: sync fallita — ${err.isEmpty ? 'errore sconosciuto' : err}',
        isError: !ok,
      );
    } else if (ytMusic.supported && !ytMusic.configured) {
      showAppSnack(
        'Sceriffo Music: account Google non collegato (Impostazioni)',
        isError: true,
      );
    }
  };

  await downloads.init();
  await playlists.init();
  await ytMusic.load();
  await account.init();

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: settings),
        Provider<ApiClient>.value(value: api),
        ChangeNotifierProvider.value(value: downloads),
        ChangeNotifierProvider.value(value: playlists),
        ChangeNotifierProvider.value(value: ytMusic),
        ChangeNotifierProvider.value(value: sync),
        ChangeNotifierProvider.value(value: lora),
        ChangeNotifierProvider.value(value: account),
        ChangeNotifierProvider(create: (_) => PlayerService()),
      ],
      child: const MusicDownloaderApp(),
    ),
  );
}

class MusicDownloaderApp extends StatelessWidget {
  const MusicDownloaderApp({super.key});

  @override
  Widget build(BuildContext context) {
    final isIOS = Platform.isIOS;
    return MaterialApp(
      title: 'Sceriffo Music',
      scaffoldMessengerKey: scaffoldMessengerKey,
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF2DD4A8),
          brightness: Brightness.dark,
          surface: const Color(0xFF0A1A1F),
        ),
        scaffoldBackgroundColor: const Color(0xFF0A1A1F),
        useMaterial3: true,
      ),
      home: _HomeShell(showAppleMusic: isIOS),
    );
  }
}

class _HomeShell extends StatefulWidget {
  const _HomeShell({required this.showAppleMusic});
  final bool showAppleMusic;

  @override
  State<_HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<_HomeShell> {
  int _tab = 0;

  @override
  Widget build(BuildContext context) {
    final ytSupported = context.read<YouTubeMusicService>().supported;
    final pages = <Widget>[
      if (ytSupported) const StreamHomePage(),
      const SearchPage(),
      const DownloadsPage(),
      const PlaylistsPage(),
      if (widget.showAppleMusic) const LoraPage(),
    ];

    final ytMusic = context.read<YouTubeMusicService>();

    return Scaffold(
      body: Stack(
        children: [
          Column(
            children: [
              Expanded(
                child: IndexedStack(index: _tab, children: pages),
              ),
              const PlayerBar(),
            ],
          ),
          // Webview nascosta per le chiamate InnerTube di YouTube Music:
          // mantiene i cookie Google sempre freschi.
          if (ytMusic.supported)
            YTMusicHiddenWebview(service: ytMusic),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: [
          if (ytSupported)
            const NavigationDestination(
              icon: Icon(Icons.home_outlined),
              label: 'Home',
            ),
          const NavigationDestination(
            icon: Icon(Icons.search),
            label: 'Cerca',
          ),
          const NavigationDestination(
            icon: Icon(Icons.download_done_outlined),
            label: 'Download',
          ),
          const NavigationDestination(
            icon: Icon(Icons.queue_music),
            label: 'Playlist',
          ),
          if (widget.showAppleMusic)
            const NavigationDestination(
              icon: Icon(Icons.sync_alt),
              label: 'Lora',
            ),
        ],
      ),
    );
  }
}
