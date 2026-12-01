# F1Tracker

A full-stack Formula 1 race tracker in Python. It shows timing, a track map, race control messages, weather, lap-time charts, standings and the calendar. It has three data sources, so it keeps working when one of them is locked.

> A badge in the header says **Live**, **Finished** or **Waiting for session**, because outside a session the page shows the last state F1 sent.

## Features

- **Timing tower:** position, gap, interval, last and best lap, tyre compound and age
- **Track map:** cars on a circuit outline built from live positions
- **Race control feed and weather:** flags, safety cars, penalties, temperatures, rain
- **Lap-time chart:** one line per driver, stored in SQLite
- **Standings and calendar:** current season, from Jolpica-F1
- **Status badge:** shows whether the session is live, finished, waiting or a replay
- **Replay mode:** play back a finished race from OpenF1 or a bundled snapshot

## Data sources

| Source | How to enable | Notes |
|---|---|---|
| F1 live timing stream (**experimental**) | `SOURCE=f1stream` | Free, no key. Unofficial and undocumented. It can break without notice, and F1's terms of use for a public site have not been checked. F1 refuses connections from cloud servers (403), so a cloud deployment needs the [home relay](#4-home-relay-for-the-f1-stream). |
| OpenF1 | default | Historical data is free. Live data needs a paid account. While a session is live, the free API is locked. |
| Snapshot replay | `USE_SNAPSHOT=1` or automatic fallback | Replays the bundled `snapshot.json.gz`. No network needed. |

