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
  <a href="#verification">Verification</a> ·
  <a href="docs/README.md">For developers</a>
</p>

---

**BeamJoy Overlay** extends [BeamJoy-Revived](https://github.com/foodcache3/BeamJoy-Revived) for BeamNG.drive and BeamMP. This repository stores only the overlay layer (`BeamJoyClient/` and `BeamJoyServer/`), automated tests, reproducible packaging tools, and safe local deployment scripts without vendoring the full upstream tree.

Integration branch: `development`, release branch: `main`. Agent rules live in [AGENTS.md](AGENTS.md); live task tracking lives in [GitHub Issues](https://github.com/regdoll01/beamjoy-overlay/issues).

## Game modes

| Mode | Overview |
| :--- | :--- |
| ⚽ **Football** | Car football: score goals, win matches and climb the leaderboard. |
| 🚚 **Escort** | Team-based cargo escort: protect the cargo or try to stop the opposing team. |
| 🏔️ **Avalanche** | Reach the finish while dodging falling obstacles. |

## Features

- Players create their own lobbies and join game sessions.
- Custom team and competitive modes built on top of BeamJoy-Revived.
- Reproducible packaging over a pinned upstream snapshot and safe local install/rollback.

## Verification

From the repository root:

```sh
python -B scripts/check.py
git diff --check
```

On Windows, also run the deployment fixture tests in PowerShell 7:

```powershell
pwsh -NoProfile -File .\tests\deploy_overlay_regression.ps1
```

## Documentation

- [Developer documentation index (Russian)](docs/README.md)
- [Workflow: branches, Issues, PRs, and `task.py`](docs/workflow.md)
- [File map and entry points](docs/FILE_MAP.md)
- [Upstream base and compatibility](docs/COMPATIBILITY.md)
- [Build guide](docs/BUILD.md) and [Local install and rollback](docs/DEPLOY.md)

---

<p align="center">
  Based on <a href="https://github.com/foodcache3/BeamJoy-Revived">BeamJoy-Revived</a> · <a href="LICENSE">GPL-3.0</a><br>
  Original authorship and licenses are preserved.
</p>
