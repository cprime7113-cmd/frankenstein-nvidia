param(
    [string]$Repository = (Split-Path -Parent $PSScriptRoot),
    [ValidateSet('Window','Validate','Play','Prepare')][string]$Action = 'Window',
    [string]$GamePath,
    [ValidateSet('auto','quality','balanced','light')][string]$Profile = 'auto',
    [switch]$Portable,
    [switch]$MouseKeys,
    [switch]$WarmPipelines,
    [int]$PreparePercent = 0
)
$ErrorActionPreference = 'Stop'
$runtimePath = if ($env:VICTORY_INPUT_PREVIEW -eq '1') { 'target\input-preview\victory.exe' } else { 'target\release\victory.exe' }
$runtime = Join-Path $Repository $runtimePath
$playScript = Join-Path $Repository 'scripts\play-auto.ps1'
$portableHome = Join-Path $PSScriptRoot 'frankenstein'
# Settings live with the user's data, not inside the program folder: a new ZIP
# replaces app\ and would take them with it. The portable copy, when present,
# is what a USB stick carries.
$appConfigLegacy = Join-Path $PSScriptRoot 'Frankenstein-local.json'
$portableConfig = Join-Path $portableHome 'Frankenstein-local.json'
$userConfig = Join-Path (Join-Path $env:LOCALAPPDATA 'victory') 'Frankenstein-local.json'
$configPath = if (Test-Path -LiteralPath $portableConfig) { $portableConfig } else { $userConfig }
$script:configMigrated = $false
if (!(Test-Path -LiteralPath $configPath) -and (Test-Path -LiteralPath $appConfigLegacy)) {
    New-Item -ItemType Directory -Path (Split-Path -Parent $configPath) -Force | Out-Null
    try { Copy-Item -LiteralPath $appConfigLegacy -Destination $configPath -Force; $script:configMigrated = $true } catch {}
}
# Pastas escolhidas na página Instalação (vazio: os padrões de sempre).
$script:installPaths=@{}
$prepareCpuPercents=@(0,10,20,30,40,50,60,70,80,90,100)
# Lido do VERSION.txt para o app nunca mostrar um número velho.
$appVersion='dev'
foreach($versionFile in @((Join-Path (Split-Path -Parent $PSScriptRoot) 'VERSION.txt'),(Join-Path $PSScriptRoot 'VERSION.txt'))){
    if(Test-Path -LiteralPath $versionFile){
        $firstLine=Get-Content -LiteralPath $versionFile -TotalCount 1
        if($firstLine -match 'v(\d+(?:\.\d+){1,2})'){ $appVersion=$Matches[1]; break }
    }
}
$appLogs = Join-Path $PSScriptRoot 'logs'

function Resolve-GameDirectory([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { throw 'Selecione a pasta do jogo.' }
    $folder = Get-Item -LiteralPath $Path
    if (!$folder.PSIsContainer) { throw 'Selecione uma pasta.' }
    foreach ($relative in 'game_scarlett_master.exe', 'Content\game_scarlett_master.exe') {
        $candidate = Join-Path $folder.FullName $relative
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return (Split-Path $candidate -Parent) }
    }
    throw 'O executável do jogo não foi encontrado na pasta nem em Content.'
}

function Get-ShaderCacheDirectory([bool]$UsePortable) {
    if ($UsePortable) { return (Join-Path $portableHome 'cache') }
    if ($env:VICTORY_CACHE_DIR) { return [IO.Path]::GetFullPath($env:VICTORY_CACHE_DIR) }
    if ($env:VICTORY_CONFIG -or (Test-Path -LiteralPath (Join-Path $Repository 'victory.toml'))) { return $null }
    $base=if($env:VICTORY_HOME){$env:VICTORY_HOME}else{Join-Path $env:LOCALAPPDATA 'victory'}
    # O launcher antigo aquece cache-fox; a GUI usava 'cache' e recompilava tudo à toa.
    # Reaproveita o cache quente quando existir; senão usa o cache padrão do motor.
    $warm=Join-Path $base 'cache-fox'
    $plain=Join-Path $base 'cache'
    if (Test-Path -LiteralPath $warm -PathType Container) { return $warm }
    if (Test-Path -LiteralPath (Join-Path $plain 'shaders') -PathType Container) { return $plain }
    $plain
}

function Get-BindingsPath {
    if ($env:VICTORY_MNK_BINDINGS) { return [IO.Path]::GetFullPath($env:VICTORY_MNK_BINDINGS) }
    $base=if($env:VICTORY_HOME){$env:VICTORY_HOME}else{Join-Path $env:LOCALAPPDATA 'victory'}
    Join-Path $base 'bindings.ini'
}

function Ensure-Bindings {
    $target=Get-BindingsPath
    if (!(Test-Path -LiteralPath $target -PathType Leaf)) {
        New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
        $default=Join-Path $Repository 'bindings.ini'
        if (!(Test-Path -LiteralPath $default -PathType Leaf)) { throw 'bindings.ini padrão não encontrado no pacote.' }
        Copy-Item -LiteralPath $default -Destination $target -Force
    }
    $target
}

function Get-ShaderIdentity([string]$Directory) {
    $game=Get-Item -LiteralPath (Join-Path $Directory 'game_scarlett_master.exe')
    $engine=Get-Item -LiteralPath $runtime
    if (!$script:shaderDrivers) {
        try {
            $script:shaderDrivers=(@(Get-CimInstance Win32_VideoController | ForEach-Object {"$($_.PNPDeviceID)@$($_.DriverVersion)"} | Sort-Object) -join ';')
        } catch {}
    }
    if (!$script:shaderDrivers) { return $null }
    "$($game.FullName)|$($game.Length)|$($game.LastWriteTimeUtc.Ticks)|$($engine.Length)|$($engine.LastWriteTimeUtc.Ticks)|$script:shaderDrivers"
}

function Read-ShaderMarker([string]$Directory,[bool]$UsePortable) {
    $cache=Get-ShaderCacheDirectory $UsePortable
    if (!$cache) { return $null }
    try {
        $marker=Get-Content -LiteralPath (Join-Path $cache 'frankenstein-preparo.json') -Raw | ConvertFrom-Json
        $identity=Get-ShaderIdentity $Directory
        # Jogo + driver; o tamanho/data do victory.exe mudam a cada build e
        # não obrigam a preparar de novo. O cache em si continua versionado
        # pelo fingerprint do tradutor (um hit real, não este marcador).
        $now=@($identity -split '\|')
        $was=@([string]$marker.Identity -split '\|')
        $sameWorld=$now.Count -ge 6 -and $was.Count -ge 6 -and
            $now[0] -ceq $was[0] -and $now[1] -ceq $was[1] -and
            $now[2] -ceq $was[2] -and $now[5] -ceq $was[5]
        if ($sameWorld -and [double]$marker.Seconds -gt 0 -and
            (Get-ChildItem -LiteralPath (Join-Path $cache 'shaders') -ErrorAction Stop | Select-Object -First 1)) {
            return $marker
        }
    } catch {}
}

# Lê o progresso que o `victory shaders` escreve no log do preparo:
# "23000 shaders in the cache, 103 s" e, no fim,
# "25760 shaders in the cache, 225 do not translate, 152 s".
function Get-PrepareProgress([string]$LogPath) {
    if(!$LogPath -or !(Test-Path -LiteralPath $LogPath -PathType Leaf)){return $null}
    try {
        $lines=Get-Content -LiteralPath $LogPath -Tail 120 -ErrorAction Stop
        $current=$null; $failed=$null
        foreach($line in $lines){
            if($line -match '(\d+)\s+shaders in the cache(?:,\s*(\d+)\s+do not translate)?'){
                $current=[int]$Matches[1]
                if($Matches.Count -ge 3 -and $Matches[2]){$failed=[int]$Matches[2]}
            }
        }
        if($null -eq $current){return $null}
        [pscustomobject]@{ Current=$current; Failed=$failed }
    } catch { $null }
}

# Total da última preparação, para calcular "faltam". Primeiro o marcador;
# depois o último log completo, para a primeira execução depois da atualização.
function Get-KnownPrepareTotal {
    if($script:shaderMarker -and $script:shaderMarker.PSObject.Properties['Shaders']){
        $n=[int]$script:shaderMarker.Shaders
        if($n -gt 0){return $n}
    }
    $logs=Get-ChildItem -LiteralPath $appLogs -File -Filter 'launcher-*.out.log' -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 12
    foreach($log in $logs){
        try {
            $lines=Get-Content -LiteralPath $log.FullName -Tail 600 -ErrorAction Stop
            foreach($line in $lines){
                if($line -match '(\d+)\s+shaders in the cache,\s*(\d+)\s+do not translate'){
                    $n=[int]$Matches[1]
                    if($n -gt 0){return $n}
                }
            }
        } catch {}
    }
    0
}

function Save-PrepareTotal {
    $progress=Get-PrepareProgress $script:childLog
    if(!$progress -or $progress.Current -le 0){return}
    $script:prepareTotal=$progress.Current
    $cache=Get-ShaderCacheDirectory ([bool]$c.Portable.IsChecked)
    if(!$cache){return}
    $path=Join-Path $cache 'frankenstein-preparo.json'
    if(!(Test-Path -LiteralPath $path -PathType Leaf)){return}
    try {
        $marker=Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        $marker | Add-Member -NotePropertyName Shaders -NotePropertyValue $progress.Current -Force
        if($null -ne $progress.Failed){
            $marker | Add-Member -NotePropertyName Failed -NotePropertyValue $progress.Failed -Force
        }
        $marker | ConvertTo-Json | Set-Content -LiteralPath $path -Encoding UTF8
    } catch {}
}

if ($Action -ne 'Window') {
    $directory = Resolve-GameDirectory $GamePath
    foreach ($path in $runtime, $playScript) {
        if (!(Test-Path -LiteralPath $path -PathType Leaf)) { throw "Arquivo ausente: $path" }
    }
    if ($Action -eq 'Validate') {
        [pscustomobject]@{GameDirectory=$directory; Runtime=$runtime; Profile=$Profile; Portable=$Portable.IsPresent; MouseKeys=$MouseKeys.IsPresent; Bindings=(Get-BindingsPath); Cache=(Get-ShaderCacheDirectory $Portable.IsPresent)} |
            ConvertTo-Json
        return
    }
    if (Get-Process victory -ErrorAction SilentlyContinue) { throw 'Já existe uma sessão do VIctory aberta.' }
    $env:VICTORY_LOG_DIR = $appLogs
    $env:VICTORY_GAME_DIR = $directory
    if ($Portable) {
        $env:VICTORY_HOME = $portableHome
        $env:VICTORY_CACHE_DIR = Join-Path $portableHome 'cache'
        $env:VICTORY_DATA_DIR = Join-Path $portableHome 'data'
    }
    # Faz Preparar, Jogar e o marcador usarem exatamente o mesmo cache (cache-fox quando quente).
    $cacheDirectory = Get-ShaderCacheDirectory $Portable.IsPresent
    if ($cacheDirectory) {
        New-Item -ItemType Directory -Path $cacheDirectory -Force | Out-Null
        $env:VICTORY_CACHE_DIR = $cacheDirectory
    }
    if ($Action -eq 'Play') {
        if ($MouseKeys) {
            $env:VICTORY_MNK = '1'
            $env:VICTORY_MNK_BINDINGS = Ensure-Bindings
        } else {
            $env:VICTORY_MNK = '0'
        }
        $ErrorActionPreference = 'Continue'
        & $playScript -Profile $Profile
    } else {
        Push-Location $Repository
        $ErrorActionPreference = 'Continue'
        $elapsed=[Diagnostics.Stopwatch]::StartNew()
        $prepareExit=1
        try {
            # Use the same shader-affecting settings as Play.
            $prepareMode=if($WarmPipelines){'preload'}else{'shaders'}
            $jobs=0
            if($WarmPipelines -and $PreparePercent -ge 10 -and $PreparePercent -le 100){
                $logical=[Environment]::ProcessorCount
                $jobs=[Math]::Max(1,[Math]::Min($logical,[int][Math]::Round($logical * $PreparePercent / 100.0)))
            }
            & $playScript -Profile $Profile -PrepareMode $prepareMode -PrepareJobs $jobs
            $prepareExit=$LASTEXITCODE
        }
        finally { Pop-Location }
        if ($null -eq $prepareExit) { throw 'O runtime não informou o resultado do preparo.' }
        if ($prepareExit -eq 0) {
            $cache=Get-ShaderCacheDirectory $Portable.IsPresent
            $identity=Get-ShaderIdentity $directory
            if ($cache -and $identity -and (Test-Path -LiteralPath (Join-Path $cache 'shaders') -PathType Container)) {
                try {
                    $seconds=[Math]::Max(1,[Math]::Round($elapsed.Elapsed.TotalSeconds))
                    $warmDone=$WarmPipelines.IsPresent
                    $warmSeconds=if($warmDone){$seconds}else{0}
                    $markerPath=Join-Path $cache 'frankenstein-preparo.json'
                    try {
                        $oldMarker=Get-Content -LiteralPath $markerPath -Raw -ErrorAction Stop | ConvertFrom-Json
                        if(!$warmDone -and $oldMarker.Identity -ceq $identity -and [bool]$oldMarker.Warm){
                            $warmDone=$true
                            $warmSeconds=[double]$oldMarker.WarmSeconds
                        }
                    } catch {}
                    @{Identity=$identity; Seconds=$seconds; Warm=$warmDone; WarmSeconds=$warmSeconds} |
                        ConvertTo-Json | Set-Content -LiteralPath $markerPath -Encoding UTF8
                } catch { Write-Warning ("Não foi possível gravar o estado do preparo: " + $_.Exception.Message) }
            }
        }
        exit ([int]$prepareExit)
    }
    if ($null -eq $LASTEXITCODE) { throw 'A operação terminou sem retorno do runtime.' }
    exit ([int]$LASTEXITCODE)
}

