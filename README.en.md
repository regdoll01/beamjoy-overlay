<h1 align="center">BEAMJOY OVERLAY</h1>
<p align="center"><strong>More game modes. One BeamMP world.</strong></p>
<p align="center">
  <img alt="BeamMP" src="https://img.shields.io/badge/Platform-BeamMP-EE6B36?style=flat-square">
  <img alt="Lua and JavaScript" src="https://img.shields.io/badge/Code-Lua%20%2F%20JS-4356A5?style=flat-square">
  <a href="LICENSE"><img alt="GPL-3.0" src="https://img.shields.io/badge/License-GPL--3.0-238636?style=flat-square"></a>
</p>
<p align="center"><a href="README.md">Русский</a> · <strong>English</strong></p>
<p align="center">
  <a href="#game-modes">Game modes</a> ·
  <a href="#install">Install</a> ·
  <a href="#verification">Verification</a> ·
  <a href="#contact">Contact</a>
</p>

---

**BeamJoy Overlay** extends [BeamJoy-Revived](https://github.com/foodcache3/BeamJoy-Revived) for BeamNG.drive and BeamMP.

See [CHANGELOG.md](CHANGELOG.md) for release changes and [GitHub Issues](https://github.com/regdoll01/beamjoy-overlay/issues) for task tracking.

## Game modes

| Mode | Overview |
| :--- | :--- |
| ⚽&nbsp;<strong>Football</strong> | Car football: score goals, win matches and climb the leaderboard. |
| 🚚&nbsp;<strong>Escort</strong> | Team-based cargo escort: protect the cargo or try to stop the opposing team. |
| 🏔️&nbsp;<strong>Avalanche</strong> | Reach the finish while dodging falling obstacles. |
| 🚗&nbsp;<strong>Ghost Traffic</strong> | Shared multiplayer traffic: distant cars travel as lightweight ghosts and seamlessly promote to real physics vehicles from a shared pool near players. |

## Features

- Players create their own lobbies and join game sessions.
- Custom team and competitive modes built on top of BeamJoy-Revived.
- Hybrid Ghost Traffic system with configurable density, radius, and separate real-vehicle pool size.
- Reproducible packaging over a pinned upstream snapshot and safe local install/rollback.

## Install

1. Install **BeamJoy-Revived v2.3.0** on your BeamMP server. This overlay targets that upstream version.
2. Download `BeamJoy-Overlay.zip` from the latest release on the [BeamJoy Overlay releases](https://github.com/regdoll01/beamjoy-overlay/releases) page (optionally also `BeamJoy-Overlay.manifest.json` to verify the archive SHA-256). Extract `BeamJoy-Overlay.zip` to a temporary directory.
3. Stop the server. Back up these three existing components under its `Resources` directory: `Client/BJ.zip`, `Server/BeamJoyServer/`, and `Server/BeamJoyServerHooks/`. Keep the backup outside the server directory.
4. Copy exactly those three components from the extracted archive into `Resources`, replacing the existing ones: `Client/BJ.zip`, `Server/BeamJoyServer/`, and `Server/BeamJoyServerHooks/`.
5. Start the server and connect with a client. In `Server.log` and `beamng.log`, find `BeamJoyServer loaded` and `BeamJoyClient loaded`. Both lines should show the same `overlay` version followed by the same 12-character build identifier.

To roll back, stop the server, restore those three components from the backup to their original locations, and start it again. There is no need to replace server data or configuration.

## Verification

Run `python -B scripts/check.py` from the repository root. Source checks and tests do not replace in-game verification.

## Contact

Questions, feedback, or inquiries — Discord: `regdoll`.

---

<p align="center">
  Based on <a href="https://github.com/foodcache3/BeamJoy-Revived">BeamJoy-Revived</a> · <a href="LICENSE">GPL-3.0</a><br>
  Original authorship and licenses are preserved.
</p>