Standings and the calendar come from [Jolpica-F1](https://github.com/jolpica/jolpica-f1), which needs no key.

## How it works

A background task reads the chosen source and keeps one shared in-memory state. It pushes that state to every browser over `/ws`. Laps are saved to SQLite for the charts.

With the default source, if OpenF1 refuses access, the app replays the latest completed race from OpenF1, and if that is refused too, the bundled snapshot. Once the app falls back, it stays on the replay until it restarts. With `SOURCE=f1stream`, while the stream has no live data (F1 unreachable or no session running) the app replays the bundled snapshot and switches back as soon as live timing arrives.

## Run locally

```bash
python3 -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt
SOURCE=f1stream uvicorn main:app
```

Open http://localhost:8000. Without `SOURCE`, the app uses OpenF1 (`POLL_SECONDS=20` avoids rate limits).

### Replay a past session

```bash
curl -s "https://api.openf1.org/v1/sessions?year=2025&session_name=Race"
REPLAY_SESSION=<session_key> REPLAY_SPEED=5 uvicorn main:app
```

## Snapshots

```bash
python3 snapshot.py              # from OpenF1: tyres, weather, race control, track outline
python3 snapshot_jolpica.py      # from Jolpica: positions, lap times, derived gaps
```

Both write `snapshot.json.gz` and overwrite the existing one. `snapshot.py` only works while OpenF1 allows access.

The track map uses `circuits/<circuit>.json` (for example `circuits/las-vegas.json`). If the current circuit has no file, the map stays empty. To add one:

```bash
python3 circuit_outline.py "Las Vegas"   # OpenF1 circuit_short_name; saves the fastest lap of the latest race there
```

The **Update latest race** GitHub Action (`.github/workflows/update-latest-race.yml`) does both every Monday at 12:00 UTC: it regenerates the snapshot when a newer race has finished, adds the circuit file if it is missing, and commits the result. Run it by hand from the Actions tab with **Run workflow**. On macOS with a python.org install, run `Install Certificates.command` once if you get an SSL certificate error.

## Configuration

| Variable | Default | Purpose |
|---|---|---|
| `SOURCE` | none | `f1stream` uses F1's live timing stream instead of OpenF1 |
| `USE_SNAPSHOT` | none | Replay the bundled snapshot without calling OpenF1 |
| `REPLAY_SESSION` | `latest` | Force replay of a specific OpenF1 session |
| `REPLAY_SPEED` | `5` | Replay speed multiplier |
| `REPLAY_FINAL` | none | Freeze the replay at the end of the race |
| `POLL_SECONDS` | `4` | Seconds between OpenF1 polls. Use 20 or more to avoid 429 errors. |
| `F1_PROXY` | none | SOCKS proxy for the F1 stream only, e.g. `socks5://172.30.0.1:1080` (the home relay) |
| `OPENF1_TOKEN` | none | Optional OpenF1 token for real-time data |
| `DB_PATH` | `f1.db` | SQLite file location. Falls back to `/tmp` if not writable. |

## API

| Endpoint | Description |
|---|---|
| `GET /health` | Status of the data source |
| `GET /api/state` | Current timing state |
| `GET /api/laps` | Stored lap times for a session |
| `GET /api/outline` | Track outline points |
| `GET /api/sessions` | Stored sessions |
| `GET /api/standings` | Driver standings |
| `GET /api/schedule` | Season calendar |
| `WS /ws` | Live state stream |

## Tests

```bash
pip install pytest
pytest tests
```

## Deploy

The app runs on an Oracle Cloud VM (Always Free works) with Docker. [Caddy](https://caddyserver.com) sits in front of it and gets an HTTPS certificate automatically. Everything for this is in [`deploy/oracle/`](deploy/oracle/).

### 1. Create the VM (Oracle Cloud console)

1. **Compute → Instances → Create instance.** Image **Ubuntu 24.04** or **Oracle Linux 9** (the default). Shape **VM.Standard.A1.Flex** (Ampere, 1 OCPU / 6 GB is plenty) or **VM.Standard.E2.1.Micro** if A1 has no capacity.
2. Under **Add SSH keys**, upload your public key or download the generated private key. Keep the private key; the deploy Action needs it.
3. Make sure **Assign a public IPv4 address** is on, then create the instance and note its public IP.
4. Open the instance's subnet → its **security list** → **Add ingress rules**: source `0.0.0.0/0`, TCP, destination ports `80,443`.

### 2. Install the app on the VM

```bash
ssh -i <private-key> ubuntu@<public-ip>   # on Oracle Linux the user is opc
curl -fsSL https://raw.githubusercontent.com/ksbn/F1-race-tracking-app/main/deploy/oracle/setup.sh | bash
```

The script installs Docker, opens ports 80 and 443 in the VM's own firewall (Oracle's images block them even when the security list allows them), adds 2 GB of swap if there is none, clones the repo to `/opt/f1tracker` and starts the stack. It prints the address, by default `https://<public-ip>.sslip.io`, which needs no domain of your own. To use your own domain, point its A record at the VM and run the script with `DOMAIN=f1.example.com` in front of `bash`.

App settings live in `/opt/f1tracker/deploy/oracle/.env` on the VM (see [`.env.example`](deploy/oracle/.env.example)); the default is `SOURCE=f1stream`. After editing it, run `sudo docker compose -f /opt/f1tracker/deploy/oracle/compose.yaml up -d`.

### 3. Deploy automatically from GitHub

The **Deploy to Oracle Cloud** Action ([`.github/workflows/deploy-oracle.yml`](.github/workflows/deploy-oracle.yml)) redeploys after every push to `main` and after each **Update latest race** run. Add these under **Settings → Secrets and variables → Actions**:

| Secret | Value |
|---|---|
| `ORACLE_HOST` | The VM's public IP |
| `ORACLE_SSH_KEY` | The full private key, including the `BEGIN` and `END` lines |
| `ORACLE_USER` | `opc` on Oracle Linux; optional on Ubuntu (defaults to `ubuntu`) |

Until `ORACLE_HOST` is set the Action skips the deploy. Lap history is kept in a Docker volume, so it survives restarts and redeploys. Keep a single instance, because state lives in memory.

Useful commands on the VM:

```bash
sudo docker compose -f /opt/f1tracker/deploy/oracle/compose.yaml logs -f     # logs
sudo docker compose -f /opt/f1tracker/deploy/oracle/compose.yaml restart app # restart
```

The plain `Dockerfile` also reads the `PORT` variable, so the app still runs on hosts like Railway.

### 4. Home relay for the F1 stream

F1 answers `403 Forbidden` to cloud servers, including Oracle's. The home relay sends only the F1 traffic through a computer at home: that computer keeps an SSH tunnel open to the VM, and the app uses the tunnel as a SOCKS proxy (`F1_PROXY`). Visitors still connect to the VM directly.

On a Mac at home, after `setup.sh` has run on the VM:

```bash
bash deploy/home-relay/install-macos.sh <public-ip> <private-key> opc
```

The script:
- creates a separate key, `~/.ssh/f1tracker_relay`, which the VM allows to open only this tunnel (no commands, no other ports)
- sets `SOURCE=f1stream` and `F1_PROXY` in the VM's `.env` and restarts the app
- installs a LaunchAgent that keeps the tunnel open, starts it at login and reconnects after sleep or network changes

Live timing works while that Mac is awake and online. When it is off, or no session is running, the site replays the latest race (labelled *Replay of latest race*) and switches to live timing by itself within about a minute of the relay connecting with a session on. So the Mac only has to be awake during sessions you want to follow live. In **System Settings → Battery** (or **Energy**), allow it to stay awake on power when the display is off. The relay log is `~/Library/Logs/f1tracker-relay.log`; `bash deploy/home-relay/uninstall-macos.sh` removes it.

On an always-on Linux machine (for example a Raspberry Pi), create the key and authorize it the same way the script does, then keep this command running with systemd:

```bash
ssh -N -i ~/.ssh/f1tracker_relay -o ExitOnForwardFailure=yes -o ServerAliveInterval=20 -R 172.30.0.1:1080 opc@<public-ip>
```

## Limitations

- The F1 live stream is unofficial and untested during a live race weekend. On a cloud server it only works while the home relay is online. Its field names follow open-source projects and may need fixes.
- Real-time OpenF1 data needs a paid account, and its free API locks while a session is live.
- Snapshots from Jolpica have no tyres, weather, race control or track map, and their gaps are derived from lap times.
- The replay clock is shared by all viewers and restarts when the app restarts.
- Single process only. Scaling out needs shared state, for example Redis pub/sub.

## License

MIT. See [LICENSE](LICENSE).
