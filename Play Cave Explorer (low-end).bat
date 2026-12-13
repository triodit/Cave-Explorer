@echo off
rem Cave Explorer for older or low-power laptops: uses the simpler OpenGL renderer (no global illumination).
start "" "D:\CaveGame\tools\Godot-4.8\Godot_v4.8-stable_win64.exe" --path "%~dp0game" --rendering-method gl_compatibility
