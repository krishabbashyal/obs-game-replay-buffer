# OBS Game-Aware Replay Buffer

An OBS Studio script for Windows that runs the replay buffer **only while you're gaming**.
It sorts every clip into a **folder named after the game** and keeps **game, Discord and mic audio on separate tracks**.

Press **Ctrl + Shift + S** after something cool happens, and the last 90 seconds land in `Videos\Clips\<Game>\`.

<p>
  <img src="docs/images/toast-start.png" width="330" alt="Replay buffer on toast">
  <img src="docs/images/toast-saved.png" width="330" alt="Clip saved toast">
</p>
<p>
  <img src="docs/images/toast-stop.png" width="330" alt="Replay buffer off toast">
  <img src="docs/images/toast-warn.png" width="330" alt="Replay buffer is off warning toast">
</p>

## Features

- **Starts and stops on its own.** The replay buffer starts when a game launches and stops 15 seconds after it closes, so nothing runs while you're on the desktop.
- **Detects games wherever they're installed:**
  - **By install location:** Steam, Epic, Xbox, EA, Ubisoft, Rockstar, Riot, GOG and Battle.net games are recognised instantly.
  - **By behaviour:** any program that is fullscreen and draws with DirectX, Vulkan or OpenGL for 5 seconds counts as a game, wherever it's installed. Games found this way are remembered, so next time they're picked up immediately, even in windowed mode.
  - **By hand:** add `Game.exe=Folder Name` for anything else.
  - Browsers, video players, Discord and similar apps are excluded, so a fullscreen YouTube video won't start the buffer.
- **A folder per game.** Clips are moved to `Clips\<Game>\`. The folder name comes from the launcher folder, the exe's product name, or your own name for it.
- **Separate audio tracks.** Edit your clips with game, voice chat and mic on their own tracks:

  | Track | Contents |
  |---|---|
  | 1 | Full mix (everything you hear + your mic). This is what normal video players play. |
  | 2 | Game only (follows whichever game is detected) |
  | 3 | Discord only |
  | 4 | Microphone only |

- **Spam-protected hotkey.** Mash Ctrl+Shift+S in excitement and you still get **one** clip. Repeat presses are ignored for 8 seconds by default.
- **On-screen toasts and sounds** for buffer on, buffer off and clip saved. The toast never takes focus from your game and clicks pass through it.
- **Points capture at the game.** The *Game Capture* source and *Game Audio* source follow the detected game, so borderless-windowed games work too.

## How it works

```mermaid
flowchart LR
    A[Every 2 s:<br/>scan running processes] --> B{Game running?}
    B -- "install path / exe list /<br/>remembered game" --> D[Point Game Capture +<br/>Game Audio at it]
    B -- "focused window fullscreen<br/>+ uses DirectX/Vulkan/OpenGL<br/>for 5 s" --> L[Remember game] --> D
    D --> E[Start replay buffer<br/>toast: buffer on]
    B -- "no game for 15 s" --> F[Stop replay buffer<br/>toast: buffer off]
    H[Ctrl+Shift+S] --> I{Within cooldown?}
    I -- yes --> X[Ignore]
    I -- no --> J[Save replay] --> K[Move to Clips/Game name/<br/>toast: clip saved]
```

## Requirements

- Windows 10 (version 2004 or newer) or Windows 11
- OBS Studio 30 or newer (tested on OBS 33)
- Nothing else: the toast helper is compiled with the C# compiler that ships with Windows

## Install

1. Download this repo (green **Code** button → **Download ZIP**, or `git clone`).
2. Open PowerShell in the folder and run:

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\install.ps1 -StartWithWindows
   ```

   This copies the script to `%APPDATA%\obs-studio\scripts`, builds `ClipToast.exe` next to it, and (with `-StartWithWindows`) makes OBS start minimized to the tray when you log in.
3. In OBS, open **Tools → Scripts → +** and choose `%APPDATA%\obs-studio\scripts\game_replay_buffer.lua`.

