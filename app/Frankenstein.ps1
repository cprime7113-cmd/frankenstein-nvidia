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
$configPath = Join-Path $PSScriptRoot 'Frankenstein-local.json'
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
            # `preload` já faz shaders + warm. O rápido usa `shaders` (só tradução);
            # o completo usa `preload` uma vez, sem repetir o warm.
            if ($WarmPipelines) {
                $preloadArgs=@('preload')
                if ($PreparePercent -ge 10 -and $PreparePercent -le 100) {
                    $logical=[Environment]::ProcessorCount
                    $jobs=[Math]::Max(1,[Math]::Min($logical,[int][Math]::Round($logical * $PreparePercent / 100.0)))
                    $preloadArgs+=@('--jobs',$jobs)
                }
                $preloadArgs+=$directory
                & $runtime @preloadArgs
            }
            else { & $runtime shaders $directory }
            $prepareExit=$LASTEXITCODE
        }
        finally { Pop-Location }
        if ($null -eq $prepareExit) { throw 'O runtime não informou o resultado do preparo.' }
        if ($prepareExit -eq 0) {
            $cache=Get-ShaderCacheDirectory $Portable.IsPresent
            $identity=Get-ShaderIdentity $directory
            if ($cache -and $identity -and (Test-Path -LiteralPath (Join-Path $cache 'shaders') -PathType Container)) {
                try {
                    $warmDone=$WarmPipelines.IsPresent
                    $markerPath=Join-Path $cache 'frankenstein-preparo.json'
                    try {
                        $oldMarker=Get-Content -LiteralPath $markerPath -Raw -ErrorAction Stop | ConvertFrom-Json
                        if($oldMarker.Identity -ceq $identity -and [bool]$oldMarker.Warm){$warmDone=$true}
                    } catch {}
                    @{Identity=$identity; Seconds=[Math]::Max(1,[Math]::Round($elapsed.Elapsed.TotalSeconds)); Warm=$warmDone} |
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
   <WrapPanel DockPanel.Dock="Right" VerticalAlignment="Center"><Button x:Name="SettingsNav" ToolTip="Configurações" AutomationProperties.Name="Configurações" Padding="12,9"><TextBlock FontFamily="Segoe MDL2 Assets" FontSize="19" Text="&#xE713;"/></Button><Button x:Name="Credits" Content="Créditos"/></WrapPanel>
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
   </Grid>
 </DockPanel>
</Window>
"@
$reader=[System.Xml.XmlNodeReader]::new($xaml)
try {$window=[Windows.Markup.XamlReader]::Load($reader)} finally {$reader.Dispose()}
$c=@{}
foreach($name in 'SettingsNav','SettingsPage','SettingsDone','SettingsBack','InstallState','ProfileState','CacheState','Credits','Main','Authors','Status','Browse','Game','Profile','PrepareCpu','Portable','GcCache','PackPipelines','CacheStatus','VersionStamp','MouseKeys','OpenBindings','InputSettings','InputPage','InputBack','BindingRows','Sensitivity','SensitivityValue','Smoothing','SmoothingValue','InputTest','TestHint','TestLast','TestMouse','InputSave','RestoreInput','OpenInputFile','InputCancel','Play','Prepare','PrepareFull','CancelPrepare','Logs','CreditText','Full','ShaderCard','ShaderTrack','ShaderFill','ShaderEta','ShaderDetail','ShaderState','ResetShaders','ProfileHint'){$c[$name]=$window.FindName($name)}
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
    foreach($section in 'Main','SettingsPage','InputPage','Authors'){ $c[$section].Visibility='Collapsed' }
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
    else{Show-LauncherPage 'SettingsPage'}
})
$c.Credits.Add_Click({
    if($c.InputPage.Visibility -eq 'Visible' -and !(Confirm-DiscardBindings)){return}
    if($c.Authors.Visibility -eq 'Visible'){Show-LauncherPage 'Main'}else{Show-LauncherPage 'Authors'}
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
    } catch { $c.Status.Text='Selecione novamente a pasta do jogo.' }
}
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

function Read-CacheMetrics {
    try {
        if(Get-Process victory -ErrorAction SilentlyContinue){return $null}
        $cache=Get-ShaderCacheDirectory ([bool]$c.Portable.IsChecked)
        if(!$cache -or !(Test-Path -LiteralPath (Join-Path $cache 'shaders'))){return $null}
        $env:VICTORY_CACHE_DIR=$cache
        $raw=& $runtime cache --status 2>&1 | Out-String
        if($LASTEXITCODE -ne 0){return $null}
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
function Update-InstallationSummary {
    $c.InstallState.Text=if($c.Game.Text){'Pasta do jogo selecionada'}else{'Selecione a pasta do jogo em Configurações.'}
    if($c.Profile.SelectedItem){$c.ProfileState.Text="Perfil · $($c.Profile.SelectedItem.Content)"}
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
$c.SettingsDone.Add_Click({
    try {
        $gameDirectory=Resolve-GameDirectory $c.Game.Text
        $preparePercent=$prepareCpuPercents[[Math]::Max(0,[Math]::Min($prepareCpuPercents.Count-1,$c.PrepareCpu.SelectedIndex))]
        @{GamePath=$gameDirectory;ProfileIndex=$c.Profile.SelectedIndex;Portable=[bool]$c.Portable.IsChecked;MouseKeys=[bool]$c.MouseKeys.IsChecked;PreparePercent=$preparePercent} |
            ConvertTo-Json | Set-Content -LiteralPath $configPath -Encoding UTF8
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
        $cache=Get-ShaderCacheDirectory $Portable.IsPresent
        if(!$cache){throw 'Cache não encontrado.'}
        $env:VICTORY_CACHE_DIR=$cache
        $dry=& $runtime cache 2>&1 | Out-String
        if($LASTEXITCODE -ne 0){throw ("GC falhou: "+$dry.Trim())}
        if($dry -notmatch 'stale'){throw 'O runtime não retornou o estado do GC.'}
        if($dry -match '0 stale'){
            $c.Status.Text='Nada a limpar no cache de shaders.'
            return
        }
        $choice=[Windows.MessageBox]::Show($window,($dry.Trim()+"`n`nRemover essas entradas órfãs? Elas serão re-traduzidas se o jogo precisar."),'Limpar cache antigo','YesNo','Question')
        if($choice -ne 'Yes'){return}
        $applied=& $runtime cache --apply 2>&1 | Out-String
        if($LASTEXITCODE -ne 0){throw ("GC falhou: "+$applied.Trim())}
        $c.Status.Text=($applied.Trim().Split("`n") | Select-Object -Last 1)
        Refresh-ShaderState
    } catch {$c.Status.Text=$_.Exception.Message}
})
$c.PackPipelines.Add_Click({
    if($script:working){return}
    if(Get-Process victory -ErrorAction SilentlyContinue){$c.Status.Text='Feche o jogo antes de compactar.';return}
    try {
        $cache=Get-ShaderCacheDirectory $Portable.IsPresent
        if(!$cache){throw 'Cache não encontrado.'}
        $env:VICTORY_CACHE_DIR=$cache
        $dry=& $runtime cache --compact 2>&1 | Out-String
        if($LASTEXITCODE -ne 0){throw ("Compactação falhou: "+$dry.Trim())}
        if($dry -match 'already compact'){
            $c.Status.Text='Pipelines já estão compactados.'
            return
        }
        $choice=[Windows.MessageBox]::Show($window,($dry.Trim()+"`n`nReescrever agora? O arquivo antigo fica como .bak."),'Compactar pipelines','YesNo','Question')
        if($choice -ne 'Yes'){return}
        $applied=& $runtime cache --compact --apply 2>&1 | Out-String
        if($LASTEXITCODE -ne 0){throw ("Compactação falhou: "+$applied.Trim())}
        $c.Status.Text=($applied.Trim().Split("`n") | Select-Object -Last 1)
        Refresh-ShaderState
    } catch {$c.Status.Text=$_.Exception.Message}
})
$c.CacheStatus.Add_Click({
    if($script:working){return}
    if(Get-Process victory -ErrorAction SilentlyContinue){$c.Status.Text='Feche o jogo antes de ver o status.';return}
    try {
        $cache=Get-ShaderCacheDirectory $Portable.IsPresent
        if(!$cache){throw 'Cache não encontrado.'}
        $env:VICTORY_CACHE_DIR=$cache
        $raw=& $runtime cache --status 2>&1 | Out-String
        if($LASTEXITCODE -ne 0){throw ("Status falhou: "+$raw.Trim())}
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
        $msg="Cache: $cache`n`nShaders traduzidos: $cached de $known ($pct%)`nShaders faltando: $missing`nEntradas antigas: $stale`n`n$warmText`nPipelines com falha: $bad`nBiblioteca de PSOs: $hostMb MB`n`nStatus: $label"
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
        $c.Status.Text=if($null -eq $code){'Resultado indisponível. Abra os logs.'}elseif($code -eq 0){
            if($script:mode -eq 'Prepare'){'Preparo rápido concluído (shaders prontos; warm opcional).'}
            elseif($script:mode -eq 'PrepareFull'){'Preparo completo concluído (shaders + pipelines).'}
            else{'Jogo encerrado.'}
        }else{"Falha (código $code). Abra o log da operação."}
        if($script:mode -in @('Prepare','PrepareFull')){Save-PrepareTotal}
        $script:working=$false
        $c.CancelPrepare.Visibility='Collapsed'
        $c.ResetShaders.IsEnabled=$true
        $c.Play.IsEnabled=$c.Prepare.IsEnabled=$c.PrepareFull.IsEnabled=$c.Game.IsEnabled=$c.Browse.IsEnabled=$c.Portable.IsEnabled=$true
        if($script:mode -in @('Prepare','PrepareFull')){Refresh-ShaderState}
    }else{
        $seconds=[int]((Get-Date)-$script:began).TotalSeconds
        $c.Status.Text="$script:activity · $seconds s"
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
                    $c.ShaderState.Text=('Traduzidos: {0:N0} / {1:N0}' -f $progress.Current,$total)
                    $c.ShaderEta.Text=if($missing -gt 0){('Faltam {0:N0}' -f $missing)}else{'Shaders OK'}
                    Show-ShaderProgress ([Math]::Min(1.0,$progress.Current/[double]$total)) '#32BA78'
                    $detail=@()
                    if($missing -gt 0){$detail+=('Faltam {0:N0} shader(s) para o total da última preparação.' -f $missing)}
                    else{$detail+='Shaders traduzidos; o warm de pipelines, se pedido, continua.'}
                    if($null -ne $progress.Failed -and $progress.Failed -gt 0){$detail+=('{0:N0} não traduzem.' -f $progress.Failed)}
                    $c.ShaderDetail.Text=$detail -join ' '
                }else{
                    $c.ShaderState.Text=('Traduzidos: {0:N0}' -f $progress.Current)
                    $c.ShaderEta.Text='Total ainda não medido'
                    $c.ShaderDetail.Text='O total da última preparação ainda não foi encontrado; a contagem de traduzidos está ao vivo.'
                    $phase=($seconds % 14)/14.0
                    Show-ShaderProgress (.17 + .12*[Math]::Sin($phase*6.283)) '#32BA78'
                }
            }elseif($script:prepareTotal -gt 0){
                $c.ShaderState.Text=('Traduzidos: 0 / {0:N0}' -f $script:prepareTotal)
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
function Start-LauncherAction([string]$Mode){
    try{
        $path=Resolve-GameDirectory $c.Game.Text
        if(Get-Process victory -ErrorAction SilentlyContinue){throw 'Já existe uma sessão do VIctory aberta.'}
        $preparePercent=$prepareCpuPercents[[Math]::Max(0,[Math]::Min($prepareCpuPercents.Count-1,$c.PrepareCpu.SelectedIndex))]
        @{GamePath=$path;ProfileIndex=$c.Profile.SelectedIndex;Portable=[bool]$c.Portable.IsChecked;MouseKeys=[bool]$c.MouseKeys.IsChecked;PreparePercent=$preparePercent} |
            ConvertTo-Json | Set-Content -LiteralPath $configPath -Encoding UTF8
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
        $script:working=$true
        $c.ResetShaders.IsEnabled=$false
        $c.CancelPrepare.Visibility=if($Mode -in @('Prepare','PrepareFull')){'Visible'}else{'Collapsed'}
        if($Mode -in @('Prepare','PrepareFull')){
            $script:estimate=if($Mode -eq 'PrepareFull' -and $script:shaderMarker){[double]$script:shaderMarker.Seconds}else{0}
            $c.ShaderState.Text=if($script:prepareTotal -gt 0){('Traduzidos: 0 / {0:N0}' -f $script:prepareTotal)}elseif($Mode -eq 'PrepareFull'){'Preparando shaders + pipelines'}else{'Preparando shaders (rápido)'}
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
    try { & taskkill.exe /PID $script:child.Id /T /F | Out-Null } catch {}
    $timer.Stop()
    $script:working=$false
    $script:child=$null
    $c.CancelPrepare.Visibility='Collapsed'
    $c.Play.IsEnabled=$c.Prepare.IsEnabled=$c.PrepareFull.IsEnabled=$c.Game.IsEnabled=$c.Browse.IsEnabled=$c.Portable.IsEnabled=$true
    $c.Status.Text='Preparo cancelado. O progresso do warm foi salvo; Preparar completo continua depois.'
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
        foreach($page in 'jogar','configuracoes','mouse','creditos'){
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
            $bmp=[Windows.Media.Imaging.RenderTargetBitmap]::new([int]$window.ActualWidth,[int]$window.ActualHeight,96,96,[Windows.Media.PixelFormats]::Pbgra32)
            $bmp.Render($window)
            $png=[Windows.Media.Imaging.PngBitmapEncoder]::new()
            $png.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bmp))
            $file=[IO.File]::Create((Join-Path $PSScriptRoot "$page.png"))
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
