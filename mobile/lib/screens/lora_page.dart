import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:provider/provider.dart';

import '../lora_service.dart';

/// Pagina Lora: login Apple ID via WebView + diagnostica connessione
/// con l'API privata di Apple Music (amp-api).
class LoraPage extends StatefulWidget {
  const LoraPage({super.key});

  @override
  State<LoraPage> createState() => _LoraPageState();
}

class _LoraPageState extends State<LoraPage> {
  bool _showWeb = false;

  LoraService get _svc => context.read<LoraService>();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _svc.probe());
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Lora — Apple Music Sync'),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Riprova connessione',
            onPressed: () => _svc.probe(),
          ),
        ],
      ),
      body: _showWeb ? _buildWeb() : _buildHome(),
    );
  }

  Widget _buildWeb() {
    final svc = _svc;
    return Column(
      children: [
        Container(
          width: double.infinity,
          color: const Color(0xFF1C1C1E),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            children: [
              const Expanded(
                child: Text(
                  'Accedi con il tuo Apple ID qui sotto, poi premi "Fine".',
                  style: TextStyle(fontSize: 12, color: Colors.white70),
                ),
              ),
              TextButton(
                onPressed: () async {
                  await svc.probe();
                  if (mounted) setState(() => _showWeb = false);
                },
                child: const Text('Fine', style: TextStyle(color: Colors.white)),
              ),
            ],
          ),
        ),
        Expanded(
          child: InAppWebView(
            initialUrlRequest: URLRequest(url: WebUri(svcHomeUrl)),
            initialSettings: svc.settings,
            initialUserScripts: svc.initialUserScripts,
            onWebViewCreated: svc.onControllerCreated,
          ),
        ),
      ],
    );
  }

  // url home esposto per la pagina
  static const svcHomeUrl = 'https://music.apple.com';

  Widget _buildHome() {
    return ListenableBuilder(
      listenable: _svc,
      builder: (context, _) {
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          _svc.connected ? Icons.check_circle : Icons.error_outline,
                          color: _svc.connected ? Colors.green : Colors.orange,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _svc.status,
                            style: const TextStyle(
                                fontSize: 16, fontWeight: FontWeight.w600),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      'Lora aggiunge i brani scaricati alla tua libreria Apple Music '
                      'usando la sessione web (serve un abbonamento Apple Music attivo).',
                      style: TextStyle(fontSize: 12, color: Colors.white54),
                    ),
                    const SizedBox(height: 12),
                    FilledButton.icon(
                      onPressed: () => setState(() => _showWeb = true),
                      icon: const Icon(Icons.login),
                      label: Text(
                          _svc.connected ? 'Ricollegati' : 'Accedi con Apple ID'),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Diagnostica',
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      height: 220,
                      child: _svc.log.isEmpty
                          ? const Center(
                              child: Text(
                                  'Nessun dato — premi rinfresca o login',
                                  style: TextStyle(
                                      color: Colors.white38, fontSize: 12)),
                            )
                          : ListView.builder(
                              itemCount: _svc.log.length,
                              itemBuilder: (_, i) => Text(
                                _svc.log[i],
                                style: const TextStyle(
                                    fontSize: 11, fontFamily: 'monospace'),
                              ),
                            ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}