The first time it loads, the script creates three sources in your current scene and sets up the audio track routing:

![OBS sources and audio mixer after setup](docs/images/obs-sources-and-mixer.png)

To stop OBS starting with Windows: `.\install.ps1 -RemoveStartup`.

### Recommended OBS output settings

The script handles detection, saving and audio routing, but replay length and quality are OBS settings.
In **Settings → Output**, set *Output Mode* to **Advanced**, then:

| Where | Setting | Value |
|---|---|---|
| Recording | Audio Track | ✅ 1 ✅ 2 ✅ 3 ✅ 4 |
| Recording | Video Encoder | NVIDIA NVENC H.264 (or AMD/Intel hardware encoder) |
| Recording | Rate Control / CQ Level | CQP / 18 |
| Recording | Preset / Tuning | P5 / High Quality |
| Replay Buffer | Enable Replay Buffer | ✅ |
| Replay Buffer | Maximum Replay Time | 90 s |
| Replay Buffer | Maximum Memory | 2048 MB |
| Audio | Track 1–4 bitrate / name | 256 kbps / Full Mix, Game, Discord, Mic |
| Video | Output Resolution / FPS | Same as your monitor (e.g. 2560×1440) / 60 |

Then in **Settings → Hotkeys**, bind **"Save Replay (game clip)"** (the script's spam-protected hotkey; Ctrl+Shift+S by default).
Leave OBS's own "Save Replay" hotkey empty, or both will fire.

## Script settings

All of these are in **Tools → Scripts → game_replay_buffer.lua**:

| Setting | Default | What it does |
|---|---|---|
| Clips folder | `%USERPROFILE%\Videos\Clips` | Where per-game folders are created |
| Ignore repeat saves for | 8 s | Spam protection window for the save hotkey |
| Show on-screen toasts | on | Overlay toast in the top-right of the monitor you're using |
| Play sounds | on | Short Windows sound for each toast. You still hear it in exclusive-fullscreen games, where the toast can't draw on top. |
| Detect games anywhere | on | Fullscreen + 3D graphics detection |
| Game names | GTA 5 entries | `exe=Folder` lines; overrides every other name |
| Auto-detected games | (empty) | Games found by behaviour. Edit the name or delete a line to undo a wrong guess. |
| Never treat as game | wallpaper engine, … | Exe names that should never start the buffer |
| Seconds to wait after game closes | 15 | Grace period for games that restart themselves while loading |

Example result:

```
Videos\Clips\
├── GTA 5\
│   └── Replay 2026-11-27 21-04-11.mp4
├── Wardogs\
│   ├── Replay 2026-11-27 19-12-40.mp4
│   └── Replay 2026-11-27 19-30-02.mp4
└── Some Indie Game\
    └── Replay 2026-11-28 14-55-19.mp4
```

## Troubleshooting

- **OBS must be running.** It's a script inside OBS. Use `install.ps1 -StartWithWindows` so OBS is always waiting in the tray.
- **A game isn't detected.** Some anti-cheat systems block the graphics check. Add the game under *Game names* once (`GameName.exe=Game Name`).
- **Something that isn't a game starts the buffer.** Delete it from *Auto-detected games* and add its exe to *Never treat as game*.
- **No toast in a game.** Games in *exclusive* fullscreen draw over everything. Switch the game to borderless, or rely on the sound.
- **Game audio track is silent.** The game was probably started before OBS. It's picked up within 2 seconds; if not, restart the game with OBS running.
- **Logs.** Check **Tools → Scripts → Script Log** for lines like `Game detected: …` and `Clip saved to …`.

## Files

| File | Purpose |
|---|---|
| `game_replay_buffer.lua` | The OBS script (Lua, using LuaJIT FFI to call the Windows API) |
| `ClipToast.cs` | Source for the overlay toast helper (`ClipToast.exe`) |
| `install.ps1` | Copies files, builds the toast helper, optional start-with-Windows |

## License

MIT. See [LICENSE](LICENSE).