Add-Type -AssemblyName PresentationFramework
[xml]$xaml=@"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Title="Frankenstein" Width="820" Height="760" MinWidth="760" MinHeight="720" WindowStartupLocation="CenterScreen" Background="#111111" Foreground="White" FontFamily="Segoe UI">
 <Window.Resources><Style TargetType="Button">
  <Setter Property="Background" Value="#2A2A2A"/><Setter Property="Foreground" Value="White"/><Setter Property="Padding" Value="16,10"/><Setter Property="Margin" Value="0,0,8,6"/><Setter Property="Cursor" Value="Hand"/>
  <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button"><Border x:Name="B" CornerRadius="14" Background="{TemplateBinding Background}" Padding="{TemplateBinding Padding}" BorderThickness="1" BorderBrush="#555555"><ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" RecognizesAccessKey="True"/></Border><ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Opacity" Value=".8"/></Trigger><Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="B" Property="BorderBrush" Value="White"/></Trigger><Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value=".45"/></Trigger></ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
 </Style></Window.Resources>
 <DockPanel Margin="30">
  <DockPanel DockPanel.Dock="Top" Margin="0,0,0,22">
   <WrapPanel DockPanel.Dock="Right" VerticalAlignment="Center"><Button x:Name="InstallNav" Content="Instalação"/><Button x:Name="SettingsNav" ToolTip="Configurações" AutomationProperties.Name="Configurações" Padding="12,9"><TextBlock FontFamily="Segoe MDL2 Assets" FontSize="19" Text="&#xE713;"/></Button><Button x:Name="Credits" Content="Créditos"/></WrapPanel>
   <StackPanel><TextBlock Text="Frankenstein" FontSize="34" FontWeight="SemiBold"/><TextBlock Text="VIctory para NVIDIA" Foreground="#C4C4C4" FontSize="14"/><TextBlock x:Name="VersionStamp" Foreground="#8F8F8F" FontSize="12" Margin="0,3,0,0"/></StackPanel>
  </DockPanel>
  <TextBlock x:Name="Status" DockPanel.Dock="Bottom" Foreground="#C4C4C4" Margin="0,12,0,0" TextWrapping="Wrap" Text="Selecione a pasta do jogo."/>
   <Grid>
    <StackPanel x:Name="Main">
     <Border Background="#1D1D1D" BorderBrush="#3A3A3A" BorderThickness="1" CornerRadius="24" Padding="23" Margin="0,0,0,14">
      <StackPanel>
       <TextBlock Text="Iniciar jogo" FontSize="25" FontWeight="SemiBold" Margin="0,0,0,10"/>
       <TextBlock x:Name="InstallState" Foreground="#D8D8D8" TextWrapping="Wrap"/>
       <TextBlock x:Name="ProfileState" Foreground="#AEAEAE" Margin="0,7,0,0"/>
       <TextBlock x:Name="CacheState" Foreground="#8F8F8F" Margin="0,4,0,0" FontSize="12" TextTrimming="CharacterEllipsis"/>
      </StackPanel>
     </Border>
     <WrapPanel><Button x:Name="Play" Content="_Jogar" Background="White" Foreground="#111111" MinWidth="135"/><Button x:Name="Prepare" Content="_Preparar rápido"/><Button x:Name="PrepareFull" Content="Preparar _completo"/><Button x:Name="CancelPrepare" Content="Cancelar preparo" Background="#A81D35" Visibility="Collapsed"/><Button x:Name="Logs" Content="Abrir _logs"/></WrapPanel>
     <Border x:Name="ShaderCard" Margin="0,10,0,0" Background="#1D1D1D" CornerRadius="18" Padding="16">
      <StackPanel>
       <DockPanel Margin="0,0,0,9">
        <Button DockPanel.Dock="Right" x:Name="ResetShaders" Content="Limpar cache" Padding="10,5" Margin="8,0,0,0" Visibility="Collapsed"/>
        <TextBlock x:Name="ShaderState" Text="Cache de shaders" FontWeight="SemiBold" VerticalAlignment="Center"/>
       </DockPanel>
       <Grid>
        <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
        <Border x:Name="ShaderTrack" Background="#383838" CornerRadius="6" Height="12" ClipToBounds="True">
         <Border x:Name="ShaderFill" Background="#A81D35" CornerRadius="6" Width="0" HorizontalAlignment="Left"/>
        </Border>
        <TextBlock x:Name="ShaderEta" Grid.Column="1" Foreground="#CCCCCC" Margin="12,0,0,0" Text="—" VerticalAlignment="Center"/>
       </Grid>
       <TextBlock x:Name="ShaderDetail" Foreground="#AFAFAF" FontSize="12" Margin="0,8,0,0" TextWrapping="Wrap" Text="Cobertura real ainda não medida."/>

      </StackPanel>
     </Border>
    </StackPanel>
    <StackPanel x:Name="SettingsPage" Visibility="Collapsed">
     <Border Background="#1D1D1D" BorderBrush="#3A3A3A" BorderThickness="1" CornerRadius="24" Padding="20" Margin="0,0,0,12">
      <StackPanel>
       <TextBlock Text="Configurações" FontSize="24" FontWeight="SemiBold" Margin="0,0,0,16"/>
       <TextBlock Text="Pasta do jogo" Margin="0,0,0,5"/>
       <DockPanel><Button DockPanel.Dock="Right" x:Name="Browse" Content="Procurar" Margin="8,0,0,0"/>
        <Border Background="#121212" CornerRadius="12" BorderThickness="1" BorderBrush="#565656"><TextBox x:Name="Game" Background="Transparent" BorderThickness="0" Foreground="White" CaretBrush="White" Padding="10,7" AutomationProperties.Name="Pasta do jogo"/></Border>
       </DockPanel>
       <TextBlock Text="Perfil" Margin="0,14,0,5"/>
       <ComboBox x:Name="Profile" Width="200" Padding="8,4" HorizontalAlignment="Left" SelectedIndex="0" AutomationProperties.Name="Perfil gráfico"><ComboBoxItem Content="Auto"/><ComboBoxItem Content="Qualidade"/><ComboBoxItem Content="Equilibrado"/><ComboBoxItem Content="Leve"/></ComboBox>
       <TextBlock x:Name="ProfileHint" Foreground="#BEBEBE" Margin="0,7,0,0" TextWrapping="Wrap"/>
       <TextBlock x:Name="HardwareAdvice" Foreground="#8F8F8F" FontSize="11" TextWrapping="Wrap" Margin="0,6,0,0"/>
       <WrapPanel Margin="0,6,0,0"><Button x:Name="ApplyAdvice" Content="Usar recomendado" Padding="10,5" Margin="0,0,0,0"/></WrapPanel>
       <TextBlock Text="CPU no Preparar completo" Margin="0,14,0,5"/>
<ComboBox x:Name="PrepareCpu" Width="200" Padding="8,4" HorizontalAlignment="Left" SelectedIndex="0" AutomationProperties.Name="CPU no Preparar completo"><ComboBoxItem Content="Automático"/><ComboBoxItem Content="10%"/><ComboBoxItem Content="20%"/><ComboBoxItem Content="30%"/><ComboBoxItem Content="40%"/><ComboBoxItem Content="50%"/><ComboBoxItem Content="60%"/><ComboBoxItem Content="70%"/><ComboBoxItem Content="80%"/><ComboBoxItem Content="90%"/><ComboBoxItem Content="100%"/></ComboBox>
<TextBlock x:Name="PrepareCpuHint" Foreground="#BEBEBE" Margin="0,7,0,0" TextWrapping="Wrap" Text="Limite aproximado para tradução + warm. Menos % = menos calor e PC mais livre; o preparo demora mais."/>
<CheckBox x:Name="Portable" Foreground="White" Content="Guardar dados e cache ao lado do launcher" Margin="0,15,0,0"/>
       <CheckBox x:Name="MouseKeys" Foreground="White" Content="Usar mouse e teclado (layout GTA V)" Margin="0,10,0,0" IsChecked="True"/>
       <WrapPanel Margin="0,8,0,0"><Button x:Name="InputSettings" Content="Mouse e teclado (teclas, sensibilidade e teste)"/><Button x:Name="OpenBindings" Content="Abrir bindings.ini"/><Button x:Name="GcCache" Content="Limpar cache antigo (GC)"/><Button x:Name="PackPipelines" Content="Compactar pipelines"/><Button x:Name="CacheStatus" Content="Status do cache"/></WrapPanel>
      </StackPanel>
     </Border>
     <WrapPanel><Button x:Name="SettingsDone" Content="Salvar e voltar" Background="White" Foreground="#111111"/><Button x:Name="SettingsBack" Content="Voltar"/></WrapPanel>
    </StackPanel>
    <StackPanel x:Name="InputPage" Visibility="Collapsed">
     <Border Background="#1D1D1D" BorderBrush="#3A3A3A" BorderThickness="1" CornerRadius="24" Padding="20" Margin="0,0,0,12">
      <StackPanel>
       <DockPanel LastChildFill="False">
        <StackPanel DockPanel.Dock="Left"><TextBlock Text="Mouse e teclado" FontSize="24" FontWeight="SemiBold"/><TextBlock Text="Layout GTA V · F2 solta/prende o mouse · escolha uma tecla e teste aqui mesmo" Foreground="#BEBEBE" FontSize="12" Margin="0,3,0,0"/></StackPanel>
        <Button x:Name="InputBack" Content="Voltar" DockPanel.Dock="Right" VerticalAlignment="Top"/>
       </DockPanel>
       <Grid Margin="0,14,0,0">
        <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="270"/></Grid.ColumnDefinitions>
        <Border Background="#151515" BorderBrush="#3A3A3A" BorderThickness="1" CornerRadius="18" Padding="12" Margin="0,0,12,0">
         <StackPanel>
          <TextBlock Text="Teclas" FontWeight="SemiBold" Margin="0,0,0,8"/>
          <ScrollViewer Height="300" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled"><StackPanel x:Name="BindingRows"/></ScrollViewer>
         </StackPanel>
        </Border>
        <StackPanel Grid.Column="1">
         <Border Background="#151515" BorderBrush="#3A3A3A" BorderThickness="1" CornerRadius="18" Padding="12">
          <StackPanel>
           <TextBlock Text="Sensibilidade do mouse" FontWeight="SemiBold"/>
           <Slider x:Name="Sensitivity" Minimum="0.02" Maximum="0.60" Value="0.135" TickFrequency="0.005" Margin="0,8,0,0"/>
           <TextBlock x:Name="SensitivityValue" Text="0.135" Foreground="#D8D8D8" FontFamily="Consolas" Margin="0,4,0,0"/>
           <TextBlock Text="Suavização do mouse (segundos)" FontWeight="SemiBold" Margin="0,12,0,0"/>
           <Slider x:Name="Smoothing" Minimum="0.004" Maximum="0.050" Value="0.020" TickFrequency="0.001" Margin="0,8,0,0"/>
           <TextBlock x:Name="SmoothingValue" Text="0.020" Foreground="#D8D8D8" FontFamily="Consolas" Margin="0,4,0,0"/>
          </StackPanel>
         </Border>
         <Border x:Name="InputTest" Focusable="True" Background="#151515" BorderBrush="#3A3A3A" BorderThickness="1" CornerRadius="18" Padding="12" Margin="0,12,0,0">
          <StackPanel>
           <TextBlock Text="Teste de teclado e mouse" FontWeight="SemiBold"/>
           <TextBlock x:Name="TestHint" Text="Clique aqui e aperte uma tecla ou um botão do mouse." Foreground="#AEAEAE" FontSize="12" TextWrapping="Wrap" Margin="0,4,0,0"/>
           <TextBlock x:Name="TestLast" Text="Nenhuma entrada ainda" FontSize="18" FontWeight="SemiBold" Margin="0,10,0,0" TextWrapping="Wrap"/>
           <TextBlock x:Name="TestMouse" Text="Mouse: aguardando movimento" Foreground="#BEBEBE" FontFamily="Consolas" FontSize="11" Margin="0,4,0,0"/>
          </StackPanel>
         </Border>
         <Border Background="#151515" BorderBrush="#3A3A3A" BorderThickness="1" CornerRadius="18" Padding="12" Margin="0,12,0,0">
          <StackPanel>
           <TextBlock Text="Como testar" FontWeight="SemiBold"/>
           <TextBlock Text="Clique na área de teste, aperte teclas e mexa o mouse. O teste confirma que o Windows está recebendo suas entradas." Foreground="#BEBEBE" FontSize="11" TextWrapping="Wrap" Margin="0,5,0,0"/>
           <TextBlock Text="No jogo, as teclas seguem o bindings.ini. Salvar aqui aplica em até 1 s, sem reiniciar o jogo." Foreground="#BEBEBE" FontSize="11" TextWrapping="Wrap" Margin="0,5,0,0"/>
          </StackPanel>
         </Border>
        </StackPanel>
       </Grid>
       <WrapPanel Margin="0,12,0,0"><Button x:Name="InputSave" Content="Salvar e voltar" Background="White" Foreground="#111111"/><Button x:Name="RestoreInput" Content="Restaurar GTA V"/><Button x:Name="OpenInputFile" Content="Abrir bindings.ini"/><Button x:Name="InputCancel" Content="Cancelar"/></WrapPanel>
      </StackPanel>
     </Border>
    </StackPanel>
    <StackPanel x:Name="Authors" Visibility="Collapsed">
     <Border Background="#1D1D1D" BorderBrush="#3A3A3A" BorderThickness="1" CornerRadius="24" Padding="20">
      <StackPanel><TextBlock Text="Autores e contribuições" FontSize="24" FontWeight="SemiBold" Margin="0,0,0,14"/><TextBlock x:Name="CreditText" Foreground="#DDDDDD" TextWrapping="Wrap" LineHeight="22"/></StackPanel>
     </Border>
     <Button x:Name="Full" Content="Licença e créditos completos" HorizontalAlignment="Left" Margin="0,12,0,0"/>
    </StackPanel>
    <StackPanel x:Name="InstallPage" Visibility="Collapsed">
     <Border Background="#1D1D1D" BorderBrush="#3A3A3A" BorderThickness="1" CornerRadius="24" Padding="20">
      <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled" MaxHeight="620">
       <StackPanel>
        <TextBlock Text="Instalação" FontSize="24" FontWeight="SemiBold"/>
        <TextBlock Text="Aponte para a sua cópia do jogo. Nada do jogo é distribuído pelo Frankenstein." Foreground="#BEBEBE" FontSize="12" Margin="0,3,0,14"/>
        <Border Background="#151515" BorderBrush="#3A3A3A" BorderThickness="1" CornerRadius="14" Padding="12" Margin="0,0,0,8">
         <DockPanel>
          <StackPanel DockPanel.Dock="Right" Orientation="Horizontal"><Button x:Name="InstallPickGame" Content="Escolher pasta" Padding="10,5" Margin="6,0,0,0"/></StackPanel>
          <StackPanel><TextBlock FontWeight="SemiBold"><Run Text="I · Jogo"/></TextBlock><TextBlock x:Name="InstallGameState" Foreground="#BEBEBE" FontSize="11" TextWrapping="Wrap" Margin="0,3,0,0"/></StackPanel>
         </DockPanel>
        </Border>
        <Border Background="#151515" BorderBrush="#3A3A3A" BorderThickness="1" CornerRadius="14" Padding="12" Margin="0,0,0,8">
         <DockPanel>
          <StackPanel DockPanel.Dock="Right" Orientation="Horizontal"><Button x:Name="InstallCheckEngine" Content="Verificar" Padding="10,5" Margin="6,0,0,0"/><Button x:Name="InstallOpenEngine" Content="Abrir pasta" Padding="10,5" Margin="6,0,0,0"/></StackPanel>
          <StackPanel><TextBlock FontWeight="SemiBold"><Run Text="II · Motor"/></TextBlock><TextBlock x:Name="InstallEngineState" Foreground="#BEBEBE" FontSize="11" TextWrapping="Wrap" Margin="0,3,0,0"/></StackPanel>
         </DockPanel>
        </Border>
        <Border Background="#151515" BorderBrush="#3A3A3A" BorderThickness="1" CornerRadius="14" Padding="12" Margin="0,0,0,8">
         <DockPanel>
          <StackPanel DockPanel.Dock="Right" Orientation="Horizontal"><Button x:Name="InstallFetchNvidia" Content="Baixar de novo" Padding="10,5" Margin="6,0,0,0"/><Button x:Name="InstallOpenNvidia" Content="Abrir pasta" Padding="10,5" Margin="6,0,0,0"/></StackPanel>
          <StackPanel><TextBlock FontWeight="SemiBold"><Run Text="III · DLSS e geração de quadros"/></TextBlock><TextBlock x:Name="InstallNvidiaState" Foreground="#BEBEBE" FontSize="11" TextWrapping="Wrap" Margin="0,3,0,0"/></StackPanel>
         </DockPanel>
        </Border>
        <Border Background="#151515" BorderBrush="#3A3A3A" BorderThickness="1" CornerRadius="14" Padding="12" Margin="0,0,0,8">
         <DockPanel>
          <StackPanel DockPanel.Dock="Right" Orientation="Horizontal"><Button x:Name="InstallPrepare" Content="Preparar shaders" Padding="10,5" Margin="6,0,0,0"/><Button x:Name="InstallOpenLog" Content="Abrir log" Padding="10,5" Margin="6,0,0,0"/></StackPanel>
          <StackPanel><TextBlock FontWeight="SemiBold"><Run Text="IV · Shaders"/></TextBlock><TextBlock x:Name="InstallShaderState" Foreground="#BEBEBE" FontSize="11" TextWrapping="Wrap" Margin="0,3,0,0"/></StackPanel>
         </DockPanel>
        </Border>
        <Border Background="#151515" BorderBrush="#3A3A3A" BorderThickness="1" CornerRadius="14" Padding="12" Margin="0,0,0,8">
         <DockPanel>
          <StackPanel DockPanel.Dock="Right" Orientation="Horizontal"><Button x:Name="InstallShortcuts" Content="Refazer atalhos" Padding="10,5" Margin="6,0,0,0"/></StackPanel>
          <StackPanel><TextBlock FontWeight="SemiBold"><Run Text="V · Atalhos"/></TextBlock><TextBlock x:Name="InstallShortcutState" Foreground="#BEBEBE" FontSize="11" TextWrapping="Wrap" Margin="0,3,0,0"/></StackPanel>
         </DockPanel>
        </Border>
        <TextBlock Text="PASTAS" FontWeight="SemiBold" Foreground="#CFCFCF" Margin="0,14,0,8"/>
        <Border Background="#151515" BorderBrush="#3A3A3A" BorderThickness="1" CornerRadius="12" Padding="10" Margin="0,0,0,6">
         <DockPanel>
          <StackPanel DockPanel.Dock="Right" Orientation="Horizontal"><Button x:Name="InstallPickData" Content="Escolher" Padding="8,3" Margin="4,0,0,0"/><Button x:Name="InstallOpenData" Content="Abrir" Padding="8,3" Margin="4,0,0,0"/></StackPanel>
          <StackPanel><TextBlock Text="Dados (saves e logs)" FontWeight="SemiBold" FontSize="12"/><TextBlock x:Name="InstallDataPath" Foreground="#9F9F9F" FontSize="10" TextTrimming="CharacterEllipsis"/></StackPanel>
         </DockPanel>
        </Border>
        <Border Background="#151515" BorderBrush="#3A3A3A" BorderThickness="1" CornerRadius="12" Padding="10" Margin="0,0,0,6">
         <DockPanel>
          <StackPanel DockPanel.Dock="Right" Orientation="Horizontal"><Button x:Name="InstallPickCache" Content="Escolher" Padding="8,3" Margin="4,0,0,0"/><Button x:Name="InstallOpenCache" Content="Abrir" Padding="8,3" Margin="4,0,0,0"/></StackPanel>
          <StackPanel><TextBlock Text="Cache de shaders" FontWeight="SemiBold" FontSize="12"/><TextBlock x:Name="InstallCachePath" Foreground="#9F9F9F" FontSize="10" TextTrimming="CharacterEllipsis"/></StackPanel>
         </DockPanel>
        </Border>
        <Border Background="#151515" BorderBrush="#3A3A3A" BorderThickness="1" CornerRadius="12" Padding="10" Margin="0,0,0,6">
         <DockPanel>
          <StackPanel DockPanel.Dock="Right" Orientation="Horizontal"><Button x:Name="InstallPickNvidia" Content="Escolher" Padding="8,3" Margin="4,0,0,0"/><Button x:Name="InstallOpenNvidiaDir" Content="Abrir" Padding="8,3" Margin="4,0,0,0"/></StackPanel>
          <StackPanel><TextBlock Text="Arquivos da NVIDIA" FontWeight="SemiBold" FontSize="12"/><TextBlock x:Name="InstallNvidiaPath" Foreground="#9F9F9F" FontSize="10" TextTrimming="CharacterEllipsis"/></StackPanel>
         </DockPanel>
        </Border>
        <Border Background="#151515" BorderBrush="#3A3A3A" BorderThickness="1" CornerRadius="12" Padding="10" Margin="0,0,0,6">
         <DockPanel>
          <StackPanel DockPanel.Dock="Right" Orientation="Horizontal"><Button x:Name="InstallOpenConfig" Content="Abrir" Padding="8,3" Margin="4,0,0,0"/></StackPanel>
          <StackPanel><TextBlock Text="Configurações (menu F1)" FontWeight="SemiBold" FontSize="12"/><TextBlock x:Name="InstallConfigPath" Foreground="#9F9F9F" FontSize="10" TextTrimming="CharacterEllipsis"/></StackPanel>
         </DockPanel>
        </Border>
        <Border Background="#151515" BorderBrush="#3A3A3A" BorderThickness="1" CornerRadius="12" Padding="10" Margin="0,0,0,6">
         <DockPanel>
          <StackPanel DockPanel.Dock="Right" Orientation="Horizontal"><Button x:Name="InstallPickCover" Content="Escolher" Padding="8,3" Margin="4,0,0,0"/><Button x:Name="InstallOpenCover" Content="Abrir" Padding="8,3" Margin="4,0,0,0"/></StackPanel>
          <StackPanel><TextBlock Text="Capa do launcher" FontWeight="SemiBold" FontSize="12"/><TextBlock x:Name="InstallCoverPath" Foreground="#9F9F9F" FontSize="10" TextTrimming="CharacterEllipsis"/></StackPanel>
         </DockPanel>
        </Border>
        <WrapPanel Margin="0,10,0,0"><Button x:Name="InstallRepair" Content="Reparar tudo" Background="White" Foreground="#111111"/><Button x:Name="InstallPortable" Content="Trazer tudo para a pasta do launcher"/><Button x:Name="InstallDefaults" Content="Usar pastas padrão"/></WrapPanel>
        <Border Background="#151515" BorderBrush="#3A3A3A" BorderThickness="1" CornerRadius="12" Padding="12" Margin="0,12,0,0">
         <DockPanel>
          <Button DockPanel.Dock="Right" x:Name="InstallDiagnose" Content="Analisar último log" Padding="10,5" Margin="8,0,0,0"/>
          <StackPanel><TextBlock Text="Diagnóstico do último log" FontWeight="SemiBold"/><TextBlock x:Name="InstallDiagnosis" Foreground="#BEBEBE" FontSize="11" TextWrapping="Wrap" Margin="0,4,0,0" Text="Clique em Analisar para procurar os erros conhecidos no log mais recente do motor."/></StackPanel>
         </DockPanel>
        </Border>
        <Border x:Name="InstallNoteCard" Visibility="Collapsed" Background="#2A1518" BorderBrush="#A81D35" BorderThickness="1" CornerRadius="12" Padding="12" Margin="0,12,0,0">
         <DockPanel>
          <Button DockPanel.Dock="Right" x:Name="InstallLog" Content="Abrir log" Padding="8,4" Margin="8,0,0,0"/>
          <TextBlock x:Name="InstallNote" TextWrapping="Wrap" Foreground="#F0D0D6"/>
         </DockPanel>
        </Border>
        <WrapPanel Margin="0,12,0,0"><Button x:Name="InstallBack" Content="Voltar" Background="White" Foreground="#111111"/></WrapPanel>
       </StackPanel>
      </ScrollViewer>
     </Border>
    </StackPanel>
   </Grid>
 </DockPanel>
