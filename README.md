# Cave Game

Cave Game: Godot game and processing pipeline for lidar cave scans

- `pipeline/` turns raw cave scans into small game-ready caves. See `pipeline/README.md`.
- `game/` is the Godot 4.8 game "Cave Explorer": pick a cave from the menu, then free-fly through it.

## Play

Double-click `Play Cave Explorer.bat` (or the "Cave Explorer" desktop shortcut).

Controls: mouse to look, W A S D to move, Space up, Ctrl/C down, Shift faster,
mouse wheel changes speed. F switches flight mode (upright / starfighter, where Q/E roll),
G switches lighting (lit / flashlight), H hides the HUD, Esc for the menu.

The game uses Godot's Compatibility (OpenGL 3.3) renderer so it runs on modest graphics cards.

## Edit the game

Open Godot 4.8 (desktop shortcut "Godot"), choose Import, and pick `D:\CaveGame\repo\game\project.godot`.

Processed caves are read from `D:\CaveGame\caves` (setting `cave_explorer/caves_folder` in
`project.godot`). An exported game also looks in a `caves` folder next to its `.exe`.
Scan data is never stored in git.
