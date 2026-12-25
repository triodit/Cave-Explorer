# Builds the Cave Level Creator folder people download: the program, the converter, licences and a short read-me.
#   .\build.ps1 -Godot C:\...\Godot_v4.8-stable_win64_console.exe -Env C:\...\envs\cave -Python C:\...\python.exe -To C:\...\new-folder
# -Python is a Python with pefile, for bundle_converter.py. -Converter takes a converter folder made earlier instead.
param(
    [Parameter(Mandatory)] [string] $Godot,
    [string] $Env,
    [string] $Python,
    [string] $Converter,
    [Parameter(Mandatory)] [string] $To
)
$ErrorActionPreference = "Stop"
$out = Join-Path $To "CaveLevelCreator"
if (Test-Path $out) { throw "$out exists already" }
New-Item -ItemType Directory -Force $out | Out-Null

& "$PSScriptRoot\sync.ps1"
& $Godot --headless --path $PSScriptRoot --import | Out-Null
& $Godot --headless --path $PSScriptRoot --export-release "Windows Desktop" "$out\CaveLevelCreator.exe" | Out-Null
if (-not (Test-Path "$out\CaveLevelCreator.pck")) { throw "the export failed" }

if ($Converter) {
    robocopy $Converter "$out\converter" /E /NJH /NJS /NP /NDL /NFL | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "could not copy the converter" }
    foreach ($f in "convert_cave.py", "process_cave.py", "tile_cave.py", "tiles_to_gpu.gd") {
        Copy-Item (Join-Path (Split-Path $PSScriptRoot) "pipeline\$f") "$out\converter\app\$f"
    }
    # compiled copies of older scripts would be used instead of the new ones
    if (Test-Path "$out\converter\app\__pycache__") { Remove-Item -Recurse "$out\converter\app\__pycache__" }
} else {
    $exe = $Godot -replace "_console\.exe$", ".exe"
    & $Python "$PSScriptRoot\bundle_converter.py" --env $Env --godot $exe --to "$out\converter"
    if ($LASTEXITCODE) { throw "the converter could not be put together" }
}
Copy-Item (Join-Path (Split-Path $PSScriptRoot) "LICENSE") "$out\LICENSE.txt"
Copy-Item "$PSScriptRoot\README-download.txt" "$out\README.txt"
& $Godot --headless --path $PSScriptRoot --script "$PSScriptRoot\godot_licences.gd" -- "$out\GODOT-LICENCES.txt" | Out-Null
if (-not (Test-Path "$out\GODOT-LICENCES.txt")) { throw "no Godot licences" }
$size = (Get-ChildItem $out -Recurse -File | Measure-Object Length -Sum).Sum
"built $out ({0:n0} MB)" -f ($size / 1e6)
$global:LASTEXITCODE = 0