</Window>
"@
$reader=[System.Xml.XmlNodeReader]::new($xaml)
try {$window=[Windows.Markup.XamlReader]::Load($reader)} finally {$reader.Dispose()}
$c=@{}
foreach($name in 'SettingsNav','SettingsPage','SettingsDone','SettingsBack','InstallState','ProfileState','CacheState','Credits','Main','Authors','Status','Browse','Game','Profile','PrepareCpu','Portable','GcCache','PackPipelines','CacheStatus','VersionStamp','MouseKeys','OpenBindings','InputSettings','InputPage','InputBack','BindingRows','Sensitivity','SensitivityValue','Smoothing','SmoothingValue','InputTest','TestHint','TestLast','TestMouse','InputSave','RestoreInput','OpenInputFile','InputCancel','Play','Prepare','PrepareFull','CancelPrepare','Logs','CreditText','Full','ShaderCard','ShaderTrack','ShaderFill','ShaderEta','ShaderDetail','ShaderState','ResetShaders','ProfileHint','InstallNav','InstallPage','InstallBack','InstallPickGame','InstallGameState','InstallCheckEngine','InstallOpenEngine','InstallEngineState','InstallFetchNvidia','InstallOpenNvidia','InstallNvidiaState','InstallPrepare','InstallOpenLog','InstallShaderState','InstallShortcuts','InstallShortcutState','InstallPortable','InstallDefaults','InstallRepair','InstallNoteCard','InstallNote','InstallLog','InstallPickData','InstallOpenData','InstallDataPath','InstallPickCache','InstallOpenCache','InstallCachePath','InstallPickNvidia','InstallOpenNvidiaDir','InstallNvidiaPath','InstallOpenConfig','InstallConfigPath','InstallPickCover','InstallOpenCover','InstallCoverPath','HardwareAdvice','ApplyAdvice','InstallDiagnose','InstallDiagnosis'){$c[$name]=$window.FindName($name)}
$window.Title="Frankenstein v$appVersion"
$c.VersionStamp.Text="Versão v$appVersion"
$c.CreditText.Text=@"
VIctory · Marvisak e colaboradores — motor original.
foxhound · readmet3xt-lab — base da linhagem do runtime.
VIctory-NVIDIA · trustno1-coder — DLSS e Frame Generation.
victory-fork · fxceless e equipe — compatibilidade e tradução gráfica.
VIctory-7900XTX · avatarmanz — renderizador e shaders.
VIctory-Belobug-AMD · Belobug — streaming de texturas e memória.
victory-memory-stack · skornuta — orçamento, evicção e trim da VRAM.
AconteseNvidia · Rafa23xz — ideias de instalação e launcher portátil.
Mouse/teclado · ItsMK1 / VIctory-MnK-patches — módulo mnk original.
Frankenstein — organização, perfis, medições, interface e distribuição.
"@

Add-Type -Name Chrome -Namespace FrankensteinNative -MemberDefinition @"
[System.Runtime.InteropServices.DllImport("dwmapi.dll")]
public static extern int DwmSetWindowAttribute(System.IntPtr hwnd, int attribute, ref int value, int size);
[System.Runtime.InteropServices.DllImport("shell32.dll", CharSet=System.Runtime.InteropServices.CharSet.Unicode)]
public static extern int SetCurrentProcessExplicitAppUserModelID(string appId);
"@
$iconFile=Join-Path $PSScriptRoot 'Frankenstein.ico'
if(Test-Path -LiteralPath $iconFile -PathType Leaf){
    $window.Icon=[Windows.Media.Imaging.BitmapFrame]::Create([Uri]::new($iconFile))
}
$frankensteinAppIdResult=[FrankensteinNative.Chrome]::SetCurrentProcessExplicitAppUserModelID('Frankenstein.VIctory')
$window.Add_SourceInitialized({
    $handle=[Windows.Interop.WindowInteropHelper]::new($window).Handle
    $rounded=2
    $dark=1
    $cornerResult=[FrankensteinNative.Chrome]::DwmSetWindowAttribute($handle,33,[ref]$rounded,4)
    $darkResult=[FrankensteinNative.Chrome]::DwmSetWindowAttribute($handle,20,[ref]$dark,4)
    if($env:FRANKENSTEIN_PREVIEW){$script:previewChrome="DWM canto=$cornerResult barra=$darkResult appid=$frankensteinAppIdResult icone=$([bool]$window.Icon)"}
})
function Show-LauncherPage([string]$Page){
    $next=$c[$Page]
    if($next.Visibility -eq 'Visible'){return}
    foreach($section in 'Main','SettingsPage','InputPage','Authors','InstallPage'){ $c[$section].Visibility='Collapsed' }
    $next.Visibility='Visible'
    if([Windows.SystemParameters]::ClientAreaAnimation -and !$env:FRANKENSTEIN_PREVIEW){
        $fade=[Windows.Media.Animation.DoubleAnimation]::new(.7,1,[Windows.Duration]::new([TimeSpan]::FromMilliseconds(120)))
        $next.BeginAnimation([Windows.UIElement]::OpacityProperty,$fade)
    }
}
$script:gaActions = @(
    [pscustomobject]@{Name='MoveUp';Label='Mover para frente';Default='W'},
    [pscustomobject]@{Name='MoveDown';Label='Mover para trás';Default='S'},
    [pscustomobject]@{Name='MoveLeft';Label='Mover para a esquerda';Default='A'},
    [pscustomobject]@{Name='MoveRight';Label='Mover para a direita';Default='D'},
    [pscustomobject]@{Name='RT';Label='Atirar';Default='Mouse1'},
    [pscustomobject]@{Name='LT';Label='Mirar';Default='Mouse2'},
    [pscustomobject]@{Name='A';Label='Sprint / confirmar';Default='Shift, Enter'},
    [pscustomobject]@{Name='B';Label='Recarregar / voltar';Default='R, Backspace'},
    [pscustomobject]@{Name='X';Label='Pular';Default='Space'},
    [pscustomobject]@{Name='Y';Label='Entrar/sair do veículo';Default='F'},
    [pscustomobject]@{Name='LB';Label='Roda de armas';Default='Tab'},
    [pscustomobject]@{Name='RB';Label='Cobertura';Default='Q'},
    [pscustomobject]@{Name='LS';Label='Agachar';Default='Ctrl'},
    [pscustomobject]@{Name='RS';Label='Clique direito / corpo a corpo';Default='Mouse3'},
    [pscustomobject]@{Name='Menu';Label='Pausa / menu';Default='Esc'},
    [pscustomobject]@{Name='View';Label='Câmera';Default='V'},
    [pscustomobject]@{Name='DpadUp';Label='D-pad para cima';Default='Up'},
    [pscustomobject]@{Name='DpadDown';Label='D-pad para baixo';Default='Down'},
    [pscustomobject]@{Name='DpadLeft';Label='D-pad para esquerda';Default='Left'},
    [pscustomobject]@{Name='DpadRight';Label='D-pad para direita';Default='Right'}
)
$script:bindingValues=@{}
$script:sensitivity=0.135
$script:mouseSmoothing=0.020
$script:captureName=$null
$script:captureButton=$null
$script:captureOriginal=$null
$script:dirty=$false
$script:loadingBindings=$false

