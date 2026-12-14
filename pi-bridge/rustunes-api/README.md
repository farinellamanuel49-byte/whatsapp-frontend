# rustunes-api

Server HTTP (axum + tokio) che espone rustunes via Wi-Fi per inserire i
brani scaricati dall'app nella libreria Musica dell'iPhone.

## API

| Metodo | Path | Descrizione |
|---|---|---|
| GET | `/api/sync/health` | ok |
| GET | `/api/sync/devices` | device visibili su Wi-Fi (`rustunes --wifi device list --json`) |
| POST | `/api/sync/files/{name}` | upload file audio → `MUSIC_DIR/inbox/` |
| POST | `/api/sync` | avvia `rustunes --wifi push <inbox>` |
| GET | `/api/sync/progress` | WebSocket: eventi `status`/`start`/`log`/`done` |
| GET | `/api/sync/status` | ultimo stato del run |

Auth: `Authorization: Bearer $SYNC_TOKEN` ovunque (anche WS).

## Variabili d'ambiente

- `SYNC_TOKEN` — obbligatoria, token condiviso con l'app
- `MUSIC_DIR` — radice libreria (default `/home/pi/music`); upload in `MUSIC_DIR/inbox/`
- `IPHONE_ADDR` — opzionale, IP Wi-Fi iPhone (passa `--wifi-address`)
- `RUSTUNES_BIN` — default `/usr/local/bin/rustunes`
- `LISTEN_HOST`/`LISTEN_PORT` — default `0.0.0.0:8787`

## Deploy sul Raspberry Pi

### 1. Prerequisiti una tantum

```bash
sudo apt install usbmuxd ffmpeg libimobiledevice-utils
```

### 2. Pairing iPhone (una sola volta, via USB)

1. Collega l'iPhone al Pi via USB, "Affidati" sul telefono
2. Verifica: `idevice_id -l` deve mostrare l'UDID
3. Se la libreria Musica non è mai stata sincronizzata da nessun computer:
   `rustunes init` (prepara `iTunes_Control`)
4. Opzionale: abilita "Sincronizza questo iPhone via Wi-Fi" nel client
   Apple di riferimento, oppure lascia che rustunes trovi il telefono in
   Wi-Fi dopo il pairing (serve che sia sveglio la prima volta)

### 3. Installare rustunes

```bash
# se esiste binary release per aarch64:
# altrimenti da sorgente:
cargo install --git https://github.com/fbiba/rustunes --locked
# oppure in ~/.cargo/bin/rustunes
```

Test manuale:

```bash
rustunes --wifi device list
rustunes --wifi push /home/pi/music/inbox
```

### 4. Build e install del server

```bash
cd rustunes-api
cargo build --release
sudo cp rustunes-api /usr/local/bin/
sudo cp rustunes-api.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now rustunes-api
journalctl -u rustunes-api -f
```

### 5. App

Impostazioni → Sincronizzazione iPhone: URL `http://<pi>:8787`, token = SYNC_TOKEN.

## Note

- `push` non rimuove mai tracce; il journal rende i run incrementali
- L'iPhone deve essere sveglio la prima volta che lo contatta in Wi-Fi
- rustunes è Linux-only; verificare supporto aarch64 del binary o
  compilare sul Pi
