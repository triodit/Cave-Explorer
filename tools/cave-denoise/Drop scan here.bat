@echo off
rem  Drag a scan (.laz or .las), or a scan and its trajectory together, onto this file.
rem  To change the settings, add options between the = and the closing quote below. For example:
rem      set "OPTIONS=--removed --specks 0.3"
rem  All options are explained in README.md and in the PDF guide.
setlocal DisableDelayedExpansion
set "OPTIONS=--removed"

if "%~1"=="" goto help
"%~dp0cave-denoise\cave-denoise.exe" %OPTIONS% %*
echo.
pause
exit /b

:help
echo.
echo   Do not double-click this file. Drag your scan onto it instead.
echo.
echo   Best: select the scan AND its trajectory (hold Ctrl), then drag both onto this file.
echo.
pause