function Convert-KeyName($key) {
    $name=$key.ToString()
    if($name -match '^[A-Z]$'){return $name}
    if($name -match '^D([0-9])$'){return $Matches[1]}
    # F1–F12 viram VK hex (o parser do motor aceita 0x70..0x7B).
    if($name -match '^F([1-9]|1[0-2])$'){return ('0x{0:X2}' -f (0x6F + [int]$Matches[1]))}
    switch($name){
        'LeftShift' {'SHIFT'} 'RightShift' {'SHIFT'}
        'LeftCtrl' {'CTRL'} 'RightCtrl' {'CTRL'}
        'LeftAlt' {'ALT'} 'RightAlt' {'ALT'}
        'Return' {'ENTER'} 'Escape' {'ESC'} 'Space' {'SPACE'}
        'Tab' {'TAB'} 'Back' {'BACKSPACE'}
        'Up' {'UP'} 'Down' {'DOWN'} 'Left' {'LEFT'} 'Right' {'RIGHT'}
        default {
            # Símbolos, teclado numérico e teclas de função fora da lista acima:
            # grava o virtual-key code em hex, que o mnk.rs também entende.
            try {
                $vk=[Windows.Input.KeyInterop]::VirtualKeyFromKey($key)
                if($vk -gt 0 -and $vk -lt 255){return ('0x{0:X2}' -f $vk)}
            } catch {}
            return $null
        }
    }
}

function Read-BindingsPage {
    $path=Get-BindingsPath
    $file=if(Test-Path -LiteralPath $path -PathType Leaf){$path}else{Join-Path $Repository 'bindings.ini'}
    $values=@{}
    foreach($a in $script:gaActions){$values[$a.Name]=$a.Default}
    $sens=0.135
    $smooth=0.020
    if(Test-Path -LiteralPath $file -PathType Leaf){
        foreach($line in Get-Content -LiteralPath $file){
            $line=($line -split '#')[0].Trim()
            if(!$line){continue}
            $pair=$line.Split('=',2)
            if($pair.Count -ne 2){continue}
            $key=$pair[0].Trim()
            $value=$pair[1].Trim()
            if($key -ieq 'Sensitivity'){
                $parsed=0.0
                if([double]::TryParse($value,[Globalization.NumberStyles]::Float,[Globalization.CultureInfo]::InvariantCulture,[ref]$parsed) -and $parsed -gt 0){$sens=$parsed}
                continue
            }
            if($key -ieq 'Smoothing'){
                $parsed=0.0
                if([double]::TryParse($value,[Globalization.NumberStyles]::Float,[Globalization.CultureInfo]::InvariantCulture,[ref]$parsed) -and $parsed -ge 0.004 -and $parsed -le 0.050){$smooth=$parsed}
                continue
            }
            $action=$script:gaActions | Where-Object Name -ieq $key | Select-Object -First 1
            if($action){$values[$action.Name]=$value}
        }
    }
    [pscustomobject]@{Values=$values;Sensitivity=$sens;Smoothing=$smooth;Path=$path}
}

function New-BindingRows {
    $c.BindingRows.Children.Clear()
    foreach($a in $script:gaActions){
        $row=[Windows.Controls.Border]::new()
        $row.Background=[Windows.Media.BrushConverter]::new().ConvertFromString('#202020')
        $row.BorderBrush=[Windows.Media.BrushConverter]::new().ConvertFromString('#343434')
        $row.BorderThickness=[Windows.Thickness]::new(1)
        $row.CornerRadius=[Windows.CornerRadius]::new(10)
        $row.Padding=[Windows.Thickness]::new(9,6,9,6)
        $row.Margin=[Windows.Thickness]::new(0,0,0,6)
        $grid=[Windows.Controls.Grid]::new()
        $col=[Windows.Controls.ColumnDefinition]::new()
        $col.Width=[Windows.GridLength]::new(1,[Windows.GridUnitType]::Star)
        $auto=[Windows.Controls.ColumnDefinition]::new()
        $auto.Width=[Windows.GridLength]::Auto
        [void]$grid.ColumnDefinitions.Add($col)
        [void]$grid.ColumnDefinitions.Add($auto)
        $label=[Windows.Controls.TextBlock]::new()
        $label.Text=$a.Label
        $label.Foreground=[Windows.Media.Brushes]::White
        $label.VerticalAlignment=[Windows.VerticalAlignment]::Center
        $label.FontSize=12
        $button=[Windows.Controls.Button]::new()
        $button.Content=if($script:bindingValues[$a.Name]){$script:bindingValues[$a.Name]}else{'(nenhuma)'}
        $button.Tag=$a.Name
        $button.MinWidth=112
        $button.Padding=[Windows.Thickness]::new(8,4,8,4)
        $button.HorizontalAlignment=[Windows.HorizontalAlignment]::Right
        $button.Add_Click({
            param($sender,$ev)
            if($script:working){return}
            if($script:captureName){Cancel-BindingCapture}
            $script:captureName=[string]$sender.Tag
            $script:captureButton=$sender
            $script:captureOriginal=[string]$sender.Content
            $sender.Content='Aperte uma tecla…'
            $c.Status.Text='Aperte uma tecla ou botão do mouse. Esc cancela.'
            $c.InputTest.Focus() | Out-Null
        })
        [void]$grid.Children.Add($label)
        [Windows.Controls.Grid]::SetColumn($button,1)
        [void]$grid.Children.Add($button)
        $row.Child=$grid
        [void]$c.BindingRows.Children.Add($row)
    }
}

function Set-Binding($name,$value) {
    $script:bindingValues[$name]=$value
    if($script:captureButton){$script:captureButton.Content=$value}
    $script:captureName=$null
    $script:captureButton=$null
    $script:captureOriginal=$null
    $script:dirty=$true
    $c.TestLast.Text="$value · detectado"
    $c.TestHint.Text='Entrada detectada. Salve para aplicar no jogo.'
    $c.Status.Text='Tecla/mouse alterado. Clique em Salvar e voltar para aplicar.'
}

function Cancel-BindingCapture {
    if($script:captureButton -and $script:captureOriginal){$script:captureButton.Content=$script:captureOriginal}
    $script:captureName=$null
    $script:captureButton=$null
    $script:captureOriginal=$null
}

function Load-InputPage {
    $read=Read-BindingsPage
    $script:bindingValues=$read.Values
    $script:sensitivity=[double]$read.Sensitivity
    $script:mouseSmoothing=[double]$read.Smoothing
    $script:loadingBindings=$true
    $c.Sensitivity.Value=[double]$script:sensitivity
    $c.SensitivityValue.Text=[string]::Format([Globalization.CultureInfo]::InvariantCulture,'{0:0.000}',$script:sensitivity)
    $c.Smoothing.Value=[double]$script:mouseSmoothing
    $c.SmoothingValue.Text=[string]::Format([Globalization.CultureInfo]::InvariantCulture,'{0:0.000}',$script:mouseSmoothing)
    $script:loadingBindings=$false
    New-BindingRows
    $c.TestLast.Text='Nenhuma entrada ainda'
    $c.TestHint.Text='Clique aqui e aperte uma tecla ou um botão do mouse.'
    $c.TestMouse.Text='Mouse: aguardando movimento'
    $script:dirty=$false
    $c.Status.Text='Selecione uma tecla para alterar ou teste o mouse/teclado.'
}

function Save-BindingsPage {
    $path=Get-BindingsPath
    New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
    # Backup da versão anterior: se o usuário errar uma captura, dá para voltar.
    if(Test-Path -LiteralPath $path -PathType Leaf){ Copy-Item -LiteralPath $path -Destination ($path + '.bak') -Force }
    $lines=@(
        '# Frankenstein — mouse e teclado (layout GTA V)',
        '# Alterado pela interface; o jogo aplica em até 1 s com ele aberto.',
        '# Várias teclas: separe por vírgula. Mouse1 = esquerdo, Mouse2 = direito.',
        ('Sensitivity = ' + [string]::Format([Globalization.CultureInfo]::InvariantCulture,'{0:0.000}',$script:sensitivity)),
        ('Smoothing = ' + [string]::Format([Globalization.CultureInfo]::InvariantCulture,'{0:0.000}',$script:mouseSmoothing))
    )
    foreach($a in $script:gaActions){
        $value=[string]$script:bindingValues[$a.Name]
        if($value){$lines += "$($a.Name) = $value"}
    }
    [IO.File]::WriteAllLines($path,$lines,(New-Object System.Text.UTF8Encoding($false)))
    $script:dirty=$false
    return $path
}

function Confirm-DiscardBindings {
    if(!$script:dirty){return $true}
    $choice=[Windows.MessageBox]::Show($window,'Descartar as alterações de mouse/teclado?','Mouse e teclado','YesNo','Question')
    return ($choice -eq 'Yes')
}

$window.Add_PreviewKeyDown({
    param($sender,$e)
    if($c.InputPage.Visibility -ne 'Visible'){return}
    $key=if($e.Key -eq [Windows.Input.Key]::System){$e.SystemKey}else{$e.Key}
    if($script:captureName){
        if($key -eq [Windows.Input.Key]::Escape){Cancel-BindingCapture; $e.Handled=$true; return}
        $name=Convert-KeyName $key
        if($name){Set-Binding $script:captureName $name}
        else{$c.TestLast.Text='Tecla não suportada'; $c.TestHint.Text='Use A-Z, 0-9, setas, Shift/Ctrl/Alt, Enter, Space, Esc.'}
        $e.Handled=$true
        return
    }
    $name=Convert-KeyName $key
    if($name){$c.TestLast.Text="$name · teclado detectado"; $c.TestHint.Text='Teclado funcionando; o jogo usa o mesmo caminho.'}
})

$window.Add_PreviewMouseDown({
    param($sender,$e)
    if($c.InputPage.Visibility -ne 'Visible'){return}
    $name=switch($e.ChangedButton){
        'Left' {'Mouse1'} 'Right' {'Mouse2'} 'Middle' {'Mouse3'}
        'XButton1' {'Mouse4'} 'XButton2' {'Mouse5'}
        default {return}
    }
    if($script:captureName){
        Set-Binding $script:captureName $name
        $e.Handled=$true
    }else{
        $c.TestLast.Text="$name · mouse detectado"
        $c.TestHint.Text='Mouse funcionando; o jogo usa o mesmo caminho.'
    }
})

$c.InputTest.Add_MouseDown({$c.InputTest.Focus() | Out-Null})
$c.InputTest.Add_MouseMove({
    param($sender,$e)
    $p=$e.GetPosition($c.InputTest)
    $c.TestMouse.Text=('Mouse: X={0}  Y={1}' -f [int]$p.X,[int]$p.Y)
})
$c.Sensitivity.Add_ValueChanged({
    if($script:loadingBindings){return}
    $script:sensitivity=[Math]::Round([double]$c.Sensitivity.Value,3)
    $c.SensitivityValue.Text=[string]::Format([Globalization.CultureInfo]::InvariantCulture,'{0:0.000}',$script:sensitivity)
    $script:dirty=$true
})
$c.Smoothing.Add_ValueChanged({
    if($script:loadingBindings){return}
    $script:mouseSmoothing=[Math]::Round([double]$c.Smoothing.Value,3)
    $c.SmoothingValue.Text=[string]::Format([Globalization.CultureInfo]::InvariantCulture,'{0:0.000}',$script:mouseSmoothing)
    $script:dirty=$true
})
$c.InputSettings.Add_Click({Load-InputPage; Show-LauncherPage 'InputPage'})
$c.InputBack.Add_Click({if(Confirm-DiscardBindings){Cancel-BindingCapture; Show-LauncherPage 'SettingsPage'}})
$c.InputCancel.Add_Click({if(Confirm-DiscardBindings){Cancel-BindingCapture; Show-LauncherPage 'SettingsPage'}})
$c.InputSave.Add_Click({
    try{
        Cancel-BindingCapture
        $path=Save-BindingsPage
        [Windows.MessageBox]::Show($window,"Configurações salvas em:`n$path`n`nSe o jogo estiver aberto, aplica em até 1 s. Se estiver fechado, vale no próximo início.",'Mouse e teclado','OK','Information') | Out-Null
        Show-LauncherPage 'SettingsPage'
    }catch{$c.Status.Text=$_.Exception.Message}
})
$c.RestoreInput.Add_Click({
    foreach($a in $script:gaActions){$script:bindingValues[$a.Name]=$a.Default}
    $script:sensitivity=0.135
    $script:mouseSmoothing=0.020
    $script:loadingBindings=$true
    $c.Sensitivity.Value=0.135
    $c.SensitivityValue.Text='0.135'
    $c.Smoothing.Value=0.020
    $c.SmoothingValue.Text='0.020'
    $script:loadingBindings=$false
    New-BindingRows
    $script:dirty=$true
    $c.Status.Text='Layout GTA V restaurado. Clique em Salvar e voltar.'
})
$c.OpenInputFile.Add_Click({
    try{Cancel-BindingCapture; $path=Save-BindingsPage; Start-Process notepad.exe -ArgumentList ('"{0}"' -f $path); $c.Status.Text="Editando $path"}
    catch{$c.Status.Text=$_.Exception.Message}
})

