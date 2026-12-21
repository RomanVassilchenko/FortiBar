<p align="center"><img src="docs/assets/icon.png" width="128" height="128" alt="FortiBar app icon: a white F with a green dot on a deep blue background"></p>

<h1 align="center">FortiBar</h1>
<p align="center">
  <img alt="macOS 13+" src="https://img.shields.io/badge/macOS-13%2B-blue">
  <img alt="Swift" src="https://img.shields.io/badge/Swift-5-orange">
  <img alt="License: GPL v3" src="https://img.shields.io/badge/license-GPLv3-green">
</p>

> **FortiBar** is a macOS menu bar FortiVPN client for several simultaneous tunnels (via [openfortivpn](https://github.com/adrienverge/openfortivpn)), with auto-reconnect and a CLI.
>
> It is inspired by and forked from [OpenFortiMac](https://github.com/rempairamore/OpenFortiMac) by [@rempairamore](https://github.com/rempairamore), and is released under the same GPL-3.0 license. Many thanks to the original author. This project is not affiliated with Fortinet.
>
> See [Attribution](#attribution) and [Upgrading from OpenFortiMac](#upgrading-from-openfortimac).

Connect with one click from the menu bar, run several tunnels side by side, reconnect automatically when one drops. Passwords are stored in the macOS Keychain. Website: [romanvassilchenko.github.io/FortiBar](https://romanvassilchenko.github.io/FortiBar/).

<img src="docs/assets/fortibar-panel-demo.gif" width="356" alt="Click the FortiBar menu bar icon, then Connect on a server: the panel shows Connecting and then Connected with the tunnel IP">

<p>
<img src="docs/assets/screenshot-servers.png" width="320" alt="Settings, Servers tab">
<img src="docs/assets/screenshot-general.png" width="320" alt="Settings, General tab">
<img src="docs/assets/screenshot-editor.png" width="320" alt="The server editor">
</p>

## Installation

### Homebrew (recommended)

```bash
brew trust romanvassilchenko/tap
brew install --cask romanvassilchenko/tap/fortibar
```

This installs FortiBar and [openfortivpn](https://formulae.brew.sh/formula/openfortivpn) from the [romanvassilchenko/homebrew-tap](https://github.com/RomanVassilchenko/homebrew-tap) tap and links the `fortibar` command. Homebrew asks you to trust third-party taps once, which is what the first line does. Update with `brew upgrade --cask fortibar`: Homebrew quits FortiBar (closing its tunnels) and opens the new version; servers with **Connect at launch** come back on their own.

### Download

1. Install openfortivpn: `brew install openfortivpn`
2. Download the latest `.dmg` from [Releases](https://github.com/RomanVassilchenko/FortiBar/releases/latest), open it and drag **FortiBar** to Applications.

### Build it yourself

Requires Xcode 26 or later.

```bash
brew install openfortivpn
git clone https://github.com/RomanVassilchenko/FortiBar.git
cd FortiBar
./build_dmg.sh        # produces FortiBar_vX.Y.Z.dmg
```

`build_dmg.sh` signs with an `Apple Development` certificate from your keychain (a free Apple ID is enough: Xcode → Settings → Accounts → Manage Certificates), else with one named `FortiBar Self-Signed`. Without either the app is signed ad hoc, and macOS asks for Keychain access again after every rebuild.

### First launch

Releases are signed with an Apple Development certificate and are not notarized by Apple, so macOS blocks the first launch. Open **System Settings → Privacy & Security**, scroll down and click **Open Anyway** next to the FortiBar message. This is needed only once.

### Allow openfortivpn to run as root

openfortivpn needs root to create the tunnel. On first launch FortiBar opens **Settings → Permission**: click **Set Up…** and enter your administrator password once. FortiBar then installs, owned by root:

- `/Library/PrivilegedHelperTools/com.romanvassilchenko.FortiBar/`: `fortibar-helper`, a short shell script, and a copy of openfortivpn with the Homebrew libraries it loads (OpenSSL), relinked to that folder;
- `/etc/sudoers.d/fortibar` (validated with `visudo`, read-only), one line that lets your user run the helper without a password:

```
YOUR_USERNAME ALL = (root) NOPASSWD: /Library/PrivilegedHelperTools/com.romanvassilchenko.FortiBar/fortibar-helper
```

sudo never runs openfortivpn, `route` or `kill` directly. The helper does four things and checks every argument itself:

- `connect`: starts its openfortivpn with the config FortiBar passes on stdin (the password never touches the disk). Only the keys FortiBar writes are accepted (`host`, `port`, `username`, `password`, `trusted-cert`), plus `--no-routes --no-dns`: openfortivpn options such as `--pppd-plugin` or `pinentry` would run any program as root. OpenSSL reads an empty, root-owned config and the system CA store instead of Homebrew's, which your user can change.
- `stop <pid>`: `SIGKILL`, only for that openfortivpn or a pppd it started, when it ignores Disconnect for 5 seconds (routes and DNS it set may then stay behind until the next connection).
- `route add|change|delete <IPv4 network> <pppN>`: static routes through the tunnel.
- `version`: the setup check.

Because the helper runs its own copy, upgrading openfortivpn with Homebrew does not change what runs as root: Settings → Permission shows **Update…** to install the new version. Versions before 1.9 used rules that ran openfortivpn, `route` and `kill` directly; they show **Update…** too, and connections wait for it. **Remove** in the same place deletes the helper and the rule.

> **Security note:** any process running as your user can still start and stop FortiBar's tunnels through the helper, but no longer run other code as root. Remove the permission if you stop using the app.

## Usage

Click the shield in the menu bar → **Settings** (⌘,) → **Servers** → add your VPN servers.

The menu bar icon follows the menu bar appearance like system icons: an outlined shield when disconnected, a checkmark when one tunnel is up, the number of tunnels when several are.

Click it to open the panel: a status card per tunnel (connection time, latency, tunnel IP, traffic with the current speed, **Disconnect** ⌘D), the server list (hover a server and click **Connect**; a server without a saved password opens its editor) and a footer with Add server, Settings, Log and Quit. Right-click the icon for a quick menu. FortiBar sends a notification on connect, disconnect and errors.

### Multiple connections

Turn on **Settings → General → Allow multiple connections at once** to run several tunnels side by side. When it is off (the default), connecting to a server drops the current one.

Only one tunnel should own the default route and DNS. In the server editor → **Advanced**:

- **Don't change routes or DNS** runs openfortivpn with `--no-routes --no-dns` (use it for secondary tunnels).
- **Static routes**: CIDRs, one per line, routed through this tunnel's ppp interface while it is up.
- **Connect at launch**: connect when FortiBar starts.
- **Reconnect automatically**: when the tunnel drops (network change, sleep, gateway timeout), retry after 2, 5, 10, 20, 30, then every 60 seconds until you disconnect. While offline it waits for the network; while the Mac sleeps (Power Nap included) it waits for the wake-up, then reconnects right away. Wrong credentials or a certificate error stop the retries. A drop that is fixed within 2 minutes stays quiet: the "VPN Disconnected" notification only comes if the tunnel is still not back by then, followed by "VPN Reconnected".

- **Health check host**: a host that only the tunnel reaches (an internal server, say). Leave it empty to ping the far end of the tunnel.

Quitting FortiBar (⌘Q, logout or `SIGTERM`) disconnects every tunnel first, so openfortivpn restores routes and DNS.

### Tunnel health

A tunnel can stay "connected" while it no longer carries traffic: after the Mac sleeps, or when Wi-Fi switches to another network. FortiBar pings each connected tunnel every 20 seconds: the server's **Health check host** if set, otherwise the far end of the tunnel or, if that does not answer, the DNS servers the gateway handed out, through the tunnel's own interface. The panel shows the latency; after three missed replies in a row it shows "not responding".

- With **Reconnect automatically** on, the tunnel is restarted at that point. Without it, FortiBar sends a notification and keeps watching.
- Data arriving through the tunnel counts as an answer: when replies are lost but at least 1 KB came in since the last check, the tunnel is not restarted.
- A tunnel that keeps going dead is restarted after a growing delay (2, 5, 10, 20, 30, then 60 seconds) instead of every time after 2 seconds; the count starts over after 10 quiet minutes.
- The check pauses while the Mac sleeps. After wake-up or a network change it runs within seconds and every 3 seconds for half a minute, so a dead tunnel is usually replaced within about 20 seconds instead of whenever openfortivpn notices. A tunnel waiting to reconnect retries right away on wake-up.
- A host that never answers (ICMP blocked, not reachable through the tunnel) switches the check off for that connection and logs why; the tunnel is only restarted if the host answered before. Pick another host in the server editor if that happens.

Turn it off in **Settings → General → Check tunnel health** (`fortibar settings --health-check off`).

### Statistics

**Settings → Statistics** shows the last seven days per server: time connected, number of interruptions (the tunnel dropped, or the health check stopped it), traffic received and sent, and a bar per day. The history is kept for 90 days in `stats.json` next to `config.json`; **Clear History…** deletes it.

### Command line

The app executable doubles as a command line tool. Homebrew links it as `fortibar`; with the DMG, open **Settings → General → Command Line Tool → Install…**. It links `fortibar` into `/opt/homebrew/bin`, or into `/usr/local/bin` (asking for your administrator password if needed), and never replaces a file that is not a link. Move FortiBar to Applications first: the link follows the app's location.

```bash
fortibar list                     # servers and their state
fortibar status [--json]          # active tunnels: time, IP, ppp interface, routes
fortibar connect office           # name, unique prefix or id; waits until up
fortibar disconnect office        # or: disconnect --all
fortibar logs -f                  # openfortivpn output

fortibar add "Branch" --host vpn.example.com --port 10443 --user me --password \
    --no-routes-dns --route 10.20.30.0/24
fortibar edit branch --add-route 10.40.0.0/16 --auto-connect --auto-reconnect
fortibar show branch
fortibar remove branch --yes      # also deletes the saved password
fortibar settings --allow-multiple on
fortibar permission update        # reinstall the root helper (admin dialog)
```

`fortibar help` lists every option. `connect` and `disconnect` run through the app (started in the background if needed), which owns the tunnels; the CLI talks to it over a Unix socket in `~/Library/Application Support/FortiBar` that only your user can open. `add`, `edit`, `remove`, `settings` and `permission` change the settings file, the Keychain or the root helper themselves and then tell the running app to reload. Passwords are read with `--password` (prompt) or `--password-stdin`, never from arguments.

Exit codes: `0` success, `1` the command failed (e.g. the tunnel did not come up), `2` usage error or unknown server, `3` FortiBar is not running or could not be started. `status` and `status --json` both exit `3` when the app is not running; `--json` still prints `{"running": false, "tunnels": []}`.

## Configuration

Servers and settings live in `~/Library/Application Support/FortiBar/config.json`, the log in `~/Library/Logs/FortiBar`. Edit them in Settings or by hand:

```json
{
    "servers": [
        {
            "id": "office-1",
            "name": "Office VPN",
            "host": "vpn.company.com",
            "port": 443,
            "username": "john.doe"
        }
    ],
    "openfortivpn_path": "/opt/homebrew/bin/openfortivpn"
}
```

Optional fields, written only when used:

| Field | Where | Meaning |
|-------|-------|---------|
| `allow_multiple_connections` | top level | Run several tunnels at once (default `false`) |
| `trusted_cert` | server | SHA-256 digest of the pinned gateway certificate (see below) |
| `no_routes_dns` | server | Pass `--no-routes --no-dns` (default `false`) |
| `static_routes` | server | CIDRs routed through the tunnel, e.g. `["10.20.30.0/24"]` |
| `auto_connect` | server | Connect when FortiBar starts (default `false`) |
| `auto_reconnect` | server | Reconnect when the tunnel drops (default `false`) |
| `health_check_host` | server | Host the health check pings through the tunnel (default: the tunnel's far end) |
| `health_check` | top level | Check tunnel health (default `true`; written only when `false`) |

Passwords are never stored in this file; they live in the Keychain.

### Certificate pinning

You do not need to fill in `trusted_cert`. When a gateway's certificate cannot be verified (self-signed or an internal CA), the first connection trusts it, saves its digest and connects. From then on only that certificate is accepted. To trust a renewed certificate, clear the field (server editor → Certificate, or `fortibar edit <server> --no-cert`); the next connection pins the new one.

## Troubleshooting

- **"openfortivpn not found"**: check the path in Settings → General against `which openfortivpn`.
- **"Administrator permission not set up"** or **"needs an update"**: the helper is missing or comes from an earlier version. Settings → Permission → **Set Up…** (or **Update…**). Setting it up needs the Xcode Command Line Tools (`xcode-select --install`), which Homebrew installs anyway.
- **"FortiBar is damaged" / "cannot be opened"**: see [First launch](#first-launch).
- **"Certificate error"**: the gateway presents a different certificate than the pinned one. If it was renewed, clear the server's Certificate field. Otherwise do not connect: someone may be intercepting the traffic.
- **Connection fails**: Settings → Log shows the openfortivpn output.

## Uninstall

With Homebrew:

```bash
brew uninstall --cask fortibar          # keeps the root helper, settings and logs
brew uninstall --cask --zap fortibar    # also deletes the helper and /etc/sudoers.d/fortibar (asks for your password), settings and logs
```

Manually:

1. Settings → Permission → **Remove** (deletes the helper and the sudo rule) and, if you installed it, Settings → General → Command Line Tool → **Remove**, then quit FortiBar.
2. `rm -rf /Applications/FortiBar.app ~/Library/Application\ Support/FortiBar ~/Library/Logs/FortiBar`
3. Delete the saved passwords in Keychain Access (service `com.romanvassilchenko.FortiBar.vpn`).

## Upgrading from OpenFortiMac

FortiBar has its own bundle identifier, so it installs next to OpenFortiMac. Quit OpenFortiMac and start FortiBar once; it migrates your data:

- **Servers and settings** move from `~/Library/Application Support/OpenFortiMac`.
- **Passwords** are copied to FortiBar's Keychain service and removed from the old one. If macOS asks whether FortiBar can use the old items, choose **Always Allow** (a refusal is retried on the next launch).
- **The sudo rule**: open Settings → Permission → **Update…**; one administrator prompt installs the helper and `/etc/sudoers.d/fortibar` and removes `/etc/sudoers.d/openfortimac`. A rule you wrote by hand (for example `/etc/sudoers.d/openfortivpn`) is left alone: delete it with `sudo rm`.
- **Launch at login** must be turned on again in FortiBar's Settings (remove OpenFortiMac from System Settings → General → Login Items).

Then delete `/Applications/OpenFortiMac.app`.

## Releasing

Bump `MARKETING_VERSION` in Xcode and add a `## vX.Y.Z` section to `CHANGELOG.md`. When `main` gets a version that has no tag yet, the [Release workflow](.github/workflows/release.yml) runs `./build_dmg.sh` to build a universal DMG signed with the "Apple Development" certificate, attests the build provenance, scans it on VirusTotal and publishes the `vX.Y.Z` release with the changelog section as notes, then updates the cask in [homebrew-tap](https://github.com/RomanVassilchenko/homebrew-tap) through a pull request that it merges once `brew style` and `brew audit` pass. Pushing a tag with a suffix (`v1.4.0-rc.1`) publishes a pre-release and skips Homebrew; pull requests only build the DMG.

Repository secrets: `SIGNING_CERT_P12`, `SIGNING_CERT_PASSWORD`, `VIRUSTOTAL_API_KEY`, `HOMEBREW_TAP_TOKEN` (fine-grained token with Contents and Pull requests write access to `homebrew-tap` only); variable `EXPECTED_TEAM_ID` (the Team ID of the signing certificate). Keep a backup of the `.p12` (`.signing/` in the main checkout, gitignored). The Apple Development certificate expires after a year: create a new one in Xcode, export it with the Apple WWDR G3 certificate and update the secrets. The Team ID stays the same, so Keychain access survives.

Tests: `xcodebuild test -project FortiBar.xcodeproj -scheme FortiBar -destination 'platform=macOS'`. The demo GIF is generated with `python3 scripts/make_panel_demo.py` (needs ffmpeg).

## Attribution

FortiBar is a fork of [OpenFortiMac](https://github.com/rempairamore/OpenFortiMac) by [@rempairamore](https://github.com/rempairamore). The original work is copyright its author and licensed under the GNU General Public License v3.0; this project is distributed under the same license (see [LICENSE](LICENSE)), and all original copyright and license notices are retained. FortiBar wraps [openfortivpn](https://github.com/adrienverge/openfortivpn) by Adrien Vergé. FortiBar is not affiliated with Fortinet.
