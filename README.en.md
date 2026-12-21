# BeamJoy Overlay

Game modes for [BeamJoy-Revived](https://github.com/foodcache3/BeamJoy-Revived) in BeamNG.drive and BeamMP: **Avalanche**, **Football**, and **Escort**. Players create lobbies and join sessions. See [CHANGELOG.md](CHANGELOG.md) for release changes.

## Install v0.1.0

1. Install **BeamJoy-Revived v2.0.1** on your BeamMP server. This overlay targets that upstream version.
2. Download `BeamJoy-Overlay.zip` for v0.1.0 from the [BeamJoy Overlay releases](https://github.com/regdoll01/beamjoy-overlay/releases) page. Extract it to a temporary directory.
3. Stop the server. Back up these three existing components under its `Resources` directory: `Client/BJ.zip`, `Server/BeamJoyServer/`, and `Server/BeamJoyServerHooks/`. Keep the backup outside the server directory.
4. Copy exactly those three components from the extracted archive into `Resources`, replacing the existing ones: `Client/BJ.zip`, `Server/BeamJoyServer/`, and `Server/BeamJoyServerHooks/`.
5. Start the server and connect with a client. In `Server.log` and `beamng.log`, find `BeamJoyServer loaded` and `BeamJoyClient loaded`. Both lines should contain `overlay v0.1.0` followed by the same 12-character build identifier.

To roll back, stop the server, restore those three components from the backup to their original locations, and start it again. There is no need to replace server data or configuration.

## Source checks

Run `python -B scripts/check.py` from the repository root. Source checks and tests do not replace in-game verification.

## Contact

Questions, feedback, or inquiries — Discord: `regdoll`.

Based on [BeamJoy-Revived](https://github.com/foodcache3/BeamJoy-Revived). Licensed under [GPL-3.0](LICENSE); original authorship is preserved.
