English | [中文](README.md)

FreeCam — Free Camera Unlock Mod for a Certain Anime-Style Game
===============================================================

> **AI-authored notice:** All code and documentation in this project were written entirely by AI. For learning and entertainment use only; use at your own risk.

Adds a freely movable camera to a third-person anime-style game.
Client-side only; it does not modify the game files themselves.

Requires UE4SS (Lua scripting environment). UE4SS fork used for testing:
https://github.com/Yoshino-Loli/RE-UE4SS-SNOWBREAK

Installation
------------
1. Make sure UE4SS is installed and this directory exists:
   <GameDir>\Game\Binaries\Win64\ue4ss\Mods\
2. Copy the whole FreeCam folder into the Mods directory above.
   Final layout:
   ...\ue4ss\Mods\FreeCam\Scripts\main.lua
   ...\ue4ss\Mods\FreeCam\FreeCamInput.exe
3. Open ...\ue4ss\Mods\mods.txt and add:
   FreeCam : 1
4. Launch the game normally. Press F6 to toggle free camera.

Controls
--------

| Key | Action |
|---|---|
| `F6` | Toggle free camera (off by default) |
| `W` / `S` | Move forward / backward |
| `A` / `D` | Strafe left / right |
| `Q` / `E` | Move down / up |
| `Shift` | Speed boost (about 6x) |
| `Ctrl` | Slow mode (movement speed x 0.25) |
| `Space` | Toggle global time stop: world/characters/effects freeze while the free camera still moves; interaction voice is paused/resumed with it, BGM is untouched; restored automatically when F6 turns off |
| `Arrow keys ↑↓←→` | Pitch / yaw |
| `Mouse` | Look around (3D scenes use the game input hook; UI/cinematic scenes read cursor deltas from `FreeCamInput.exe`) |
| `Right stick` | Look around (left/right = yaw, up/down = pitch; dead zone `STICK_DEAD`) |

Tunable parameters (top of Scripts/main.lua; save and restart the game)
----------------------------------------------------------------------
  SPEED              = 350    Horizontal movement speed (units/sec)
  SPEED_FAST         = 2000   Shift speed boost
  VSPEED             = 70     Q/E vertical speed
  VSPEED_FAST        = 450    Shift vertical boost
  SLOW_FACTOR        = 0.25   Ctrl slow-motion multiplier
  MOUSE_SENS         = 0.12   Degrees of rotation per mouse pixel
  STICK_TURN         = 2.4    Right stick full deflection: radians/sec
  STICK_DEAD         = 0.15   Right stick dead zone
  TIME_STOP_DILATION = 0.0001 Global TimeDilation during time stop

Input helper (FreeCamInput.exe)
-------------------------------
- Polls mouse cursor deltas of the foreground Game.exe and the XInput right stick,
  and writes them to input.txt in the same folder.
- While free camera is active, Lua writes active.txt=1. When the cursor approaches
  the game window edge it is pulled back to the window center, so you can keep
  turning toward one side without getting stuck at the screen edge.
- UI/cinematic scenes do not generate built-in look input (the mouse is an UI
  cursor), so the helper maps cursor movement to camera rotation.
- While free camera is active, calls SetDisableCameraCuts(true) on alive and newly
  spawned LevelSequencePlayers, and hooks SetViewTarget / SetViewTargetWithBlend
  to reclaim ViewTarget for the free camera. Restored when F6 turns off.
- Lua launches the helper automatically (mutex enforces a single instance);
  the helper exits when the game exits.
- If you do not need the helper, delete FreeCamInput.exe. Keyboard, mouse and
  gamepad controls still work in 3D scenes, but mouse rotation and right-stick
  look in UI/cinematic scenes will stop working.

Voice pause and log path
------------------------
- FreeCamInput.exe reads the active playingID set from WwiseSystemManager+0x560
  in the game process and watches UVoiceManager::Play lines in the game log,
  writing "timestamp|event|playingID" to voice_map.txt.
- By default the log path is derived from the Game.exe command-line argument
  -userdir=...: <userdir>\Saved\Logs\Game.log, and written to voice_log_resolved.txt.
- If your launcher does not pass -userdir, create voice_log_path.txt in the
  FreeCam folder and put the full path to Game.log on the first line.
- During time stop it pauses/resumes interaction voice via UWwiseLibrary's
  PauseOnPlayingID(InPlayingID, InTransitionDuration) /
  ResumeOnPlayingID(InPlayingID, InTransitionDuration), affecting only voice and
  leaving BGM playing; both parameters are passed.
- The Wwise offsets (WwiseManagerGlobalRva / WwiseActiveSetOffset) are hard-coded
  for the tested build. If voice_active.txt stays empty after a game update,
  update these two constants in FreeCamInput.cs and rebuild.

Building from source
--------------------
FreeCamInput.cs uses .NET Framework 4.x csc:
  csc /nologo /target:winexe /optimize+ /platform:x64 /r:System.Management.dll /out:FreeCamInput.exe FreeCamInput.cs

Temporary runtime files
-----------------------
input.txt, active.txt, voice_map.txt, voice_active.txt and voice_log_resolved.txt
are recreated on startup and can be deleted at any time.

Uninstall
---------
Delete ue4ss\Mods\FreeCam and remove the FreeCam line from ue4ss\Mods\mods.txt.
