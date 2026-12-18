@echo off
rem Starts Cave Explorer (the Godot prototype) with the caves folder next to this repo
start "" "%~dp0..\tools\Godot-4.8\Godot_v4.8-stable_win64.exe" --path "%~dp0game"