$c.SettingsNav.Add_Click({
    if($c.InputPage.Visibility -eq 'Visible'){
        if(Confirm-DiscardBindings){Cancel-BindingCapture; Show-LauncherPage 'SettingsPage'}
    }elseif($c.SettingsPage.Visibility -eq 'Visible'){Show-LauncherPage 'Main'}
    else{ Show-LauncherPage 'SettingsPage'; try{Update-HardwareAdvice}catch{} }
})
$c.Credits.Add_Click({
    if($c.InputPage.Visibility -eq 'Visible' -and !(Confirm-DiscardBindings)){return}
    if($c.Authors.Visibility -eq 'Visible'){Show-LauncherPage 'Main'}else{Show-LauncherPage 'Authors'}
})
$c.InstallNav.Add_Click({
    if($c.InputPage.Visibility -eq 'Visible' -and !(Confirm-DiscardBindings)){return}
    if($c.InstallPage.Visibility -eq 'Visible'){Show-LauncherPage 'Main'}
    else{Update-InstallPage; Show-LauncherPage 'InstallPage'}
})
$c.Full.Add_Click({Start-Process notepad.exe -ArgumentList ('"{0}"' -f (Join-Path $Repository 'LICENCA-e-CREDITOS.txt'))})
$c.Browse.Add_Click({
    Add-Type -AssemblyName System.Windows.Forms
    $dialog=New-Object Windows.Forms.FolderBrowserDialog
    try { if ($dialog.ShowDialog() -eq 'OK') { $c.Game.Text=$dialog.SelectedPath } }
    finally { $dialog.Dispose() }
})
if(Test-Path -LiteralPath $configPath){
    try{
        $saved=Get-Content -Raw -LiteralPath $configPath | ConvertFrom-Json
        $c.Game.Text=[string]$saved.GamePath
        $c.Profile.SelectedIndex=[Math]::Max(0,[Math]::Min(3,[int]$saved.ProfileIndex))
        $c.Portable.IsChecked=[bool]$saved.Portable
        if($null -ne $saved.PreparePercent){
            $idx=[array]::IndexOf($prepareCpuPercents,[int]$saved.PreparePercent)
            $c.PrepareCpu.SelectedIndex=if($idx -ge 0){$idx}else{0}
        }else{$c.PrepareCpu.SelectedIndex=0}
        if($null -ne $saved.MouseKeys){$c.MouseKeys.IsChecked=[bool]$saved.MouseKeys}else{$c.MouseKeys.IsChecked=$true}
        foreach($key in 'DataDir','CacheDir','NvidiaDir','ConfigPath','CoverPath'){
            if($saved.PSObject.Properties[$key] -and $saved.$key){$script:installPaths[$key]=[string]$saved.$key}
        }
        if($script:installPaths.CacheDir){$env:VICTORY_CACHE_DIR=$script:installPaths.CacheDir}
    } catch { $c.Status.Text='Selecione novamente a pasta do jogo.' }
}
if($script:configMigrated){$c.Status.Text=("Configuração migrada para {0}" -f $configPath)}
# Primeira execução: tenta achar o jogo na própria pasta do launcher, em Content, ou na pasta pai.
if([string]::IsNullOrWhiteSpace($c.Game.Text)){
    foreach($candidate in @($Repository,(Join-Path $Repository 'Content'),(Split-Path $Repository -Parent))){
        if(Test-Path -LiteralPath (Join-Path $candidate 'game_scarlett_master.exe') -PathType Leaf){
            $c.Game.Text=$candidate
            break
        }
    }
}
function Set-ProfileHint {
    $index=$c.Profile.SelectedIndex
    if($index -lt 0){return}
    $c.ProfileHint.Text=@(
        'Escolhe um perfil conforme a GPU e a RAM.',
        'Series X em 1440p. Maior detalhe e maior carga para a GPU.',
        'Series S. Reduz a carga gráfica com DLSS Quality em placas compatíveis.',
        'Series S. Prioriza memória e fluidez, sem Frame Generation.'
    )[$index]
}
$c.Profile.Add_SelectionChanged({Set-ProfileHint})
Set-ProfileHint
$c.Logs.Add_Click({
    $logFolder=$appLogs
    New-Item -ItemType Directory -Path $logFolder -Force | Out-Null
    if($script:lastOutput -and (Test-Path -LiteralPath $script:lastOutput)){
        Start-Process explorer.exe -ArgumentList ('/select,"{0}"' -f $script:lastOutput)
    }else{
        Start-Process explorer.exe -ArgumentList ('"{0}"' -f $logFolder)
    }
})
function Show-ShaderProgress([double]$Fraction,[string]$Color='#32BA78') {
    $width=[Math]::Max(0,$c.ShaderTrack.ActualWidth*$Fraction)
    $c.ShaderFill.Background=$Color
    if([Windows.SystemParameters]::ClientAreaAnimation -and !$env:FRANKENSTEIN_PREVIEW){
        $duration=[Windows.Duration]::new([TimeSpan]::FromMilliseconds(250))
        $animation=[Windows.Media.Animation.DoubleAnimation]::new($c.ShaderFill.ActualWidth,$width,$duration)
        $c.ShaderFill.BeginAnimation([Windows.FrameworkElement]::WidthProperty,$animation)
    }else{$c.ShaderFill.Width=$width}
}

function Invoke-CacheCommand([string[]]$Arguments) {
    $cache=Get-ShaderCacheDirectory ([bool]$c.Portable.IsChecked)
    if(!$cache){throw 'Cache não encontrado.'}
    $previous=$env:VICTORY_CACHE_DIR
    Push-Location $Repository
    try {
        $env:VICTORY_CACHE_DIR=$cache
        $raw=& $runtime cache @Arguments 2>&1 | Out-String
        if($LASTEXITCODE -ne 0){throw $raw.Trim()}
        $raw
    } finally {
        $env:VICTORY_CACHE_DIR=$previous
        Pop-Location
    }
}

function Read-CacheMetrics {
    try {
        if(Get-Process victory -ErrorAction SilentlyContinue){return $null}
        $cache=Get-ShaderCacheDirectory ([bool]$c.Portable.IsChecked)
        if(!$cache -or !(Test-Path -LiteralPath (Join-Path $cache 'shaders'))){return $null}
        $raw=Invoke-CacheCommand @('--status')
        $v=@{}
        foreach($line in ($raw -split "`r?`n")){
            $pair=$line -split '=',2
            if($pair.Count -eq 2 -and $pair[0] -match '^[a-z_]+$'){$v[$pair[0]]=$pair[1].Trim()}
        }
        if(!$v.ContainsKey('known_shaders') -or !$v.ContainsKey('cached_shaders')){return $null}
        [pscustomobject]@{
            KnownShaders=[int]$v['known_shaders']
            CachedShaders=[int]$v['cached_shaders']
            StaleShaders=[int]$v['stale_shaders']
            KnownPipelines=[int]$v['known_pipelines']
            WarmDone=[int]$v['warm_done']
            WarmBad=[int]$v['warm_bad']
            HostBytes=[uint64]$v['host_pipelines_bytes']
        }
    } catch { return $null }
}

