param(
    [ValidateSet('auto','quality','balanced','light')][string]$Profile = 'auto',
    [switch]$ClassicWater,
    [switch]$NoFrameGen,
    [int]$FrameGenX = 2,
    [ValidateSet('shaders', 'preload')][string]$PrepareMode,
    [int]$PrepareJobs = 0
)
# victory-rtx507012gb (edição Frankenstein v2.19) - launcher com deteccao de hardware e perfis.
# Adapta-se a placas/VRAM/RAM diferentes; em NVIDIA usa DLSS + Frame Gen.
$root = Split-Path $PSScriptRoot -Parent
$gameDir = $env:VICTORY_GAME_DIR
if (-not $gameDir) { throw 'Defina VICTORY_GAME_DIR com a pasta do jogo.' }
$exe = foreach ($relative in 'game_scarlett_master.exe', 'Content\game_scarlett_master.exe') {
    $candidate = Join-Path $gameDir $relative
    if (Test-Path -LiteralPath $candidate -PathType Leaf) { $candidate; break }
}
if (-not $exe) { throw "Executavel do jogo nao encontrado em: $gameDir" }

# --- deteccao ---
$ramGb = 0; $vramMb = 0; $gpuName = 'GPU nao detectada'; $isNvidia = $false
try { $ramGb = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB) } catch {}
try {
    $g = (nvidia-smi --query-gpu=name,memory.total --format=csv,noheader,nounits 2>$null) -split ','
    if ($g.Count -ge 2 -and $g[0].Trim()) { $gpuName = $g[0].Trim(); $vramMb = [int]$g[1].Trim(); $isNvidia = $gpuName -match 'NVIDIA' }
} catch {}

# --- perfil ---
if ($Profile -eq 'auto') {
    if (-not $isNvidia) { $Profile = 'light' }
    elseif ($ramGb -ge 40 -and $vramMb -ge 10000) { $Profile = 'quality' }
    elseif ($vramMb -ge 8000 -and $ramGb -ge 24) { $Profile = 'balanced' }
    else { $Profile = 'light' }
}
$seriesS = $Profile -ne 'quality'
$useFg = (-not $NoFrameGen) -and $isNvidia -and ($Profile -ne 'light')
if ($Profile -eq 'light') {
    # Perfil leve / 16 GB RAM: Series S + DLSS Performance, sem FG, agua sem tiled light, budget 8500 MB
    $dlss = if ($isNvidia) { 'performance' } else { 'off' }
    $textureRoom = '70'
    $textureAway = '3000'
    $waterLight = '0'
    $vramBudget = '8500'
} else {
    $dlss = if ($isNvidia) { 'quality' } else { 'off' }
    $textureRoom = ''
    $textureAway = '6000'
    # Deixar de fora os dois programas de luz da água em onda de 32 pistas:
# sem os quadrados escuros. F1 > WATER LIGHT pode ligar de novo para testar.
$waterLight = '0'
    $vramBudget = ''
}

Write-Host ''
Write-Host '  ============================================================'
$versionLine=Get-Content -LiteralPath (Join-Path $root 'VERSION.txt') -TotalCount 1 -ErrorAction SilentlyContinue
$version=if($versionLine -match 'v\d+(?:\.\d+){1,2}'){$Matches[0]}else{'dev'}
Write-Host "   Frankenstein $version"
Write-Host '  ============================================================'
Write-Host "   GPU: $gpuName ($vramMb MB) | RAM: $ramGb GB | NVIDIA: $(if($isNvidia){'sim'}else{'nao'})"
Write-Host ("   Perfil sugerido, antes das opcoes do F1: {0} ({1}, DLSS {2}, FG {3}, agua {4})" -f $Profile.ToUpper(), $(if($seriesS){'Series S'}else{'Series X 1440p'}), $dlss, $(if($useFg){"${FrameGenX}x"}else{'off'}), $(if($waterLight -eq '1'){'viva'}else{'classica'}))
if (-not $isNvidia) { Write-Host '   AVISO: DLSS/Frame Gen exigem NVIDIA RTX; sem NVIDIA, Get-AMD-FSR.cmd pode prover FSR 3.' }
$logsBase = if ($env:VICTORY_HOME) { $env:VICTORY_HOME } else { '%LOCALAPPDATA%\victory' }
$logPath = if ($env:VICTORY_LOG_DIR) { $env:VICTORY_LOG_DIR } else { Join-Path $logsBase 'logs' }
Write-Host "   Logs: $logPath   Saves: $logsBase\data"
Write-Host '  ============================================================'
Write-Host ''

$settings = [ordered]@{
    VICTORY_WATER_LIGHT = $waterLight
    VICTORY_ACTIVATE_RAYS = '1'
    VICTORY_AMBIENT = '1'
    VICTORY_AMBIENT_AIR = '1'
    VICTORY_AMBIENT_SPECULAR = '0.35'
    VICTORY_AMBIENT_FAST_GATHER = '1'
    VICTORY_TEXTURE_AWAY_MS = $textureAway
}
if ($textureRoom) { $settings['VICTORY_TEXTURE_ROOM_PERCENT'] = $textureRoom }
if ($vramBudget) { $settings['VICTORY_VRAM_BUDGET_MB'] = $vramBudget }

# estado legivel por IA/dev
if (-not $PrepareMode) {
    try {
        $cfg = Join-Path $env:LOCALAPPDATA 'victory-rtx507012gb'
        New-Item -ItemType Directory -Force -Path $cfg | Out-Null
        $state = [ordered]@{
            edition = 'victory-rtx507012gb'; version = $version; profile = $Profile
            gpu = $gpuName; vram_mb = $vramMb; ram_gb = $ramGb; nvidia = $isNvidia
            series = $(if($seriesS){'series-s'}else{'series-x'}); dlss = $dlss; framegen = $useFg
            water = $(if($waterLight -eq '0'){'classico'}else{'viva'}); settings = $settings
            game = $exe; timestamp = (Get-Date).ToString('o')
        }
        ($state | ConvertTo-Json -Depth 5) | Set-Content (Join-Path $cfg 'estado.json') -Encoding UTF8
    } catch {}
}

$params = @{ Exe = $exe; Dlss = $dlss; More = $settings }
if ($useFg) { $params['FrameGen'] = $true; $params['FrameGenX'] = $FrameGenX }
if ($seriesS) { $params['SeriesS'] = $true }
if ($NoFrameGen) { $params['DisableFrameGen'] = $true }
if ($PrepareMode) {
    $params['PrepareMode'] = $PrepareMode
    $params['PrepareJobs'] = $PrepareJobs
}

& "$PSScriptRoot\play-foxhound.ps1" @params
