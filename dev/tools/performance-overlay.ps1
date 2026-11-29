# Victory performance overlay (opcional)
#
# Uma barra sempre-no-topo, no estilo "KLBF Lab", com:
#   FPS renderizado | FG | 1% low | frame ms | draws | perfil | VRAM | RAM | CPU | GPU
#
# Ela NAO injeta nada no jogo e NAO altera victory-settings.txt, cache ou saves.
# Le o titulo da janela do victory.exe, o perfil salvo pelo F1 e o nvidia-smi.
#
# Uso:
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\dev\tools\performance-overlay.ps1
#
# Feche com duplo clique na barra (ou feche a janela do PowerShell que a iniciou).

param(
    [string]$GameProcess = 'victory',
    [int]$IntervalMs = 500
)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$settingsPath = Join-Path $env:LOCALAPPDATA 'victory\victory-settings.txt'

$script:frameTimes = New-Object System.Collections.Generic.Queue[double]
$script:lastCpu = $null
$script:lastTick = $null
$script:lastVram = ''
$script:lastGpu = ''
$script:lastProfile = ''
$script:lastVramAt = [datetime]::MinValue
$script:totalRamGB = 0.0
$script:lastRamAt = [datetime]::MinValue

function Get-SettingMap {
    $map = @{}
    if (Test-Path -LiteralPath $settingsPath) {
        foreach ($line in Get-Content -LiteralPath $settingsPath -ErrorAction SilentlyContinue) {
            if ($line -match '^\s*([A-Za-z0-9_]+)\s*=\s*(.*)$') {
                $map[$matches[1]] = $matches[2].Trim()
            }
        }
    }
    return $map
}

function Get-ProfileText {
    $map = Get-SettingMap
    $console = if ($map['VICTORY_MENU_CONSOLE']) { $map['VICTORY_MENU_CONSOLE'] } else { 'console?' }
    $res = if ($map['VICTORY_MENU_RES']) { $map['VICTORY_MENU_RES'] } else { 'res?' }
    $dlss = if ($map['VICTORY_MENU_DLSS']) { $map['VICTORY_MENU_DLSS'] } else { 'dlss?' }
    $fg = $map['VICTORY_MENU_FRAMEGEN']
    $fgText = if ($fg -and $fg -match '^[1-9]$') { "FG ${fg}x" } else { 'FG off' }
    return "$console $res $dlss $fgText"
}

function Read-Nvidia {
    try {
        $csv = & nvidia-smi --query-gpu=memory.used,memory.total,utilization.gpu --format=csv,noheader,nounits 2>$null
        if ($LASTEXITCODE -eq 0 -and $csv) {
            $parts = ($csv | Select-Object -First 1) -split ','
            if ($parts.Count -ge 3) {
                $used = [double]($parts[0].Trim()) / 1024.0
                $total = [double]($parts[1].Trim()) / 1024.0
                $script:lastVram = ('{0:N1}/{1:N1} GB' -f $used, $total)
                $script:lastGpu = ('{0}%' -f $parts[2].Trim())
            }
        }
    } catch { }
}

$form = New-Object System.Windows.Forms.Form
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
$form.TopMost = $true
$form.ShowInTaskbar = $false
$form.BackColor = [System.Drawing.Color]::FromArgb(230, 0, 0, 0)
$form.Height = 34
$form.Width = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds.Width
$form.Location = New-Object System.Drawing.Point(0, 0)
$form.Opacity = 0.90
$form.Add_MouseDoubleClick({ $form.Close() })

$label = New-Object System.Windows.Forms.Label
$label.AutoSize = $false
$label.Dock = [System.Windows.Forms.DockStyle]::Fill
$label.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$label.ForeColor = [System.Drawing.Color]::FromArgb(180, 255, 180)
$label.BackColor = [System.Drawing.Color]::Transparent
$label.Font = New-Object System.Drawing.Font('Consolas', 10, [System.Drawing.FontStyle]::Bold)
$label.Text = 'Victory performance overlay - aguardando o jogo...'
$form.Controls.Add($label)

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = [Math]::Max(250, $IntervalMs)

