# WatchWall hub on launchd (Intel or Apple Silicon Mac mini)

Runs `watchwall-hub` (and its supervised Node Eufy bridge) as an always-on `launchd` job
labelled `com.watchwall.hub`. Build a release bundle with `scripts/package-hub-release.sh`
(default target `x86_64-apple-darwin`), copy/extract it on the host, then run `install.sh`.

```sh
# from the extracted bundle (or the repo after packaging)
./deploy/launchd/install.sh                 # per-user LaunchAgent
sudo ./deploy/launchd/install.sh --mode daemon --user <username>   # system LaunchDaemon
./deploy/launchd/install.sh --dry-run       # preview only
```

Requirements on the host: macOS 15+, Node.js 20+ (`brew install node`) for the Eufy bridge.
`--mode agent` refuses to run as root; run it as the login user without `sudo`.

`install.sh` installs `watchwall-hub-launcher.sh` from this directory as
`<prefix>/bin/watchwall-hub-launcher`; the plist runs that installed launcher.

## Agent vs Daemon

| | Agent (default) | Daemon (`--mode daemon`) |
| --- | --- | --- |
| Starts | At user login (domain `gui/<uid>`) | At boot (domain `system`) |
| Runs as | The logged-in user | `--user <username>` (not root) |
| Plist | `~/Library/LaunchAgents/com.watchwall.hub.plist` | `/Library/LaunchDaemons/com.watchwall.hub.plist` |
| Prefix | `~/.local/share/watchwall` | `/usr/local/opt/watchwall` |
| Config + data | `~/Library/Application Support/WatchWall` | `/usr/local/etc/watchwall` |
| Logs | `~/Library/Logs/WatchWall` | `/var/log/watchwall` |
| Needs | A GUI login session (use auto-login on a headless mini) | `sudo` |

Pick **Daemon** for an unattended mini that must come back after a reboot without anyone
logging in; pick **Agent** for the simplest setup.

All locations can be overridden with `--prefix`, `--config-dir`, `--log-dir`, `--plist-dir`.

### Directory ownership and shared directories

`install.sh` changes the mode (and, in daemon mode, the owner) only of directories it creates
itself, or that already contain its `.watchwall-managed` marker file. A pre-existing directory
you point it at (for example `/var/log`, `/usr/local/etc`, `~/Library/Logs`) keeps its
permissions and every unrelated file; no marker is written into it. In daemon mode, run as root,
the service user is given only `hub.env`, `rtsp-cameras.example.json`, `<config-dir>/data`
(`0700`) and the two `watchwall-hub.*.log` files (`0640`), plus the config/log directories when
they are WatchWall-managed. The prefix stays root-owned. A newly created `<config-dir>` is `0700`.

## Secrets and `hub.env`

- `install.sh` creates `<config-dir>/hub.env` (mode `0600`) from `hub.env.example` **only if it
  does not exist**, so upgrades keep your credentials. The plist contains no secrets, only the
  env-file path, hub path and `PATH`.
- `watchwall-hub-launcher` refuses to start if `hub.env` is group/other accessible, or if it is
  not owned by the user running the job. Fix with `chmod 600 "<config-dir>/hub.env"` and, in
  daemon mode, `sudo chown <username> "<config-dir>/hub.env"`.
- The file is `source`d by bash: single-quote values containing spaces or `$`.
- Fill in `EUFY_USERNAME` / `EUFY_PASSWORD` (use a dedicated secondary Eufy account).
- The hub binds `127.0.0.1:8791`. To serve the LAN or Tailscale, set
  `WATCHWALL_HUB_BIND=0.0.0.0:8791` **and** `WATCHWALL_AUTH_TOKEN` (`openssl rand -hex 32`);
  the hub refuses a non-loopback bind without a token.
- Wired RTSP cameras: copy `rtsp-cameras.example.json` to `rtsp-cameras.json` in the config dir,
  edit it, and uncomment `WATCHWALL_RTSP_CAMERAS_FILE` in `hub.env`.
- `<config-dir>/data` (mode `0700`) holds the SQLite store and the Eufy session.

## Operating

Use the domain for your mode: `gui/$(id -u)` (agent) or `system` (daemon; prefix with `sudo`).

```sh
launchctl print gui/$(id -u)/com.watchwall.hub            # status, PID, last exit code
launchctl kickstart -k gui/$(id -u)/com.watchwall.hub     # restart (apply hub.env changes)
launchctl bootout gui/$(id -u)/com.watchwall.hub          # stop + unload
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.watchwall.hub.plist   # load
curl -s http://127.0.0.1:8791/api/v1/health               # hub health (add -H "Authorization: Bearer <token>" if a token is set)
```

Logs: `<log-dir>/watchwall-hub.stdout.log` and `watchwall-hub.stderr.log` (tracing output goes to
stderr; tune with `RUST_LOG`). They are not rotated automatically; truncate or add a
`newsyslog` entry if they grow.

`launchd` restarts the hub if it exits (`KeepAlive`, 5 s throttle) and waits 15 s after `SIGTERM`
(`ExitTimeOut`). The launcher `exec`s the hub, so `launchd` tracks the hub's own PID.

## Upgrade

Build or download a new bundle and re-run the same `install.sh` command. It first stops the
running job (so `bridge/` is never deleted under a live `KeepAlive` job), replaces the binary,
launcher, bridge, and plist, keeps `hub.env`, then reloads the job.

## Uninstall

```sh
./deploy/launchd/uninstall.sh                       # remove job + prefix, keep config and logs
./deploy/launchd/uninstall.sh --purge-data          # ALSO delete WatchWall's hub.env, Eufy session, data, logs
sudo ./deploy/launchd/uninstall.sh --mode daemon
```

Uninstall never runs `rm -rf` on the prefix, config dir or log dir. It removes only WatchWall's
known files (`bin/watchwall-hub`, `bin/watchwall-hub-launcher`, `bridge/`, and with
`--purge-data`: `hub.env`, `rtsp-cameras*.json`, `data/`, `watchwall-hub.{stdout,stderr}.log`),
then removes each directory only if it is empty and carries the `.watchwall-managed` marker.
Unrelated files in shared directories such as `/var/log` are left untouched.
