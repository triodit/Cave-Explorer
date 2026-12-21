# Builds the Windows package: <Build>\cave-denoise-v<version>-win64.zip
# Needs Python 3.12 or newer, and Microsoft Edge for the PDF.
#   .\build.ps1 [-Python C:\path\python.exe] [-Build C:\path\work-folder] [-Licence C:\path\LICENSE]
param(
    [string]$Python = "python",
    [string]$Build = "$PSScriptRoot\build",
    [string]$Licence = (Join-Path (Split-Path (Split-Path $PSScriptRoot)) "LICENSE")
)
$ErrorActionPreference = "Stop"
$src = $PSScriptRoot
New-Item -ItemType Directory -Force $Build | Out-Null
$venv = "$Build\venv"
if (-not (Test-Path "$venv\Scripts\python.exe")) { & $Python -m venv $venv }
$base = & "$venv\Scripts\python.exe" -c "import sys; print(sys.base_prefix)"
$env:PATH = "$base;$base\Library\bin;$env:PATH"          # a conda Python keeps its DLLs there
& "$venv\Scripts\python.exe" -m pip install --quiet --disable-pip-version-check -r "$src\requirements.txt" pyinstaller==6.22.3 markdown==3.11.4
if ($LASTEXITCODE) { throw "pip failed" }
$version = (Select-String -Path "$src\cave_denoise.py" -Pattern '^VERSION = "(.+)"').Matches[0].Groups[1].Value

$pkg = "$Build\cave-denoise-v$version"
if (Test-Path $pkg) { Remove-Item -Recurse -Force $pkg }
New-Item -ItemType Directory $pkg | Out-Null
$ErrorActionPreference = "Continue"                       # PyInstaller reports progress on stderr
& "$venv\Scripts\pyinstaller.exe" --noconfirm --onedir --console --log-level ERROR --name cave-denoise --distpath $pkg `
    --workpath "$Build\work" --specpath $Build --collect-binaries lazrs --exclude-module tkinter "$src\cave_denoise.py"
if ($LASTEXITCODE) { throw "PyInstaller failed" }
& "$venv\Scripts\python.exe" "$src\build_docs.py" $Build
if ($LASTEXITCODE) { throw "The guide could not be made" }
$ErrorActionPreference = "Stop"

$edge = "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe"
$pdf = "$pkg\cave-denoise guide.pdf"
$page = ([Uri]"$Build\guide.html").AbsoluteUri
Start-Process $edge -Wait -ArgumentList "--headless", "--disable-gpu", "--no-pdf-header-footer",
    "--user-data-dir=`"$Build\edge`"", "--print-to-pdf=`"$pdf`"", $page
if (-not (Test-Path $pdf)) { throw "The PDF was not made" }
Copy-Item "$src\README.md", "$src\Drop scan here.bat", "$Build\THIRD-PARTY.txt" $pkg
Copy-Item $Licence "$pkg\LICENSE.txt"
$zip = "$pkg-win64.zip"
if (Test-Path $zip) { Remove-Item $zip }
Compress-Archive -Path $pkg -DestinationPath $zip
Get-Item $zip | Select-Object FullName, Length