$timer.Add_Tick({
    $now = [datetime]::UtcNow
    if ($script:lastTick -eq $null) { $script:lastTick = $now }
    $elapsed = ($now - $script:lastTick).TotalSeconds
    if ($elapsed -le 0.05) { return }
    $script:lastTick = $now

    $proc = Get-Process -Name $GameProcess -ErrorAction SilentlyContinue |
        Where-Object { $_.MainWindowHandle -ne 0 } |
        Select-Object -First 1

    if (-not $proc) {
        $label.Text = 'Victory nao encontrado - abra o jogo primeiro'
        return
    }

    $title = [string]$proc.MainWindowTitle
    $fps = $null
    $ms = $null
    $draws = $null
    if ($title -match '(\d+(?:[.,]\d+)?)\s*fps') { $fps = [double]($matches[1] -replace ',', '.') }
    if ($title -match '([\d.,]+)\s*ms/frame') { $ms = [double]($matches[1] -replace ',', '.') }
    if ($title -match '(\d+)\s*draws/frame') { $draws = $matches[1] }

    if ($fps -and $fps -gt 0) {
        $script:frameTimes.Enqueue(1000.0 / $fps)
        while ($script:frameTimes.Count -gt 240) { [void]$script:frameTimes.Dequeue() }
    }

    $low = $null
    if ($script:frameTimes.Count -ge 10) {
        $sorted = @($script:frameTimes.ToArray() | Sort-Object -Descending)
        $n = [Math]::Max(1, [int][Math]::Ceiling($sorted.Count * 0.01))
        $avgWorst = ($sorted[0..($n - 1)] | Measure-Object -Average).Average
        if ($avgWorst -gt 0) { $low = 1000.0 / $avgWorst }
    }

    try {
        if ($proc.TotalProcessorTime) {
            $cpuNow = $proc.TotalProcessorTime.TotalSeconds
            if ($script:lastCpu -ne $null -and $elapsed -gt 0) {
                $cpuPct = (($cpuNow - $script:lastCpu) / $elapsed) / [Environment]::ProcessorCount * 100.0
                $script:lastCpuPct = [Math]::Round($cpuPct, 0)
            }
            $script:lastCpu = $cpuNow
        }
    } catch { }

    if (($now - $script:lastVramAt).TotalSeconds -ge 2) {
        $script:lastVramAt = $now
        Read-Nvidia
    }

    if (($now - $script:lastRamAt).TotalSeconds -ge 10) {
        $script:lastRamAt = $now
        try {
            $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
            if ($os) { $script:totalRamGB = [double]$os.TotalVisibleMemorySize / 1024.0 / 1024.0 }
        } catch { }
    }

    if (($now - $script:lastProfileAt).TotalSeconds -ge 3) {
        $script:lastProfileAt = $now
        $script:lastProfile = Get-ProfileText
    }

    $ramUsed = [Math]::Round($proc.WorkingSet64 / 1GB, 1)
    $ramText = if ($script:totalRamGB -gt 0) { ('{0:N1}/{1:N1} GB' -f $ramUsed, $script:totalRamGB) } else { ('{0:N1} GB' -f $ramUsed) }
    $fpsText = if ($fps) { ('{0:N1}' -f $fps) } else { '--' }
    $lowText = if ($low) { ('{0:N1}' -f $low) } else { '--' }
    $msText = if ($ms) { ('{0:N1}' -f $ms) } else { '--' }
    $drawsText = if ($draws) { $draws } else { '--' }
    $cpuText = if ($script:lastCpuPct -ne $null) { ('{0:N0}%' -f $script:lastCpuPct) } else { '--' }
    $gpuText = if ($script:lastGpu) { $script:lastGpu } else { '--' }
    $vramText = if ($script:lastVram) { $script:lastVram } else { '--' }
    $profileText = if ($script:lastProfile) { $script:lastProfile } else { '--' }
    $fgText = ''
    if ($profileText -match 'FG\s*(\d)x') { $fgText = " (FG $($matches[1])x)" }

    $label.Text = "Victory | $fpsText FPS$fgText | 1% $lowText | $msText ms | $drawsText draws | $profileText | VRAM $vramText | RAM $ramText | CPU $cpuText | GPU $gpuText"
})

$form.Add_Shown({
    $script:lastTick = [datetime]::UtcNow
    $script:lastProfileAt = [datetime]::MinValue
    $timer.Start()
})

[System.Windows.Forms.Application]::Run($form)