function Refresh-ShaderState {
    $script:shaderMarker=$null
    try {
        $current=Resolve-GameDirectory $c.Game.Text
        $script:shaderMarker=Read-ShaderMarker $current ([bool]$c.Portable.IsChecked)
    } catch {}
    $portableShaders=Join-Path $portableHome 'cache\shaders'
    $c.ResetShaders.Visibility=if($c.Portable.IsChecked -and (Test-Path -LiteralPath $portableShaders)){ 'Visible' }else{'Collapsed'}
    # Durante um preparo o cache está sendo escrito: não tente medir cobertura
    # (o timer mostra a contagem ao vivo pelo log).
    $metrics=if($script:working){$null}else{Read-CacheMetrics}
    $c.Prepare.Content='_Preparar rápido'
    $c.PrepareFull.Content='Preparar _completo'
    if ($metrics -and $metrics.KnownShaders -gt 0) {
        $known=$metrics.KnownShaders; $cached=$metrics.CachedShaders
        $stale=$metrics.StaleShaders; $missing=[Math]::Max(0,$known-$cached)
        $pct=[Math]::Round(100.0*$cached/$known,1)
        $coverage=[Math]::Min(1.0,[Math]::Max(0.0,$cached/[double]$known))
        $color=if($stale -gt 0 -or $missing -gt 0){'#D9A441'}else{'#32BA78'}
        $script:shaderCoverage=$coverage; $script:shaderColor=$color
        $c.ShaderState.Text=('Shaders: {0:N0} / {1:N0} ({2:N1}%)' -f $cached,$known,$pct)
        $c.ShaderEta.Text=if($metrics.KnownPipelines -gt 0){('Warm: {0:N0} / {1:N0}' -f $metrics.WarmDone,$metrics.KnownPipelines)}else{'Warm: opcional'}
        $details=@()
        if($missing -gt 0){$details+=('Faltam {0:N0} shader(s).' -f $missing)}
        if($stale -gt 0){$details+=('{0:N0} entrada(s) antiga(s) — use Limpar cache antigo.' -f $stale)}
        if($metrics.WarmBad -gt 0){$details+=('{0:N0} pipeline(s) com falha.' -f $metrics.WarmBad)}
        if(!$details.Count){$details+=if($metrics.WarmDone -lt $metrics.KnownPipelines){'Shaders completos; warm de pipelines é opcional.'}else{'Shaders e pipelines completos.'}}
        $details+=('Biblioteca de PSOs: {0:N1} MB.' -f ($metrics.HostBytes/1MB))
        $c.ShaderDetail.Text=$details -join ' '
        Show-ShaderProgress $coverage $color
    } elseif ($script:shaderMarker) {
        $script:shaderCoverage=$null; $script:shaderColor='#D9A441'
        $c.ShaderState.Text='Preparo rápido concluído; cobertura ainda não medida'
        $c.ShaderEta.Text='Rápido feito'
        $c.ShaderDetail.Text='O runtime não retornou o status do cache. Use "Status do cache" para medir a cobertura real.'
        Show-ShaderProgress 0.5 '#D9A441'
    } else {
        $script:shaderCoverage=0.0; $script:shaderColor='#B51F42'
        $c.ShaderState.Text='Shaders ainda não preparados'
        $c.ShaderEta.Text='—'
        $c.ShaderDetail.Text='Use Preparar rápido para traduzir os shaders encontrados.'
        Show-ShaderProgress 0 '#B51F42'
    }
}
$c.ResetShaders.Add_Click({
    if(!$c.Portable.IsChecked -or $script:working -or (Get-Process victory -ErrorAction SilentlyContinue)){return}
    $choice=[Windows.MessageBox]::Show($window,'Mover os shaders e pipelines portáteis para uma pasta de backup? O próximo jogo carregará o cache novamente.','Limpar cache de shaders','YesNo','Question')
    if($choice -ne 'Yes'){return}
    $cache=Get-ShaderCacheDirectory $true
    $backup=Join-Path $portableHome ('cache-backup-' + [Guid]::NewGuid().ToString('N'))
    $moved=@()
    try {
        $cacheItem=Get-Item -LiteralPath $cache
        if($cacheItem.Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Cache portátil redirecionado.'}
        $paths=@(foreach($name in 'shaders','pipelines','frankenstein-preparo.json'){
            $item=Get-Item -LiteralPath (Join-Path $cache $name) -ErrorAction SilentlyContinue
            if($item){
                if($item.Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Uma pasta do cache está redirecionada.'}
                $item.Name
            }
        })
        if(!$paths.Count){return}
        New-Item -Path $backup -ItemType Directory | Out-Null
        foreach($name in $paths){
            Move-Item -LiteralPath (Join-Path $cache $name) -Destination $backup
            $moved+=$name
        }
        Refresh-ShaderState
        $c.Status.Text='Cache arquivado na pasta portátil.'
    } catch {
        foreach($name in $moved){Move-Item -LiteralPath (Join-Path $backup $name) -Destination $cache -ErrorAction SilentlyContinue}
        Refresh-ShaderState
        $c.Status.Text=$_.Exception.Message
    }
})
$c.Portable.Add_Checked({if(!$script:working){Refresh-ShaderState; Update-InstallationSummary}})
$c.Portable.Add_Unchecked({if(!$script:working){Refresh-ShaderState; Update-InstallationSummary}})
$c.Game.Add_LostKeyboardFocus({if(!$script:working){Refresh-ShaderState}})
function Get-ProfileDisplay {
    if(!$c.Profile.SelectedItem){return ''}
    $labels=@('Auto','Qualidade','Equilibrado','Leve')
    if($c.Profile.SelectedIndex -eq 0){
        try {
            $advice=Get-HardwareAdvice
            if($null -ne $advice.Index){
                $script:profileResolutionTooltip=("GPU: {0} ({1}) · RAM: {2} → recomendado: {3}. {4}" -f $advice.Gpu,$advice.VramText,$advice.RamText,$labels[$advice.Index],$advice.Reason)
                return ("Auto → {0}" -f $labels[$advice.Index])
            }
        } catch {}
    }
    $script:profileResolutionTooltip=''
    return [string]$c.Profile.SelectedItem.Content
}

function Update-InstallationSummary {
    $c.InstallState.Text=if($c.Game.Text){'Pasta do jogo selecionada'}else{'Selecione a pasta do jogo em Configurações.'}
    if($c.Profile.SelectedItem){
        $c.ProfileState.Text="Perfil · $(Get-ProfileDisplay)"
        $c.ProfileState.ToolTip=$script:profileResolutionTooltip
    }
    try {
        $cache=Get-ShaderCacheDirectory ([bool]$c.Portable.IsChecked)
        if($cache){
            $name=Split-Path -Leaf $cache
            $warm=Test-Path -LiteralPath (Join-Path $cache 'shaders') -PathType Container
            $state=if($warm){'aquecido'}elseif($name -eq 'cache-fox'){'existente'}else{''}
            $c.CacheState.Text="Cache: $name$(if($state){" · $state"})"
            $c.CacheState.ToolTip=$cache
        }else{
            $c.CacheState.Text='Cache: definido pelo victory.toml'
            $c.CacheState.ToolTip=''
        }
    } catch {
        $c.CacheState.Text='Cache: não foi possível ler o caminho'
        $c.CacheState.ToolTip=''
    }
}
$c.Game.Add_TextChanged({Update-InstallationSummary})
$c.Profile.Add_SelectionChanged({Update-InstallationSummary})
$c.SettingsBack.Add_Click({Show-LauncherPage 'Main'})

# ---- Página Instalação: verificação dos cinco passos, pastas e atalhos ----
function Get-NvidiaDirectory {
    if($script:installPaths.NvidiaDir){return $script:installPaths.NvidiaDir}
    Join-Path $Repository 'nvidia-sdk\Streamline\bin\x64'
}
function Get-MenuSettingsPath {
    if($c.Portable.IsChecked){ return (Join-Path $portableHome 'victory-settings.txt') }
    $menuHome=if($env:VICTORY_HOME){$env:VICTORY_HOME}else{Join-Path $env:LOCALAPPDATA 'victory'}
    Join-Path $menuHome 'victory-settings.txt'
}
function Get-HardwareAdvice {
    $gpu=$null; $vramMb=$null
    try {
        $smi=Get-Command nvidia-smi -ErrorAction SilentlyContinue
        if($smi){
            $line=& $smi.Source --query-gpu=name,memory.total --format=csv,noheader,nounits 2>$null | Select-Object -First 1
            if($line -match '^\s*(.+?),\s*(\d+)\s*$'){ $gpu=$Matches[1].Trim(); $vramMb=[int]$Matches[2] }
        }
    } catch {}
    if(!$vramMb){
        try {
            $vc=Get-CimInstance Win32_VideoController -ErrorAction Stop | Where-Object { $_.AdapterRAM -gt 0 } | Sort-Object AdapterRAM -Descending | Select-Object -First 1
            if($vc){ $gpu=$vc.Name; $vramMb=[math]::Round($vc.AdapterRAM/1MB) }
        } catch {}
    }
    # WMI's AdapterRAM stops at 4 GB on many cards; the engine's own budget (last log) is truer when present.
    $log=Get-LastEngineLog
    if($log){
        try {
            $hit=Select-String -LiteralPath $log -Pattern "the card's own: budget (\d+) MB" | Select-Object -Last 1
            if($hit -and [int]$hit.Matches[0].Groups[1].Value -gt [int]$vramMb){ $vramMb=[int]$hit.Matches[0].Groups[1].Value }
        } catch {}
    }
    $ramGb=$null
    try { $cs=Get-CimInstance Win32_ComputerSystem -ErrorAction Stop; $ramGb=[math]::Round($cs.TotalPhysicalMemory/1GB,0) } catch {}
    $name=if($gpu){$gpu}else{'GPU não identificada'}
    $vramText=if($vramMb){('{0:N1} GB' -f ($vramMb/1024))}else{'VRAM não lida'}
    $ramText=if($ramGb){('{0} GB' -f $ramGb)}else{'RAM não lida'}
    $index=$null; $reason=''
    if($vramMb -and $ramGb){
        if($vramMb -ge 9500 -and $ramGb -ge 24){$index=1; $reason='Series X 1440p com DLSS Quality e FG 2x: é o perfil medido na casa do Jason.'}
        elseif($vramMb -ge 7500 -and $ramGb -ge 16){$index=2; $reason='Equilibrado: Series S com DLSS Quality cabe em 8–10 GB de VRAM e 16 GB de RAM.'}
        else{$index=3; $reason='Leve: menos VRAM e sem Frame Generation, para 8 GB ou 16 GB de RAM.'}
    }
    [pscustomobject]@{Gpu=$name;VramMb=$vramMb;RamGb=$ramGb;VramText=$vramText;RamText=$ramText;Index=$index;Reason=$reason}
}
function Update-HardwareAdvice {
    $advice=Get-HardwareAdvice
    $labels=@('Auto','Qualidade','Equilibrado','Leve')
    if($null -eq $advice.Index){
        $c.HardwareAdvice.Text=("GPU: {0} ({1}) · RAM: {2}. Não foi possível recomendar." -f $advice.Gpu,$advice.VramText,$advice.RamText)
        $c.HardwareAdvice.Tag=$null; $c.ApplyAdvice.IsEnabled=$false; return
    }
    $c.HardwareAdvice.Text=("GPU: {0} ({1}) · RAM: {2} → recomendado: {3}. {4}" -f $advice.Gpu,$advice.VramText,$advice.RamText,$labels[$advice.Index],$advice.Reason)
    $c.HardwareAdvice.Tag=$advice.Index
    $c.ApplyAdvice.IsEnabled=($c.Profile.SelectedIndex -ne $advice.Index)
}
function Get-LastEngineLog {
    $candidates=@()
    foreach($dir in @((Join-Path $env:LOCALAPPDATA 'victory\logs'),(Join-Path $Repository 'logs'))){
        if(!(Test-Path -LiteralPath $dir)){continue}
        $candidates += Get-ChildItem -LiteralPath $dir -Filter 'victory-nvidia-*.log' -File -ErrorAction SilentlyContinue
    }
    $candidates=$candidates | Sort-Object LastWriteTime -Descending
    foreach($file in $candidates){
        try{ if(Select-String -LiteralPath $file.FullName -Pattern 'draws/frame' -SimpleMatch -Quiet){ return $file.FullName } }catch{}
    }
    if($candidates.Count -gt 0){ return $candidates[0].FullName }
    $null
}
function Get-LogDiagnosis {
    $path=Get-LastEngineLog
    if(!$path){ return [pscustomobject]@{Text='Nenhum log do motor encontrado ainda. Jogue ou prepare uma vez para gerar o primeiro.';Severity='Info';Path=$null} }
    $count=@(Select-String -LiteralPath $path -Pattern '0x8007000E' -SimpleMatch -ErrorAction SilentlyContinue).Count
    $removed=@(Select-String -LiteralPath $path -Pattern '0x887A0005','0x887A0006' -SimpleMatch -ErrorAction SilentlyContinue).Count
    $capped=@(Select-String -LiteralPath $path -Pattern 'host view heap capped at' -SimpleMatch -ErrorAction SilentlyContinue).Count
    $budget=@(Select-String -LiteralPath $path -Pattern 'above the budget','over budget' -SimpleMatch -ErrorAction SilentlyContinue).Count
    $dll=@(Select-String -LiteralPath $path -Pattern 'outside the host policy' -SimpleMatch -ErrorAction SilentlyContinue).Count
    $parts=@(); $worst='Info'
    if($removed -gt 0){
        $parts+=("Placa removida (0x887A0005/6): {0} ocorrência(s). Feche navegador/overlays, aumente o pagefile e use Equilibrado ou Leve." -f $removed)
        $worst='Erro'
    }
    if($count -gt 0){
        $parts+=("Recusa de pipeline 0x8007000E: {0}. É o PSO 7f61193d2c0e5f22 conhecido do driver 621.40 — não impede jogar; anote se aparecer no meio da partida." -f $count)
        if($worst -eq 'Info'){$worst='Aviso'}
    }
    if($budget -gt 0){
        $parts+=("VRAM acima do orçamento: {0}. Reduza o perfil (Equilibrado/Leve) ou o Texture Room." -f $budget)
        if($worst -eq 'Info'){$worst='Aviso'}
    }
    if($dll -gt 0){ $parts+=("DLL fora da política do host: {0} (ex.: FidelityFX da AMD). Sem uso de FSR, pode ignorar." -f $dll) }
    if($capped -gt 0){ $parts+='Heap de descritores capado (normal na NVIDIA): o motor lê o null slot; sem ação.' }
    if($parts.Count -eq 0){ $parts+='Nenhum dos erros conhecidos apareceu no último log. Se algo falhou, use "Abrir log" para ver a última linha.' }
    [pscustomobject]@{Text=($parts -join ' ');Severity=$worst;Path=$path}
}
function Show-LogDiagnosis {
    $d=Get-LogDiagnosis
    $c.InstallDiagnosis.Text=$d.Text
    $c.InstallDiagnosis.Foreground=switch($d.Severity){'Erro'{'#FF6B6B'}'Aviso'{'#E0B341'}default{'#BEBEBE'}}
    if($d.Path){$c.InstallLog.ToolTip=$d.Path}
}
function Show-InstallNote([string]$Text) {
    if([string]::IsNullOrWhiteSpace($Text)){$c.InstallNoteCard.Visibility='Collapsed';return}
    $c.InstallNote.Text=$Text
    $c.InstallNoteCard.Visibility='Visible'
}
function Get-InstallStatus {
    $gameOk=$false; $gameText='Nenhuma pasta escolhida.'
    if(![string]::IsNullOrWhiteSpace($c.Game.Text)){
        try{$gameText=Resolve-GameDirectory $c.Game.Text; $gameOk=$true}catch{$gameText=$_.Exception.Message}
    }
    $engineOk=Test-Path -LiteralPath $runtime -PathType Leaf
    $engineText=if($engineOk){('v{0} · {1} · {2}' -f $appVersion,(Get-FileHash -LiteralPath $runtime -Algorithm SHA256).Hash.Substring(0,12),$runtime)}else{'Não encontrado em '+$runtime}
    $nvidia=Get-NvidiaDirectory
    $dlss=Test-Path -LiteralPath (Join-Path $nvidia 'nvngx_dlss.dll') -PathType Leaf
    $dlssg=Test-Path -LiteralPath (Join-Path $nvidia 'nvngx_dlssg.dll') -PathType Leaf
    $nvidiaOk=$dlss -and $dlssg
    $nvidiaText=if($nvidiaOk){'DLSS e geração de quadros presentes · '+$nvidia}elseif($dlss){'Falta nvngx_dlssg.dll · '+$nvidia}else{'Arquivos ausentes · '+$nvidia}
    $cache=Get-ShaderCacheDirectory ([bool]$c.Portable.IsChecked)
    $shaderOk=$false; $shaderText='Cache não definido.'
    if($cache){
        $total=0
        try{$m=Get-Content -LiteralPath (Join-Path $cache 'frankenstein-preparo.json') -Raw|ConvertFrom-Json; $total=[int]$m.Shaders}catch{}
        $has=Test-Path -LiteralPath (Join-Path $cache 'shaders') -PathType Container
        $shaderOk=$has
        $shaderText=if($has -and $total -gt 0){('{0:N0} shaders preparados · {1}' -f $total,$cache)}elseif($has){'Cache com shaders (contagem não registrada) · '+$cache}else{'Sem preparo concluído · '+$cache}
    }
    $desktop=Join-Path ([Environment]::GetFolderPath('Desktop')) 'Frankenstein.lnk'
    $menu=Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Frankenstein.lnk'
    $shortcutOk=(Test-Path -LiteralPath $desktop) -and (Test-Path -LiteralPath $menu)
    $shortcutText=if($shortcutOk){'Área de trabalho e Menu Iniciar'}else{'Atalhos ausentes: clique em Refazer atalhos.'}
    [pscustomobject]@{GameOk=$gameOk;GameText=$gameText;EngineOk=$engineOk;EngineText=$engineText;NvidiaOk=$nvidiaOk;NvidiaText=$nvidiaText;ShaderOk=$shaderOk;ShaderText=$shaderText;ShortcutOk=$shortcutOk;ShortcutText=$shortcutText}
}
function Set-InstallLine($Block,[bool]$Ok,[string]$Text) {
    $Block.Text=("{0}  {1}" -f $(if($Ok){'✓'}else{'✗'}),$Text)
    $Block.Foreground=if($Ok){'#32BA78'}else{'#FF6B6B'}
}
function Update-InstallPage {
    $s=Get-InstallStatus
    Set-InstallLine $c.InstallGameState $s.GameOk $s.GameText
    Set-InstallLine $c.InstallEngineState $s.EngineOk $s.EngineText
    Set-InstallLine $c.InstallNvidiaState $s.NvidiaOk $s.NvidiaText
    Set-InstallLine $c.InstallShaderState $s.ShaderOk $s.ShaderText
    Set-InstallLine $c.InstallShortcutState $s.ShortcutOk $s.ShortcutText
    $c.InstallDataPath.Text=if($script:installPaths.DataDir){$script:installPaths.DataDir}else{Join-Path (Join-Path $env:LOCALAPPDATA 'victory') 'data'}
    $c.InstallCachePath.Text=if($script:installPaths.CacheDir){$script:installPaths.CacheDir}else{[string](Get-ShaderCacheDirectory $false)}
    $c.InstallNvidiaPath.Text=Get-NvidiaDirectory
    $c.InstallConfigPath.Text=Get-MenuSettingsPath
    $c.InstallCoverPath.Text=if($script:installPaths.CoverPath){$script:installPaths.CoverPath}else{'sem capa escolhida'}
}
function Save-AppConfig {
    $gamePath=$c.Game.Text
    try{$gamePath=Resolve-GameDirectory $c.Game.Text}catch{}
    $preparePercent=$prepareCpuPercents[[Math]::Max(0,[Math]::Min($prepareCpuPercents.Count-1,$c.PrepareCpu.SelectedIndex))]
    $object=@{GamePath=$gamePath;ProfileIndex=$c.Profile.SelectedIndex;Portable=[bool]$c.Portable.IsChecked;MouseKeys=[bool]$c.MouseKeys.IsChecked;PreparePercent=$preparePercent}
    foreach($key in $script:installPaths.Keys){$object[$key]=$script:installPaths[$key]}
    $object | ConvertTo-Json | Set-Content -LiteralPath $configPath -Encoding UTF8
}
function Choose-Folder([string]$Title,[string]$Current) {
    Add-Type -AssemblyName System.Windows.Forms
    $dialog=New-Object Windows.Forms.FolderBrowserDialog
    $dialog.Description=$Title
    if($Current -and (Test-Path -LiteralPath $Current -PathType Container)){$dialog.SelectedPath=$Current}
    try{if($dialog.ShowDialog() -eq 'OK'){return $dialog.SelectedPath}}finally{$dialog.Dispose()}
    $null
}
function Set-InstallPath([string]$Key,[string]$Title) {
    $path=Choose-Folder $Title ([string]$script:installPaths[$Key])
    if(!$path){return}
    $script:installPaths[$Key]=$path
    if($Key -eq 'CacheDir'){$env:VICTORY_CACHE_DIR=$path; Refresh-ShaderState}
    Save-AppConfig
    Update-InstallPage
    Show-InstallNote ''
}
function Open-InstallPath([string]$Key,[string]$Default) {
    $path=if($script:installPaths[$Key]){$script:installPaths[$Key]}else{$Default}
    if($path -and (Test-Path -LiteralPath $path)){Start-Process explorer.exe -ArgumentList ('"{0}"' -f $path)}
    else{Show-InstallNote ("Pasta não encontrada: {0}" -f $path)}
}
function Set-InstallShortcuts {
    $target=Join-Path $Repository 'Frankenstein.exe'
    if(!(Test-Path -LiteralPath $target -PathType Leaf)){throw 'Frankenstein.exe não encontrado na raiz.'}
    $shell=New-Object -ComObject WScript.Shell
    $places=@((Join-Path ([Environment]::GetFolderPath('Desktop')) 'Frankenstein.lnk'),(Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Frankenstein.lnk'))
    foreach($place in $places){
        New-Item -ItemType Directory -Path (Split-Path -Parent $place) -Force | Out-Null
        $link=$shell.CreateShortcut($place)
        $link.TargetPath=$target
        $link.WorkingDirectory=$Repository
        $link.IconLocation=Join-Path $PSScriptRoot 'Frankenstein.ico'
        $link.Description='Frankenstein — VIctory para NVIDIA'
        $link.Save()
    }
    '{0} atalhos criados.' -f $places.Count
}
$script:installProc=$null
$script:installLog=$null
$script:installTimer=[Windows.Threading.DispatcherTimer]::new()
$script:installTimer.Interval=[TimeSpan]::FromSeconds(2)
$script:installTimer.Add_Tick({
    if($script:installProc -and $script:installProc.HasExited){
        $script:installTimer.Stop()
        $code=$script:installProc.ExitCode
        $script:installProc.Dispose(); $script:installProc=$null
        $c.InstallFetchNvidia.IsEnabled=$true
        Update-InstallPage
        if($code -eq 0){Show-InstallNote 'Arquivos da NVIDIA baixados e verificados. O passo III está pronto.'}
        else{$c.InstallNoteCard.Visibility='Visible'; $c.InstallNote.Text=("O download parou (exit code {0}). Detalhes em {1}" -f $code,$script:installLog)}
    }
})
$c.InstallBack.Add_Click({Show-LauncherPage 'Main'})
$c.InstallPickGame.Add_Click({
    $path=Choose-Folder 'Pasta do jogo (game_scarlett_master.exe)' $c.Game.Text
    if($path){$c.Game.Text=$path; try{Save-AppConfig; Update-InstallationSummary; $c.Status.Text='Pasta do jogo: '+$path}catch{$c.Status.Text=$_.Exception.Message}; Update-InstallPage}
})
$c.InstallCheckEngine.Add_Click({try{Update-InstallPage; Show-InstallNote ((Get-InstallStatus).EngineText)}catch{Show-InstallNote $_.Exception.Message}})
$c.InstallOpenEngine.Add_Click({try{if(Test-Path -LiteralPath $runtime){Start-Process explorer.exe -ArgumentList ('/select,"{0}"' -f $runtime)}else{throw 'Motor não encontrado.'}}catch{Show-InstallNote $_.Exception.Message}})
$c.InstallFetchNvidia.Add_Click({
    try{
        if($script:installProc -and !$script:installProc.HasExited){throw 'O download já está em andamento.'}
        $fetch=Join-Path $Repository 'scripts\get-nvidia-sdks.ps1'
        if(!(Test-Path -LiteralPath $fetch)){throw 'get-nvidia-sdks.ps1 não encontrado.'}
        New-Item -ItemType Directory -Path $appLogs -Force | Out-Null
        $script:installLog=Join-Path $appLogs ('nvidia-'+(Get-Date -Format 'yyyyMMdd-HHmmss')+'.log')
        Show-InstallNote ("Baixando os arquivos da NVIDIA... o progresso vai para {0}" -f $script:installLog)
        $script:installProc=Start-Process powershell.exe -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -To "{1}"' -f $fetch,(Get-NvidiaDirectory)) -WindowStyle Hidden -PassThru -RedirectStandardOutput $script:installLog -RedirectStandardError ($script:installLog+'.err')
        [void]$script:installProc.Handle
        $script:installTimer.Start()
        $c.InstallFetchNvidia.IsEnabled=$false
    }catch{Show-InstallNote $_.Exception.Message}
})
$c.InstallOpenNvidia.Add_Click({try{Open-InstallPath 'NvidiaDir' (Get-NvidiaDirectory)}catch{Show-InstallNote $_.Exception.Message}})
$c.InstallPrepare.Add_Click({try{Start-LauncherAction 'Prepare'; Show-LauncherPage 'Main'; Show-InstallNote ''}catch{Show-InstallNote $_.Exception.Message}})
$c.InstallOpenLog.Add_Click({try{if($script:installLog -and (Test-Path -LiteralPath $script:installLog)){Start-Process notepad.exe -ArgumentList ('"{0}"' -f $script:installLog)}else{Start-Process explorer.exe -ArgumentList ('"{0}"' -f $appLogs)}}catch{Show-InstallNote $_.Exception.Message}})
$c.InstallShortcuts.Add_Click({try{Show-InstallNote (Set-InstallShortcuts); Update-InstallPage}catch{Show-InstallNote $_.Exception.Message}})
$c.InstallPickData.Add_Click({try{Set-InstallPath 'DataDir' 'Pasta de dados (saves e logs)'}catch{Show-InstallNote $_.Exception.Message}})
$c.InstallOpenData.Add_Click({try{Open-InstallPath 'DataDir' (Join-Path (Join-Path $env:LOCALAPPDATA 'victory') 'data')}catch{Show-InstallNote $_.Exception.Message}})
$c.InstallPickCache.Add_Click({try{Set-InstallPath 'CacheDir' 'Pasta do cache de shaders'}catch{Show-InstallNote $_.Exception.Message}})
$c.InstallOpenCache.Add_Click({try{Open-InstallPath 'CacheDir' ([string](Get-ShaderCacheDirectory $false))}catch{Show-InstallNote $_.Exception.Message}})
$c.InstallPickNvidia.Add_Click({try{Set-InstallPath 'NvidiaDir' 'Pasta dos arquivos da NVIDIA (bin\x64)'}catch{Show-InstallNote $_.Exception.Message}})
$c.InstallOpenNvidiaDir.Add_Click({try{Open-InstallPath 'NvidiaDir' (Get-NvidiaDirectory)}catch{Show-InstallNote $_.Exception.Message}})
$c.InstallOpenConfig.Add_Click({try{$path=Get-MenuSettingsPath; if(Test-Path -LiteralPath $path){Start-Process notepad.exe -ArgumentList ('"{0}"' -f $path)}else{Start-Process explorer.exe -ArgumentList ('"{0}"' -f (Split-Path -Parent $path))}}catch{Show-InstallNote $_.Exception.Message}})
$c.InstallPickCover.Add_Click({try{Set-InstallPath 'CoverPath' 'Pasta da capa do launcher'}catch{Show-InstallNote $_.Exception.Message}})
$c.InstallOpenCover.Add_Click({try{Open-InstallPath 'CoverPath' $PSScriptRoot}catch{Show-InstallNote $_.Exception.Message}})
$c.InstallRepair.Add_Click({
    try{
        $notes=@()
        $s=Get-InstallStatus
        if(-not $s.ShortcutOk){$notes+=(Set-InstallShortcuts)}
        if(-not $s.NvidiaOk){
            $c.InstallFetchNvidia.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Button]::ClickEvent))
            $notes+='Arquivos da NVIDIA: download iniciado.'
        }
        if(-not $s.ShaderOk){
            Start-LauncherAction 'Prepare'
            $notes+='Preparo de shaders iniciado.'
            Show-LauncherPage 'Main'
        }
        Update-InstallPage
        Show-InstallNote (($notes -join ' '))
    }catch{Show-InstallNote $_.Exception.Message}
})
$c.InstallPortable.Add_Click({
    try{
        $choice=[Windows.MessageBox]::Show($window,'Copiar configurações, bindings e os saves atuais para a pasta do launcher? O progresso existente será copiado e um backup será mantido.','Frankenstein','YesNo','Question')
        if($choice -ne 'Yes'){return}
        $appHome=Join-Path $PSScriptRoot 'frankenstein'
        $oldData=Join-Path (Join-Path $env:LOCALAPPDATA 'victory') 'data'
        $newData=Join-Path $appHome 'data'
        $newGame=Join-Path $newData '7952987A'
        $oldGame=Join-Path $oldData '7952987A'
        $hadData=Test-Path -LiteralPath $newGame
        if($hadData){
            $safety=Join-Path $appHome ('data-backup-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
            Copy-Item -LiteralPath $newData -Destination $safety -Recurse -Force
        }
        foreach($sub in 'cache','data'){New-Item -ItemType Directory -Path (Join-Path $appHome $sub) -Force | Out-Null}
        if(Test-Path -LiteralPath $configPath){Copy-Item -LiteralPath $configPath -Destination (Join-Path $appHome 'Frankenstein-local.json') -Force}
        $bindings=Get-BindingsPath
        if(Test-Path -LiteralPath $bindings){Copy-Item -LiteralPath $bindings -Destination (Join-Path $appHome 'bindings.ini') -Force}
        if(Test-Path -LiteralPath $oldGame){
            if($hadData){Move-Item -LiteralPath $newGame -Destination ($newGame + '-antes-migracao-' + (Get-Date -Format 'yyyyMMdd-HHmmss')) -Force}
            New-Item -ItemType Directory -Path $newData -Force | Out-Null
            Copy-Item -LiteralPath $oldGame -Destination $newData -Recurse -Force
        }
        $c.Portable.IsChecked=$true
        $script:installPaths.Remove('CacheDir'); $script:installPaths.Remove('DataDir')
        Save-AppConfig; Refresh-ShaderState; Update-InstallPage
        $savesNote=if(Test-Path -LiteralPath (Join-Path $newData '7952987A\saves')){'saves copiados para o modo portátil'}else{'sem saves locais para copiar'}
        Show-InstallNote ("Modo portátil ligado: dados e cache em {0}; {1}." -f $appHome,$savesNote)
    }catch{Show-InstallNote $_.Exception.Message}
})
$c.InstallDefaults.Add_Click({
    try{
        $script:installPaths.Clear()
        if($env:VICTORY_CACHE_DIR){Remove-Item Env:VICTORY_CACHE_DIR -ErrorAction SilentlyContinue}
        $c.Portable.IsChecked=$false
        Save-AppConfig; Refresh-ShaderState; Update-InstallPage
        Show-InstallNote 'Pastas padrão restauradas.'
    }catch{Show-InstallNote $_.Exception.Message}
})
$c.ApplyAdvice.Add_Click({
    try{
        $idx=$c.HardwareAdvice.Tag
        if($null -eq $idx){return}
        $c.Profile.SelectedIndex=[int]$idx
        Set-ProfileHint
        Update-InstallationSummary
        Save-AppConfig
        Update-HardwareAdvice
        $c.HardwareAdvice.Foreground='#32BA78'
        $c.HardwareAdvice.Text=("Perfil aplicado: {0}. {1}" -f @('Auto','Qualidade','Equilibrado','Leve')[[int]$idx],$c.ProfileHint.Text)
    }catch{$c.Status.Text=$_.Exception.Message}
})
$c.InstallDiagnose.Add_Click({
    try{Show-LogDiagnosis}
    catch{$c.InstallDiagnosis.Text=$_.Exception.Message}
})
$c.SettingsDone.Add_Click({
    try {
        $gameDirectory=Resolve-GameDirectory $c.Game.Text
        $preparePercent=$prepareCpuPercents[[Math]::Max(0,[Math]::Min($prepareCpuPercents.Count-1,$c.PrepareCpu.SelectedIndex))]
        $null=Resolve-GameDirectory $c.Game.Text
        Save-AppConfig
        Refresh-ShaderState
        $c.Status.Text='Configurações salvas.'
        Show-LauncherPage 'Main'
    } catch {$c.Status.Text=$_.Exception.Message}
})
$c.OpenBindings.Add_Click({
    try {
        $path=Ensure-Bindings
        Start-Process notepad.exe -ArgumentList ('"{0}"' -f $path)
        $c.Status.Text="Editando $path"
    } catch {$c.Status.Text=$_.Exception.Message}
})
$c.GcCache.Add_Click({
    if($script:working){return}
    if(Get-Process victory -ErrorAction SilentlyContinue){$c.Status.Text='Feche o jogo antes do GC.';return}
    try {
        $cache=Get-ShaderCacheDirectory ([bool]$c.Portable.IsChecked)
        if(!$cache){throw 'Cache não encontrado.'}
        $dry=Invoke-CacheCommand @()
        if($dry -notmatch 'stale'){throw 'O runtime não retornou o estado do GC.'}
        if($dry -match '\b0\s+stale\b'){
            $c.Status.Text='Nada a limpar no cache de shaders.'
            return
        }
        $choice=[Windows.MessageBox]::Show($window,($dry.Trim()+"`n`nRemover essas entradas órfãs? Elas serão re-traduzidas se o jogo precisar."),'Limpar cache antigo','YesNo','Question')
        if($choice -ne 'Yes'){return}
        $applied=Invoke-CacheCommand @('--apply')
        $c.Status.Text=($applied.Trim().Split("`n") | Select-Object -Last 1)
        Refresh-ShaderState
    } catch {$c.Status.Text=$_.Exception.Message}
})
$c.PackPipelines.Add_Click({
    if($script:working){return}
    if(Get-Process victory -ErrorAction SilentlyContinue){$c.Status.Text='Feche o jogo antes de compactar.';return}
    try {
        $cache=Get-ShaderCacheDirectory ([bool]$c.Portable.IsChecked)
        if(!$cache){throw 'Cache não encontrado.'}
        $dry=Invoke-CacheCommand @('--compact')
        if($dry -match 'already compact'){
            $c.Status.Text='Pipelines já estão compactados.'
            return
        }
        $choice=[Windows.MessageBox]::Show($window,($dry.Trim()+"`n`nReescrever agora? O arquivo antigo fica como .bak."),'Compactar pipelines','YesNo','Question')
        if($choice -ne 'Yes'){return}
        $applied=Invoke-CacheCommand @('--compact','--apply')
        $c.Status.Text=($applied.Trim().Split("`n") | Select-Object -Last 1)
        Refresh-ShaderState
    } catch {$c.Status.Text=$_.Exception.Message}
})
$c.CacheStatus.Add_Click({
    if($script:working){return}
    if(Get-Process victory -ErrorAction SilentlyContinue){$c.Status.Text='Feche o jogo antes de ver o status.';return}
    try {
        $cache=Get-ShaderCacheDirectory ([bool]$c.Portable.IsChecked)
        if(!$cache){throw 'Cache não encontrado.'}
        $raw=Invoke-CacheCommand @('--status')
        $v=@{}
        foreach($line in ($raw -split "`r?`n")){
            $pair=$line -split '=',2
            if($pair.Count -eq 2 -and $pair[0] -match '^[a-z_]+$'){$v[$pair[0]]=$pair[1].Trim()}
        }
        $known=[int]$v['known_shaders']; $cached=[int]$v['cached_shaders']; $stale=[int]$v['stale_shaders']
        $pipes=[int]$v['known_pipelines']; $warm=[int]$v['warm_done']; $bad=[int]$v['warm_bad']
        $hostMb=[math]::Round(([double]$v['host_pipelines_bytes'])/1MB,1)
        $pct=if($known -gt 0){[math]::Round(100.0*$cached/$known,1)}else{0}
        $missing=[Math]::Max(0,$known-$cached)
        $label=if($known -eq 0){'Sem dados de jogo ainda'}
            elseif($stale -gt 0){'Parcial: há entradas antigas (use GC)'}
            elseif($missing -gt 0){'Quase completo: faltam '+$missing+' shader(s)'}
            else{'Shaders completos para o que já foi jogado'}
        $warmText=if($pipes -gt 0){'Warm registrado: '+$warm+' de '+$pipes+' pipelines conhecidos'}else{'Sem lista de pipelines ainda'}
        $msg="Cache: $cache`n`nShaders atendidos: $cached de $known ($pct%)`nShaders faltando: $missing`nEntradas antigas: $stale`n`n$warmText`nPipelines com falha: $bad`nBiblioteca de PSOs: $hostMb MB`n`nStatus: $label"
        [Windows.MessageBox]::Show($window,$msg,'Status do cache','OK','Information') | Out-Null
        $c.Status.Text=$label
    } catch {$c.Status.Text=$_.Exception.Message}
})
Update-InstallationSummary
$window.Add_Loaded({Refresh-ShaderState})
$c.ShaderTrack.Add_SizeChanged({if(!$script:working){$coverage=if($null -ne $script:shaderCoverage){$script:shaderCoverage}elseif($script:shaderMarker){0.5}else{0}; $color=if($script:shaderColor){$script:shaderColor}else{'#B51F42'}; Show-ShaderProgress $coverage $color}})

$timer=[Windows.Threading.DispatcherTimer]::new()
$timer.Interval=[TimeSpan]::FromSeconds(1)
$timer.Add_Tick({
    if(!$script:child){ $timer.Stop(); return }
    if($script:child.HasExited){
        $timer.Stop()
        $script:child.WaitForExit()
        $code=$script:child.ExitCode
        $script:child.Dispose()
        $script:child=$null
        $c.Status.Text=if($null -eq $code){'Resultado indisponível. Abra os logs.'}elseif($code -eq 0){
            if($script:mode -eq 'Prepare'){'Preparo rápido concluído. Confira a cobertura do cache.'}
            elseif($script:mode -eq 'PrepareFull'){'Preparo completo concluído. Confira a cobertura e as falhas.'}
            else{'Jogo encerrado.'}
        }else{"Falha (código $code). Abra o log da operação."}
        if($code -eq 0 -and $script:mode -in @('Prepare','PrepareFull')){Save-PrepareTotal}
        $script:working=$false
        $c.CancelPrepare.Visibility='Collapsed'
        $c.ResetShaders.IsEnabled=$true
        $c.Play.IsEnabled=$c.Prepare.IsEnabled=$c.PrepareFull.IsEnabled=$c.Game.IsEnabled=$c.Browse.IsEnabled=$c.Portable.IsEnabled=$true
        if($script:mode -in @('Prepare','PrepareFull')){Refresh-ShaderState}
    }else{
        $seconds=[int]((Get-Date)-$script:began).TotalSeconds
        $c.Status.Text="$script:activity · $seconds s"
        if($script:mode -eq 'Play' -and !$script:effectiveProfile){
            $effective=Get-Content -LiteralPath $script:childLog -TotalCount 35 -ErrorAction SilentlyContinue |
                Where-Object {$_ -like 'VICTORY_PROFILE_EFFECTIVE: *'} | Select-Object -First 1
            if($effective){
                $c.ProfileState.Text=$effective.Substring('VICTORY_PROFILE_EFFECTIVE: '.Length)
                $script:effectiveProfile=$true
            }
        }
        if($script:mode -in @('Prepare','PrepareFull')){
            $progress=Get-PrepareProgress $script:childLog
            if($progress){
                $script:prepareCurrent=$progress.Current
                if($null -ne $progress.Failed){$script:prepareFailed=$progress.Failed}
                $total=[int]$script:prepareTotal
                if($total -le 0 -and $null -ne $progress.Failed){$total=$progress.Current}
                if($progress.Current -gt $total -and $null -ne $progress.Failed){
                    $total=$progress.Current
                    $script:prepareTotal=$total
                }
                if($total -gt 0){
                    $missing=[Math]::Max(0,$total-$progress.Current)
                    $c.ShaderState.Text=('Shaders atendidos: {0:N0} / {1:N0}' -f $progress.Current,$total)
                    $c.ShaderEta.Text=if($missing -gt 0){('Faltam {0:N0}' -f $missing)}else{'Shaders OK'}
                    Show-ShaderProgress ([Math]::Min(1.0,$progress.Current/[double]$total)) '#32BA78'
                    $detail=@()
                    if($missing -gt 0){$detail+=('Faltam {0:N0} shader(s) para o total da última preparação.' -f $missing)}
                    else{$detail+='Shaders traduzidos; o warm de pipelines, se pedido, continua.'}
                    if($null -ne $progress.Failed -and $progress.Failed -gt 0){$detail+=('{0:N0} não traduzem.' -f $progress.Failed)}
                    $c.ShaderDetail.Text=$detail -join ' '
                }else{
                    $c.ShaderState.Text=('Shaders atendidos: {0:N0}' -f $progress.Current)
                    $c.ShaderEta.Text='Total ainda não medido'
                    $c.ShaderDetail.Text='O total da última preparação ainda não foi encontrado; a contagem de traduzidos está ao vivo.'
                    $phase=($seconds % 14)/14.0
                    Show-ShaderProgress (.17 + .12*[Math]::Sin($phase*6.283)) '#32BA78'
                }
            }elseif($script:prepareTotal -gt 0){
                $c.ShaderState.Text=('Shaders atendidos: 0 / {0:N0}' -f $script:prepareTotal)
                $c.ShaderEta.Text=('Faltam {0:N0}' -f $script:prepareTotal)
                $c.ShaderDetail.Text='Preparo iniciado; a primeira linha de progresso deve aparecer em instantes.'
                Show-ShaderProgress 0 '#32BA78'
            }elseif($script:estimate -gt 0 -and $seconds -lt $script:estimate){
                $remaining=[int][Math]::Ceiling($script:estimate-$seconds)
                $c.ShaderEta.Text="~ $remaining s restantes"
                $c.ShaderDetail.Text='Aguardando a primeira linha de progresso do runtime.'
                Show-ShaderProgress ([Math]::Min(.94,$seconds/$script:estimate)) '#32BA78'
            }else{
                $c.ShaderEta.Text='Iniciando...'
                $c.ShaderDetail.Text='Aguardando a primeira linha de progresso do runtime.'
                $phase=($seconds % 14)/14.0
                Show-ShaderProgress (.17 + .12*[Math]::Sin($phase*6.283)) '#32BA78'
            }
        }
    }
})
function Get-ActiveDataDirectory {
    if($script:installPaths.DataDir){return [string]$script:installPaths.DataDir}
    if($c.Portable.IsChecked){return (Join-Path $portableHome 'data')}
    return (Join-Path (Join-Path $env:LOCALAPPDATA 'victory') 'data')
}

function Get-LatestSaveStamp([string]$DataDir) {
    $root=Join-Path $DataDir '7952987A\saves'
    if(!(Test-Path -LiteralPath $root)){return $null}
    $players=Get-ChildItem -LiteralPath $root -Recurse -Directory -Filter 'Player~*' -ErrorAction SilentlyContinue
    if(!$players){return $null}
    return ($players | Sort-Object LastWriteTime -Descending | Select-Object -First 1).LastWriteTime
}

function Backup-GameData([string]$DataDir) {
    $gameData=Join-Path $DataDir '7952987A'
    if(!(Test-Path -LiteralPath $gameData)){return $null}
    $root=Join-Path (Join-Path $env:LOCALAPPDATA 'victory') 'save-backups'
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    $stamp=Get-Date -Format 'yyyyMMdd-HHmmss-fff'
    $target=Join-Path $root $stamp
    New-Item -ItemType Directory -Path $target -Force | Out-Null
    foreach($sub in 'saves','storage'){
        $src=Join-Path $gameData $sub
        if(Test-Path -LiteralPath $src){Copy-Item -LiteralPath $src -Destination $target -Recurse -Force}
    }
    $old=Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue |
        Sort-Object Name -Descending | Select-Object -Skip 20
    foreach($dir in $old){Remove-Item -LiteralPath $dir.FullName -Recurse -Force -ErrorAction SilentlyContinue}
    return $target
}

function Assert-SaveDirectory([string]$DataDir) {
    $current=Get-LatestSaveStamp $DataDir
    if($current){return}
    $local=Join-Path (Join-Path $env:LOCALAPPDATA 'victory') 'data'
    $portable=Join-Path $portableHome 'data'
    $other=if(([IO.Path]::GetFullPath($DataDir) -eq [IO.Path]::GetFullPath($local))){$portable}else{$local}
    $otherStamp=Get-LatestSaveStamp $other
    if($otherStamp){
        throw ("A pasta de dados atual ({0}) nao tem save, mas ha progresso em {1}. Desmarque o modo portatil ou use a pasta que tem os saves antes de jogar." -f $DataDir,$other)
    }
}

function Start-LauncherAction([string]$Mode){
    try{
        $path=Resolve-GameDirectory $c.Game.Text
        if(Get-Process victory -ErrorAction SilentlyContinue){throw 'Já existe uma sessão do VIctory aberta.'}
        $dataDir=Get-ActiveDataDirectory
        if($Mode -eq 'Play'){
            Assert-SaveDirectory $dataDir
            $backup=Backup-GameData $dataDir
            if($backup){$c.Status.Text=("Backup dos saves: {0}" -f $backup)}
            $env:VICTORY_DATA_DIR=$dataDir
        }
        $preparePercent=$prepareCpuPercents[[Math]::Max(0,[Math]::Min($prepareCpuPercents.Count-1,$c.PrepareCpu.SelectedIndex))]
        Save-AppConfig
        if($script:installPaths.DataDir){$env:VICTORY_DATA_DIR=$script:installPaths.DataDir}
        if($script:installPaths.CacheDir){$env:VICTORY_CACHE_DIR=$script:installPaths.CacheDir}
        if($script:installPaths.NvidiaDir){$env:VICTORY_STREAMLINE_DIR=$script:installPaths.NvidiaDir}
        if($script:installPaths.ConfigPath){$env:VICTORY_CONFIG=$script:installPaths.ConfigPath}
        $profileName=@('auto','quality','balanced','light')[$c.Profile.SelectedIndex]
        $actionArg=if($Mode -eq 'PrepareFull'){'Prepare'}else{$Mode}
        $argsText='-NoProfile -File "{0}" -Repository "{1}" -Action {2} -GamePath "{3}" -Profile {4}' -f $PSCommandPath,$Repository,$actionArg,$path,$profileName
        if($c.Portable.IsChecked){$argsText+=' -Portable'}
        if($c.MouseKeys.IsChecked){$argsText+=' -MouseKeys'}
        if($Mode -eq 'PrepareFull'){
            $argsText+=' -WarmPipelines -PreparePercent '+$preparePercent
        }
        New-Item -ItemType Directory -Path $appLogs -Force | Out-Null
        $stamp=Get-Date -Format 'yyyyMMdd-HHmmss-fff'
        $script:childLog=Join-Path $appLogs "launcher-$stamp.out.log"
        $script:prepareCurrent=0
        $script:prepareFailed=$null
        $script:prepareTotal=if($Mode -in @('Prepare','PrepareFull')){Get-KnownPrepareTotal}else{0}
        $script:child=Start-Process powershell.exe -ArgumentList $argsText -WindowStyle Hidden -PassThru -RedirectStandardOutput $script:childLog -RedirectStandardError (Join-Path $appLogs "launcher-$stamp.err.log")
        [void]$script:child.Handle
        $script:mode=$Mode
        $script:effectiveProfile=$false
        $script:working=$true
        $c.ResetShaders.IsEnabled=$false
        $c.CancelPrepare.Visibility=if($Mode -in @('Prepare','PrepareFull')){'Visible'}else{'Collapsed'}
        if($Mode -in @('Prepare','PrepareFull')){
            $script:estimate=if($Mode -eq 'PrepareFull' -and $script:shaderMarker){[double]$script:shaderMarker.WarmSeconds}else{0}
            $c.ShaderState.Text=if($script:prepareTotal -gt 0){('Shaders atendidos: 0 / {0:N0}' -f $script:prepareTotal)}elseif($Mode -eq 'PrepareFull'){'Preparando shaders + pipelines'}else{'Preparando shaders (rápido)'}
            $c.ShaderEta.Text=if($script:prepareTotal -gt 0){('Faltam {0:N0}' -f $script:prepareTotal)}else{'Contando...'}
            $c.ShaderDetail.Text=if($script:prepareTotal -gt 0){('Total de referência: {0:N0} shaders. Contagem ao vivo pelo log do runtime.' -f $script:prepareTotal)}else{'Aguardando a primeira linha de progresso do runtime.'}
            Show-ShaderProgress 0 '#32BA78'
        }
        $script:lastOutput=Join-Path $appLogs "launcher-$stamp.out.log"
        $script:began=Get-Date
        $script:activity=if($Mode -eq 'Play'){'Jogo em execução'}elseif($Mode -eq 'PrepareFull'){'Preparando shaders e pipelines (preload + warm; pode levar 1–2 h)'}else{'Preparando shaders (rápido, sem warm)'}
        $c.Status.Text=$script:activity
        $c.Play.IsEnabled=$c.Prepare.IsEnabled=$c.PrepareFull.IsEnabled=$c.Game.IsEnabled=$c.Browse.IsEnabled=$c.Portable.IsEnabled=$false
        $timer.Start()
    } catch {$c.Status.Text=$_.Exception.Message}
}
$c.Play.Add_Click({Start-LauncherAction 'Play'})
$c.Prepare.Add_Click({Start-LauncherAction 'Prepare'})
$c.PrepareFull.Add_Click({Start-LauncherAction 'PrepareFull'})
$c.CancelPrepare.Add_Click({
    if(!$script:working -or !$script:child){return}
    try {
        if(!$script:child.HasExited){
            & taskkill.exe /PID $script:child.Id /T /F | Out-Null
            if($LASTEXITCODE -ne 0 -and !$script:child.HasExited){throw 'Não foi possível cancelar o preparo.'}
        }
    } catch { $c.Status.Text=$_.Exception.Message; return }
    $timer.Stop()
    $script:working=$false
    $script:child.Dispose()
    $script:child=$null
    $c.ResetShaders.IsEnabled=$true
    $c.CancelPrepare.Visibility='Collapsed'
    $c.Play.IsEnabled=$c.Prepare.IsEnabled=$c.PrepareFull.IsEnabled=$c.Game.IsEnabled=$c.Browse.IsEnabled=$c.Portable.IsEnabled=$true
    $c.Status.Text='Preparo cancelado. As entradas de cache gravadas poderão ser reaproveitadas.'
    Refresh-ShaderState
})
if($env:FRANKENSTEIN_PREVIEW){
    $window.Add_ContentRendered({
        $previousGameText=$c.Game.Text
        $c.Game.Text=''
        $c.Play.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Button]::ClickEvent))
        if($c.Status.Text -ne 'Selecione a pasta do jogo.'){throw 'O botão Jogar deveria validar o campo vazio.'}
        $c.Game.Text=$previousGameText
        Refresh-ShaderState
        if($previousGameText){$c.Status.Text=''}
        $window.UpdateLayout()
        foreach($page in 'jogar','configuracoes','mouse','creditos','instalacao'){
            if($page -in 'configuracoes','mouse'){
                if($c.SettingsPage.Visibility -ne 'Visible'){
                    $c.SettingsNav.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Button]::ClickEvent))
                }
                if($c.SettingsPage.Visibility -ne 'Visible'){throw 'A engrenagem não abriu Configurações.'}
                $window.UpdateLayout()
            }
            if($page -eq 'mouse'){
                $c.InputSettings.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Button]::ClickEvent))
                if($c.InputPage.Visibility -ne 'Visible'){throw 'A página Mouse e teclado não abriu.'}
                $window.UpdateLayout()
            }
            if($page -eq 'creditos'){ $c.Credits.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Button]::ClickEvent)); $window.UpdateLayout() }
            if($page -eq 'instalacao'){
                $c.InstallNav.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Button]::ClickEvent))
                if($c.InstallPage.Visibility -ne 'Visible'){throw 'A página Instalação não abriu.'}
                Update-InstallPage
                try{$c.InstallDiagnose.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Button]::ClickEvent))}catch{}
                $window.UpdateLayout()
            }
            $bmp=[Windows.Media.Imaging.RenderTargetBitmap]::new([int]$window.ActualWidth,[int]$window.ActualHeight,96,96,[Windows.Media.PixelFormats]::Pbgra32)
            $bmp.Render($window)
            $png=[Windows.Media.Imaging.PngBitmapEncoder]::new()
            $png.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bmp))
            $uiDir=Join-Path (Split-Path -Parent $PSScriptRoot) 'docs\ui'
            New-Item -ItemType Directory -Path $uiDir -Force | Out-Null
            $file=[IO.File]::Create((Join-Path $uiDir "$page.png"))
            try{$png.Save($file)}finally{$file.Dispose()}
        }
        $window.Close()
    })
}
$window.Add_Closing({
    param($sender,$e)
    if($script:working -and $script:child){
        $choice=[Windows.MessageBox]::Show($window,'Há um preparo/jogo em andamento. Fechar agora e encerrar o processo filho?','Frankenstein','YesNo','Question')
        if($choice -ne 'Yes'){ $e.Cancel=$true; return }
        try { & taskkill.exe /PID $script:child.Id /T /F | Out-Null } catch {}
    }
    if($c.InputPage.Visibility -eq 'Visible' -and $script:dirty){
        $e.Cancel = -not (Confirm-DiscardBindings)
    }
})
try{[void]$window.ShowDialog()}finally{$timer.Stop()}

if($env:FRANKENSTEIN_PREVIEW){$script:previewChrome}
