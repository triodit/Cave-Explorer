# Copies the player's scripts and shaders into this project (creator\scripts, creator\shaders).
# They are changed only in the game folder. The player's own start-up and menu are left out.
$ErrorActionPreference = "Stop"
$game = Join-Path (Split-Path $PSScriptRoot) "game"
foreach ($d in "scripts", "shaders") {
    $to = Join-Path $PSScriptRoot $d
    New-Item -ItemType Directory -Force $to | Out-Null
    robocopy "$game\$d" $to /MIR /XF main.gd main.gd.uid menu.gd menu.gd.uid /NJH /NJS /NP /NDL /NFL | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "could not copy $d" }
}
$global:LASTEXITCODE = 0
