<#
.SYNOPSIS
  mpv.net + Anime4K — современный однофайловый установщик (WPF, чистый PowerShell).
.DESCRIPTION
  - Ставит mpv.net СИСТЕМНО через setup (mpv.net-vX-setup-x64.exe, Inno Setup, /ALLUSERS),
    только если он ещё не найден (реестр uninstall + PATH + стандартные папки).
    Версию latest берёт из GitHub API, fallback — v7.1.2.0.
  - Ставит зависимость .NET WindowsDesktop Runtime 10.0.13 x64 (тихо, /quiet).
  - Разворачивает пресет Anime4K v4.0.1 в активную папку конфига mpv.net
    (Low-end / High-end). Приоритет/порядок шейдеров НЕ правится вручную —
    берется как есть из mpv.conf внутри архива. Перезапись молча (-Force).
  - UI: WPF dark + Mica через DWM (Windows 11; тёмный заголовок, полупрозрачные
    поверхности; при недоступности backdrop — сплошной тёмный фон), два языка
    (RU/EN, сегменты в шапке), Quick Usage в главном окне,
    кнопка подробной инструкции открывает стилизованный гайд на текущем языке.
    Все окна фиксированного размера (без ручного ресайза и разворота) и сами
    подгоняются под рабочую область, чтобы не вылезти за экран. Иконка окна
    (favicon.ico из RustAnime4K) зашита в скрипт в base64 — внешних файлов нет.
.PARAMETER Silent
  Тихая установка без UI: -Silent -Preset Low|High
.PARAMETER Preset
  Пресет для Silent-режима. По умолчанию High.
.PARAMETER Elevated
  Служебный флаг: запустить только системную установку с правами администратора.
.PARAMETER SystemComponents
  Служебный параметр: какие системные компоненты установить в режиме -Elevated.
.PARAMETER TargetAppData
  Служебный параметр для перезапуска GUI в STA. Принимается только абсолютный
  путь %APPDATA% текущего пользователя. При повышении через UAC не передаётся.
.EXAMPLE
  powershell -ExecutionPolicy Bypass -STA -File .\Install-Anime4K.ps1
  powershell -ExecutionPolicy Bypass -STA -File .\Install-Anime4K.ps1 -Silent -Preset Low
#>
param(
  [switch]$Silent,
  [ValidateSet('Low','High')][string]$Preset = 'High',
  [switch]$Elevated,
  [ValidateSet('Both','MpvNet','Dotnet')][string]$SystemComponents = 'Both',
  [string]$TargetAppData = ''
)

#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$Script:HasHttpClient = $false
try { Add-Type -AssemblyName System.Net.Http -ErrorAction Stop; $Script:HasHttpClient = $true } catch {
  $Script:HasHttpClient = $false
}

function ConvertTo-ProcessArgument {
  param([Parameter(Mandatory)][string]$Value)
  # Windows command-line quoting: escape embedded quotes and trailing backslashes.
  $escaped = $Value -replace '(\\*)"', '$1$1\"'
  $escaped = $escaped -replace '(\\+)$', '$1$1'
  return '"' + $escaped + '"'
}

function Resolve-SafeTargetAppData {
  param([string]$Path)
  $raw = if ([string]::IsNullOrWhiteSpace($Path)) { $env:APPDATA } else { $Path }
  if ([string]::IsNullOrWhiteSpace($raw)) { throw (T TadEmpty) }
  if ($raw.IndexOf([char]34) -ge 0) { throw (T TadQuotes) }
  foreach ($ch in $raw.ToCharArray()) {
    if ([int][char]$ch -lt 32) { throw (T TadControl) }
  }
  if ($raw -match '^\\\\[?]\\') { throw (T TadExtended) }
  if ($raw -match '^\\\\') { throw (T TadUnc) }
  if ($raw -notmatch '^[A-Za-z]:[\\/]') { throw (T TadRelative) }
  $full = [System.IO.Path]::GetFullPath($raw)
  $root = [System.IO.Path]::GetPathRoot($full)
  if ($root -notmatch '^[A-Za-z]:\\$') { throw (T TadLocalDrive) }
  $expectedAppData = if ($env:APPDATA) { [System.IO.Path]::GetFullPath($env:APPDATA).TrimEnd('\') } else { '' }
  if (-not $expectedAppData) { throw (T TadNoAppData) }
  if (-not $full.TrimEnd('\').Equals($expectedAppData, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw (T TadOtherUser)
  }
  return $full
}

# ---------------------------------------------------------------- Config ---
# TargetAppData проверяется позже, после таблицы локализации T (см. ниже):
# сообщения об ошибке должны быть на текущем языке.
$Script:TargetAppData = $null
# Цепочки Mode A из архивов Tama47 держим рядом с Url/Sha256: при обновлении
# закреплённого пресета нельзя забыть обновить и их (см. Read-AnimePreset).
$animeShaderPrefix = '~~/shaders/Anime4K_'
$animeSharedChain = "${animeShaderPrefix}AutoDownscalePre_x2.glsl;${animeShaderPrefix}AutoDownscalePre_x4.glsl"
$Script:Cfg = @{
  MpvPinnedVersion = 'v7.1.2.0'
  MpvPinnedUrl     = 'https://github.com/mpvnet-player/mpv.net/releases/download/v7.1.2.0/mpv.net-v7.1.2.0-setup-x64.exe'
  MpvPinnedSha256  = 'D9AD12A9BC007576506EB632BEF0D79389EB0C25D113AB4E22DCB75E386B81D7'
  MpvApiLatest     = 'https://api.github.com/repos/mpvnet-player/mpv.net/releases/latest'
  DotnetUrl        = 'https://builds.dotnet.microsoft.com/dotnet/WindowsDesktop/10.0.13/windowsdesktop-runtime-10.0.13-win-x64.exe'
  DotnetVersion    = '10.0.13'
  DotnetSha512     = 'ADAF5E06B66B145848F3A994B51EA1590D19A5C02F6E7C5899ED896BBDB020AF6386D2EAEF613034D697388ADAF48AA8C3291343F0BBB5F8E62E37AFF9564A00'
  AnimePresets     = @{
    Low = @{
      Url = 'https://github.com/Tama47/Anime4K/releases/download/v4.0.1/GLSL_Windows_Low-end.zip'
      Sha256 = 'A38A4E7CC80BFB76F54445BC52C044DE550E8A9BF7EDC01494342BA98DDC2DFD'
      DefaultChain = "${animeShaderPrefix}Clamp_Highlights.glsl;${animeShaderPrefix}Restore_CNN_M.glsl;${animeShaderPrefix}Upscale_CNN_x2_M.glsl;${animeSharedChain};${animeShaderPrefix}Upscale_CNN_x2_S.glsl"
    }
    High = @{
      Url = 'https://github.com/Tama47/Anime4K/releases/download/v4.0.1/GLSL_Windows_High-end.zip'
      Sha256 = 'F7DC0B1FC6F1F6865EF34EC793D2D7E934BF3FB48C36D5D7A9F88F718D896A6B'
      DefaultChain = "${animeShaderPrefix}Clamp_Highlights.glsl;${animeShaderPrefix}Restore_CNN_VL.glsl;${animeShaderPrefix}Upscale_CNN_x2_VL.glsl;${animeSharedChain};${animeShaderPrefix}Upscale_CNN_x2_M.glsl"
    }
  }
  # «О программе»: соцсети автора и донат — как в README проекта
  SocialYouTube    = 'https://www.youtube.com/@avencores/'
  SocialTelegram   = 'https://t.me/avencoresyt'
  SocialVk         = 'https://vk.ru/avencoresreuploads'
  SocialDzen       = 'https://dzen.ru/avencores'
  DonateSber       = '2202 2050 1464 4675'
  LogFile          = Join-Path $env:TEMP $(if ($Elevated) { 'Anime4K-SystemInstall.log' } else { 'Anime4K-Install.log' })
}
$Script:Lang = 'RU'
# Путь к самому файлу скрипта — нужен перезапуску (STA и повышение прав).
# Внутри функций $MyInvocation указывает уже на функцию, поэтому фиксируем здесь.
$Script:SelfPath = if ($PSCommandPath) { $PSCommandPath }
  elseif ($MyInvocation.MyCommand.Path) { $MyInvocation.MyCommand.Path } else { '' }
$Script:InstallRunning = $false
# UI-хендлы объявляем заранее: в -Silent их нет, а StrictMode бросает на необъявленных переменных
$Script:Window = $null
$Script:TxtLog = $null
$Script:LogBrushes = @{}
$Script:Bar = $null
$Script:LblStatus = $null
$Script:LblPreset = $null
$Script:DotPreset = $null
$Script:GuideWindow = $null
$Script:AboutWindow = $null
# Стилизованный диалог (замена MessageBox): окно, результат, путь для «чипа» и таймер копирования
$Script:DlgWindow = $null
$Script:DlgResult = $null
$Script:DlgPath = ''
$Script:DlgCopyTimer = $null
# Тост-таймер окна «О программе» (переключает «Спасибо…» / «✓ Номер скопирован»)
$Script:AboutCopyTimer = $null
# Тост-таймер кнопки «Проверить снова» (возвращает подпись после «✓ Обновлено»)
$Script:RecheckTimer = $null
$Script:RecheckText = $null
$Script:BtnRecheck = $null
$Script:BtnCancel = $null
# Отмена текущей установки (кнопка «Отменить») и признак «нужен ребут» после .NET
$Script:InstallCts = $null
$Script:RebootRequired = $false
# Защита от рекурсии в глобальном обработчике исключений WPF
$Script:HandlingUnhandledException = $false
# Иконка приложения: DrawingImage собирается один раз и раздаётся всем окнам
$Script:AppIcon = $null
# Кэши детекта: не сканируем реестр/диск заново при каждой смене языка
$Script:MpvStatusCache = $null
$Script:DotnetStatusCache = $null
$Script:AnimePresetCache = $null
# Кэш Mica/сборки Windows — реестр читается один раз за запуск
$Script:WindowsBuild = $null
$Script:MicaUsable = $null
# Открытый лог-файл (StreamWriter): Add-Content на каждую строку слишком дорог
$Script:LogWriter = $null
# Насос сообщений WPF: используется во время скачивания/ожидания процессов
$Script:UiPumpFrame = $null
$Script:UiPumpTimer = $null

# Кисти строк лога кэшируем: цвета берём из палитры окна, при отсутствии — фолбэк
function Get-LogBrush {
  param([string]$Key, [string]$Fallback)
  if ($Script:LogBrushes[$Key]) { return $Script:LogBrushes[$Key] }
  $b = $null
  try { $b = $Script:Window.FindResource($Key) } catch {}
  if ($b -isnot [Windows.Media.Brush]) {
    $b = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($Fallback))
  }
  $Script:LogBrushes[$Key] = $b
  return $b
}

# ------------------------------------------------------------- Log / UI pump ---
function Initialize-LogWriter {
  if ($Script:LogWriter) { return }
  try {
    $dir = Split-Path -Path $Script:Cfg.LogFile -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
      New-Item -Path $dir -ItemType Directory -Force | Out-Null
    }
    $enc = New-Object System.Text.UTF8Encoding -ArgumentList $false
    $Script:LogWriter = New-Object System.IO.StreamWriter -ArgumentList @($Script:Cfg.LogFile, $true, $enc)
    $Script:LogWriter.AutoFlush = $true
  } catch {
    $Script:LogWriter = $null
  }
}

function Close-LogWriter {
  if ($Script:LogWriter) {
    try { $Script:LogWriter.Flush() } catch {}
    try { $Script:LogWriter.Dispose() } catch {}
    $Script:LogWriter = $null
  }
}

function Invoke-UiPump {
  # Прокачивает очередь сообщений WPF на время долгой операции.
  # Dispatcher.Invoke([action]{}) из UI-потока этого НЕ делает.
  param([int]$Ms = 30)
  if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { return }
  if ($Script:UiPumpFrame) { return }  # без вложенных насосов
  $Script:UiPumpFrame = New-Object Windows.Threading.DispatcherFrame
  $Script:UiPumpTimer = New-Object Windows.Threading.DispatcherTimer
  $Script:UiPumpTimer.Interval = [TimeSpan]::FromMilliseconds([Math]::Max(1, $Ms))
  $Script:UiPumpTimer.Add_Tick({
    if ($Script:UiPumpTimer) { $Script:UiPumpTimer.Stop() }
    if ($Script:UiPumpFrame) { $Script:UiPumpFrame.Continue = $false }
  })
  $Script:UiPumpTimer.Start()
  try {
    [Windows.Threading.Dispatcher]::PushFrame($Script:UiPumpFrame)
  } finally {
    if ($Script:UiPumpTimer) { try { $Script:UiPumpTimer.Stop() } catch {} }
    $Script:UiPumpFrame = $null
    $Script:UiPumpTimer = $null
  }
}

function Wait-UiSlice {
  # В UI-режиме отдаём время сообщениям, в silent — обычный Sleep.
  # Если насос уже работает (вложенный вызов из обработчика), не крутим
  # вложенный DispatcherFrame — просто спим, чтобы не сжечь CPU.
  param([int]$Milliseconds = 20)
  if ($Script:Window -and [Threading.Thread]::CurrentThread.GetApartmentState() -eq 'STA' -and -not $Script:UiPumpFrame) {
    Invoke-UiPump -Ms $Milliseconds
  } else {
    Start-Sleep -Milliseconds $Milliseconds
  }
}

function Get-InstallToken {
  if ($Script:InstallCts) { return $Script:InstallCts.Token }
  return [Threading.CancellationToken]::None
}

function Assert-NotCanceled {
  # Бросает OperationCanceledException, если пользователь нажал «Отменить».
  # Вне GUI (silent, служебный процесс) CTS нет и проверка ничего не делает.
  if ($Script:InstallCts -and $Script:InstallCts.IsCancellationRequested) {
    throw [OperationCanceledException]::new((T CanceledStatus))
  }
}

function Wait-UiTask {
  # Ждёт .NET Task, не блокируя WPF: пока задача не готова, крутим DispatcherFrame.
  param(
    [Parameter(Mandatory)][Threading.Tasks.Task]$Task,
    [Threading.Tasks.Task]$Deadline = $null
  )
  if ($Deadline) {
    if ($Deadline.IsCompleted) { throw (T ErrDownloadTimeout) }
    if (-not $Task.IsCompleted) {
      $completed = Wait-UiTask -Task ([Threading.Tasks.Task]::WhenAny([Threading.Tasks.Task[]]@($Task, $Deadline)))
      if ($completed -eq $Deadline) { throw (T ErrDownloadTimeout) }
    }
  }
  if ($Script:Window -and [Threading.Thread]::CurrentThread.GetApartmentState() -eq 'STA') {
    while (-not $Task.IsCompleted) {
      Assert-NotCanceled
      if ($Script:UiPumpFrame) { Start-Sleep -Milliseconds 15 }
      else { Invoke-UiPump -Ms 30 }
    }
  }
  return $Task.GetAwaiter().GetResult()
}

function New-TempDir {
  $d = Join-Path $env:TEMP ('Anime4K-' + [Guid]::NewGuid().ToString('N'))
  New-Item -Path $d -ItemType Directory -Force | Out-Null
  return $d
}

function Write-Log {
  param([string]$Message, [string]$Level = 'INFO')
  $ts = Get-Date -Format 'HH:mm:ss'
  $line = '[{0}] [{1}] {2}' -f $ts, $Level, $Message
  Initialize-LogWriter
  if ($Script:LogWriter) {
    try { $Script:LogWriter.WriteLine($line) } catch {}
  }
  if ($Script:TxtLog) {
    try {
      $Script:TxtLog.Dispatcher.Invoke([action]{
        # Цветные фрагменты вместо плоской строки: время — тусклое, уровень — по важности
        $tsBrush  = Get-LogBrush 'B_LogTs'   '#7C8494'
        $msgBrush = Get-LogBrush 'B_LogText' '#D6D6D6'
        switch ($Level) {
          'OK'    { $lvlBrush = Get-LogBrush 'B_Success'  '#6CCB5F' }
          'WARN'  { $lvlBrush = Get-LogBrush 'B_LogWarn'  '#FCE100' }
          'ERROR' { $lvlBrush = Get-LogBrush 'B_LogError' '#FF99A4' }
          default { $lvlBrush = Get-LogBrush 'B_LogInfo'  '#60CDFF' }
        }
        $p = New-Object System.Windows.Documents.Paragraph
        $p.Margin = New-Object Windows.Thickness 0
        $p.LineHeight = 18
        $rTs = New-Object System.Windows.Documents.Run -ArgumentList ('[{0}] ' -f $ts)
        $rTs.Foreground = $tsBrush
        $rLv = New-Object System.Windows.Documents.Run -ArgumentList ('[{0}] ' -f $Level)
        $rLv.Foreground = $lvlBrush
        $rLv.FontWeight = [Windows.FontWeights]::SemiBold
        $rMsg = New-Object System.Windows.Documents.Run -ArgumentList ([string]$Message)
        $rMsg.Foreground = $msgBrush
        $p.Inlines.Add($rTs)
        $p.Inlines.Add($rLv)
        $p.Inlines.Add($rMsg)
        $Script:TxtLog.Document.Blocks.Add($p)
        $Script:TxtLog.ScrollToEnd()
      })
    } catch {}
  }
}

function Test-IsAdmin {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Assert-64BitWindows {
  if (-not [Environment]::Is64BitOperatingSystem) {
    throw (T ErrNeed64Bit)
  }
}

# ------------------------------------------------- STA и системная установка через UAC ---
function Get-SelfPath {
  if (-not $Script:SelfPath) { return $null }
  try { return (Resolve-Path -LiteralPath $Script:SelfPath -ErrorAction Stop).Path } catch { return $null }
}

function Start-InstallerProcess {
  param(
    [ValidateSet('Low','High')][string]$Preset = 'High',
    [ValidateSet('Both','MpvNet','Dotnet')][string]$SystemComponents
  )
  $me = Get-SelfPath
  if (-not $me) { throw (T NoSelfPath) }
  $systemDir = [Environment]::GetFolderPath('System')
  $powershell = Join-Path $systemDir 'WindowsPowerShell\v1.0\powershell.exe'
  $parts = @(
    '-NoProfile'
    '-ExecutionPolicy', 'Bypass'
    '-File', (ConvertTo-ProcessArgument $me)
  )
  if ($SystemComponents) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName        = $powershell
    $psi.Arguments       = (@('-WindowStyle', 'Hidden') + $parts + @('-Elevated', '-SystemComponents', $SystemComponents)) -join ' '
    $psi.WorkingDirectory = $systemDir
    $psi.UseShellExecute = $true
    $psi.WindowStyle     = [Diagnostics.ProcessWindowStyle]::Hidden
    $psi.Verb            = 'runas'
    return [Diagnostics.Process]::Start($psi)
  }
  $parts += @('-Preset', $Preset, '-TargetAppData', (ConvertTo-ProcessArgument $Script:TargetAppData))
  return Start-Process -FilePath $powershell -ArgumentList ('-STA ' + ($parts -join ' ')) -NoNewWindow -PassThru
}

# ------------------------------------------------- Detection: mpv.net ---
function Get-MpvNetStatus {
  # Возвращает @{ Installed=$bool; Version=$str; Exe=$path }
  param([switch]$Force, [switch]$SystemOnly)
  if (-not $SystemOnly -and -not $Force -and $null -ne $Script:MpvStatusCache) { return $Script:MpvStatusCache }

  $res = @{ Installed = $false; Version = ''; Exe = '' }
  # На 64-битной Windows из 32-битного PowerShell $env:ProgramFiles указывает
  # на Program Files (x86), поэтому сначала берём ProgramW6432.
  $pf64 = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
  $pf86 = ${env:ProgramFiles(x86)}
  $cands = @()
  if ($pf64) { $cands += (Join-Path $pf64 'mpv.net\mpvnet.exe') }
  if ($pf86) { $cands += (Join-Path $pf86 'mpv.net\mpvnet.exe') }
  if (-not $SystemOnly -and $env:LocalAppData) { $cands += (Join-Path $env:LocalAppData 'mpv.net\mpvnet.exe') }

  foreach ($p in $cands) {
    if (Test-Path -LiteralPath $p -PathType Leaf) {
      $res.Exe = $p
      $res.Installed = $true
      break
    }
  }
  if (-not $res.Installed -and -not $SystemOnly) {
    $cmd = Get-Command mpvnet.exe -CommandType Application -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) { $res.Exe = $cmd.Source; $res.Installed = $true }
  }
  # Если exe уже найден, реестр не нужен: версию берём из файла.
  # Это заметно быстрее полного обхода трёх веток Uninstall.
  if ($res.Installed) {
    if ($res.Exe) {
      try { $res.Version = (Get-Item -LiteralPath $res.Exe).VersionInfo.FileVersion } catch {}
    }
    if (-not $SystemOnly) { $Script:MpvStatusCache = $res }
    return $res
  }

  # Реестр uninstall (системная установка через Inno Setup, ALLUSERS).
  # Свойства могут отсутствовать, поэтому под StrictMode читаем их через
  # PSObject.Properties, а не напрямую.
  $keys = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
  )
  if (-not $SystemOnly) { $keys += 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*' }
  foreach ($k in $keys) {
    try {
      $apps = Get-ItemProperty $k -ErrorAction SilentlyContinue | Where-Object {
        $dn = $_.PSObject.Properties['DisplayName']
        $dn -and $dn.Value -like 'mpv.net*'
      }
      foreach ($a in $apps) {
        # Запись Uninstall могла остаться после удаления: верим ей только если
        # реально нашли mpvnet.exe (InstallLocation, иначе DisplayIcon).
        $candidate = $null
        $loc = $a.PSObject.Properties['InstallLocation']
        if ($loc -and $loc.Value) { $candidate = Join-Path ([string]$loc.Value) 'mpvnet.exe' }
        if (-not $candidate -or -not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
          $icon = $a.PSObject.Properties['DisplayIcon']
          if ($icon -and $icon.Value) {
            $iconPath = (([string]$icon.Value) -replace ',\s*-?\d+$', '').Trim().Trim('"')
            if ([IO.Path]::GetExtension($iconPath) -ieq '.exe') { $candidate = $iconPath }
          }
        }
        if (-not $candidate -or -not (Test-Path -LiteralPath $candidate -PathType Leaf)) { continue }
        $res.Installed = $true
        $res.Exe = $candidate
        $ver = $a.PSObject.Properties['DisplayVersion']
        if ($ver -and $ver.Value) { $res.Version = [string]$ver.Value }
        break
      }
    } catch {}
    if ($res.Exe) { break }
  }
  if ($res.Installed -and -not $res.Version -and $res.Exe -and (Test-Path -LiteralPath $res.Exe)) {
    try { $res.Version = (Get-Item -LiteralPath $res.Exe).VersionInfo.FileVersion } catch {}
  }
  if (-not $SystemOnly) { $Script:MpvStatusCache = $res }
  return $res
}

function Get-MpvNetConfigDir {
  param([Parameter(Mandatory)][hashtable]$Mpv)
  # Совпадает с порядком поиска mpv.net: существующий MPVNET_HOME, portable_config, AppData.
  if ($env:MPVNET_HOME) {
    try {
      $custom = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($env:MPVNET_HOME)
      if ([IO.Directory]::Exists($custom)) { return [IO.Path]::GetFullPath($custom) }
    } catch {}
  }
  if ($Mpv.Exe) {
    $exe = Get-Item -LiteralPath $Mpv.Exe -ErrorAction SilentlyContinue
    if ($exe) {
      $exePath = $exe.FullName
      $target = $exe.PSObject.Properties['Target']
      if ($target -and $target.Value) {
        $exePath = [IO.Path]::Combine($exe.DirectoryName, [string]($target.Value | Select-Object -First 1))
      }
      $portable = Join-Path ([IO.Path]::GetDirectoryName($exePath)) 'portable_config'
      if ([IO.Directory]::Exists($portable)) { return [IO.Path]::GetFullPath($portable) }
    }
  }
  return (Join-Path $Script:TargetAppData 'mpv.net')
}

function Get-LatestMpvSetupUrl {
  $pinned = @{
    Url    = $Script:Cfg.MpvPinnedUrl
    Tag    = $Script:Cfg.MpvPinnedVersion
    Name   = [IO.Path]::GetFileName($Script:Cfg.MpvPinnedUrl)
    Sha256 = $Script:Cfg.MpvPinnedSha256
  }
  if (-not $Script:HasHttpClient) { return $pinned }
  $handler = $null
  $client = $null
  try {
    $handler = [System.Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $client = [System.Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromSeconds(20)
    $client.DefaultRequestHeaders.UserAgent.ParseAdd('Anime4K-Installer')
    $task = $client.GetStringAsync($Script:Cfg.MpvApiLatest)
    $json = Wait-UiTask $task
    $rel = $json | ConvertFrom-Json
    # Свойства JSON проверяем через PSObject.Properties: под StrictMode
    # обращение к отсутствующему полю бросает исключение.
    $tagProp = if ($rel) { $rel.PSObject.Properties['tag_name'] } else { $null }
    $tag = if ($tagProp) { [string]$tagProp.Value } else { '' }
    if ($tag -eq $pinned.Tag) { return $pinned }
    if ($tag -match '\Av[0-9]+(?:\.[0-9]+){2,3}\z') {
      $name = "mpv.net-$tag-setup-x64.exe"
      $url = "https://github.com/mpvnet-player/mpv.net/releases/download/$tag/$name"
      $assetsProp = $rel.PSObject.Properties['assets']
      $assets = if ($assetsProp -and $assetsProp.Value) { @($assetsProp.Value) } else { @() }
      $asset = $assets | Where-Object {
        $n = $_.PSObject.Properties['name']
        $u = $_.PSObject.Properties['browser_download_url']
        $n -and $u -and $n.Value -ceq $name -and $u.Value -ceq $url
      } | Select-Object -First 1
      if ($asset) {
        $digestProp = $asset.PSObject.Properties['digest']
        if ($digestProp -and $digestProp.Value -match '\Asha256:([0-9a-fA-F]{64})\z') {
          return @{ Url = $url; Tag = $tag; Name = $name; Sha256 = $Matches[1] }
        }
      }
    }
    Write-Log (T LogMpvNoAsset) 'WARN'
  } catch {
    Write-Log ((T LogMpvApiFallback) -f $_.Exception.Message) 'WARN'
  } finally {
    if ($client) { try { $client.Dispose() } catch {} }
    elseif ($handler) { $handler.Dispose() }
  }
  return $pinned
}

# ------------------------------------------------- Detection: .NET ---
function Test-DotnetVersion {
  # Нужен тот же major/minor и версия не ниже указанной: 10.0.14 тоже подходит.
  param([string]$Version, [version]$Want)
  if ($Version -notmatch '\A[0-9]+\.[0-9]+\.[0-9]+\z') { return $false }
  $v = $null
  if (-not [version]::TryParse($Version, [ref]$v)) { return $false }
  return ($v.Major -eq $Want.Major -and $v.Minor -eq $Want.Minor -and $v -ge $Want)
}

function Test-X64Binary {
  param([string]$Path)
  $reader = $null
  try {
    $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($Path))
    if ($reader.ReadUInt16() -ne 0x5A4D) { return $false }  # MZ
    $reader.BaseStream.Position = 0x3C
    $reader.BaseStream.Position = $reader.ReadUInt32()
    return ($reader.ReadUInt32() -eq 0x4550 -and $reader.ReadUInt16() -eq 0x8664)  # PE, AMD64
  } catch {
    return $false
  } finally {
    if ($reader) { $reader.Dispose() }
  }
}

function Get-DotnetStatus {
  param([switch]$Force, [switch]$SystemOnly)
  if (-not $SystemOnly -and -not $Force -and $null -ne $Script:DotnetStatusCache) { return $Script:DotnetStatusCache }

  $res = @{ Installed = $false; Detail = '' }
  $want = [version]$Script:Cfg.DotnetVersion
  # Читаем x64-представление реестра даже из 32-битного PowerShell. Ничего не запускаем из PATH.
  $roots = @()
  if (-not $SystemOnly) { $roots += @($env:DOTNET_ROOT_X64, $env:DOTNET_ROOT) }
  $hklm = $null
  $key = $null
  try {
    $hklm = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
    $key = $hklm.OpenSubKey('SOFTWARE\dotnet\Setup\InstalledVersions\x64')
    if ($key) { $roots += $key.GetValue('InstallLocation') }
  } catch {} finally {
    if ($key) { $key.Dispose() }
    if ($hklm) { $hklm.Dispose() }
  }
  $pf = if ($env:ProgramW6432) { $env:ProgramW6432 } else { [Environment]::GetFolderPath('ProgramFiles') }
  if ($pf) { $roots += @((Join-Path $pf 'dotnet'), (Join-Path $pf 'dotnet\x64')) }
  foreach ($root in ($roots | Where-Object { $_ } | Select-Object -Unique)) {
    $desktop = [IO.Path]::Combine($root, 'shared\Microsoft.WindowsDesktop.App')
    $hit = Get-ChildItem -LiteralPath $desktop -Directory -ErrorAction SilentlyContinue | Where-Object {
      (Test-DotnetVersion $_.Name $want) -and (Test-X64Binary (Join-Path $_.FullName 'wpfgfx_cor3.dll'))
    } | Select-Object -First 1
    if ($hit) {
      $res.Installed = $true
      $res.Detail = $hit.FullName
      break
    }
  }

  if (-not $SystemOnly) { $Script:DotnetStatusCache = $res }
  return $res
}

# ------------------------------------------------- Detection: Anime4K preset ---
function Read-AnimePreset {
  param([Parameter(Mandatory)][string]$ConfigDir)
  $res = @{ State = 'None'; Shaders = @() }
  $mpvConf = Join-Path $ConfigDir 'mpv.conf'
  $inputConf = Join-Path $ConfigDir 'input.conf'
  $shDir = Join-Path $ConfigDir 'shaders'
  $res.Shaders = @(Get-ChildItem -LiteralPath $shDir -Filter 'Anime4K_*.glsl' -File -Force -ErrorAction SilentlyContinue)
  if ($res.Shaders.Count -gt 0) { $res.State = 'Unknown' }

  try {
    $mpvLines = if ([IO.File]::Exists($mpvConf)) { [IO.File]::ReadAllLines($mpvConf) }
    $inputLines = if ([IO.File]::Exists($inputConf)) { [IO.File]::ReadAllLines($inputConf) }
  } catch {
    $res.State = 'Unknown'
    return $res
  }
  $activeLines = @($mpvLines; $inputLines) | Where-Object { $_ -and $_ -notmatch '^\s*#' }
  if ($activeLines -match 'Anime4K_') { $res.State = 'Unknown' }
  $defaults = @($mpvLines | Where-Object { $_ -match '^\s*glsl-shaders\s*=' })
  if ($defaults.Count -ne 1 -or $defaults[0] -notmatch '^\s*glsl-shaders\s*=\s*"([^"]+)"\s*(?:#.*)?$') { return $res }
  $defaultChain = $Matches[1].Replace('\', '/')

  $bindings = @{}
  foreach ($line in $inputLines) {
    if ($line -match '^\s*CTRL\+([0-6])\s+') {
      $key = $Matches[1]
      if ($bindings.ContainsKey($key)) { return $res }
      if ($key -eq '0' -and $line -match '^\s*CTRL\+0\s+no-osd\s+change-list\s+glsl-shaders\s+clr\s') {
        $bindings[$key] = ''
      } elseif ($key -ne '0' -and $line -match '^\s*CTRL\+[1-6]\s+no-osd\s+change-list\s+glsl-shaders\s+set\s+"([^"]+)"') {
        $bindings[$key] = $Matches[1].Replace('\', '/')
      } else { return $res }
    }
  }
  if ($bindings.Count -ne 7 -or $bindings['1'] -ne $defaultChain) { return $res }

  $available = @{}
  foreach ($shader in $res.Shaders) {
    if ($shader.Length -gt 0) { $available[$shader.Name] = $true }
  }
  foreach ($chain in $bindings.Values) {
    if (-not $chain) { continue }
    foreach ($path in ($chain -split ';')) {
      if ($path -notmatch '\A~~/shaders/(Anime4K_[a-z0-9_]+\.glsl)\z' -or -not $available.ContainsKey($Matches[1])) { return $res }
    }
  }
  # Mode A одинаков в mpv.conf и Ctrl+1; ожидаемые цепочки лежат в Cfg рядом
  # с Url/Sha256 закреплённого архива.
  foreach ($presetName in 'Low', 'High') {
    if ($defaultChain -eq $Script:Cfg.AnimePresets[$presetName].DefaultChain) { $res.State = $presetName }
  }
  return $res
}

function Get-AnimePresetStatus {
  param([switch]$Force)
  $dir = Get-MpvNetConfigDir (Get-MpvNetStatus)
  if (-not $Force -and $Script:AnimePresetCache -and $Script:AnimePresetCache.Path -eq $dir) { return $Script:AnimePresetCache }
  $layout = Read-AnimePreset $dir
  $res = @{ State = $layout.State; Files = $layout.Shaders.Count; Path = $dir }
  $Script:AnimePresetCache = $res
  return $res
}

function Get-PresetStateText {
  # Человекочитаемое описание состояния — общее для UI и логов
  param([Parameter(Mandatory)][hashtable]$Pst)
  switch ($Pst.State) {
    'Low'     { return (T PstLow) }
    'High'    { return (T PstHigh) }
    'Unknown' { return (T PstUnknown) }
    default   { return (T PstNone) }
  }
}

# ------------------------------------------------- Download (с прогрессом, UI жив) ---
function Invoke-DownloadFile {
  param(
    [Parameter(Mandatory)][string]$Url,
    [Parameter(Mandatory)][string]$Dest,
    $Bar = $null,       # System.Windows.Controls.ProgressBar
    $StatusLabel = $null,
    # Сегмент общего прогресса: 0..100% этой загрузки проецируются в [BarMin..BarMax],
    # чтобы полоса не откатывалась назад при переходе к следующему этапу
    [int]$BarMin = 0,
    [int]$BarMax = 100,
    [ValidateRange(1,900)][int]$TimeoutSec = 900
  )
  $dir = Split-Path -Path $Dest -Parent
  if ($dir -and -not (Test-Path -LiteralPath $dir)) {
    New-Item -Path $dir -ItemType Directory -Force | Out-Null
  }
  try {
    if (Test-Path -LiteralPath $Dest) { Remove-Item -LiteralPath $Dest -Force }
  } catch {}
  Write-Log ((T LogDownloading) -f $Url, $Dest)

  $attempts = 3
  for ($attempt = 1; $attempt -le $attempts; $attempt++) {
    Assert-NotCanceled
    $timeout = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds($TimeoutSec))
    $deadline = [Threading.Tasks.Task]::Delay(-1, $timeout.Token)
    # Отмена пользователем рвёт сетевые операции через связанный токен
    $installToken = Get-InstallToken
    $linked = if ($installToken.CanBeCanceled) { [Threading.CancellationTokenSource]::CreateLinkedTokenSource($timeout.Token, $installToken) } else { $null }
    $readToken = if ($linked) { $linked.Token } else { $timeout.Token }
    $client = $null
    $request = $null
    $resp = $null
    $stream = $null
    $fs = $null
    $failure = $null
    try {
      if ($StatusLabel) { $StatusLabel.Text = T DlProgress }
      if ($Bar) { $Bar.IsIndeterminate = $true }
      if ($Script:HasHttpClient) {
        $client = New-Object System.Net.Http.HttpClient
        $client.Timeout = [Threading.Timeout]::InfiniteTimeSpan
        $client.DefaultRequestHeaders.UserAgent.ParseAdd('Anime4K-Installer')
        $respTask = $client.GetAsync($Url, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead, $readToken)
        $resp = Wait-UiTask -Task $respTask -Deadline $deadline
        [void]$resp.EnsureSuccessStatusCode()
        $total = [long]$resp.Content.Headers.ContentLength
        $stream = Wait-UiTask -Task ($resp.Content.ReadAsStreamAsync()) -Deadline $deadline
      } else {
        $request = [Net.WebRequest]::CreateHttp($Url)
        $request.UserAgent = 'Anime4K-Installer'
        $resp = Wait-UiTask -Task ($request.GetResponseAsync()) -Deadline $deadline
        $total = $resp.ContentLength
        $stream = $resp.GetResponseStream()
      }
      if ($Bar -and $total -gt 0) { $Bar.IsIndeterminate = $false }
      $fs = [IO.File]::Create($Dest)

      # 1 МБ вместо 64 КБ: меньше итераций и обращений к диску
      $buf = New-Object byte[] (1024 * 1024)
      [long]$got = 0
      $lastPct = -1
      $lastUi = -1000
      $uiSw = [Diagnostics.Stopwatch]::StartNew()

      while ($true) {
        $readTask = $stream.ReadAsync($buf, 0, $buf.Length, $readToken)
        $n = Wait-UiTask -Task $readTask -Deadline $deadline
        if ($n -le 0) { break }
        $fs.Write($buf, 0, $n)
        $got += $n

        # UI обновляем не чаще 10 раз в секунду, а не на каждый процент/чанк
        if ($Bar -and $total -gt 0 -and ($uiSw.ElapsedMilliseconds - $lastUi -ge 100)) {
          $pct = [int](($got * 100) / $total)
          if ($pct -ne $lastPct) {
            $lastPct = $pct
            $barVal = $BarMin + [int](($pct * ($BarMax - $BarMin)) / 100)
            $Bar.Value = $barVal
            if ($StatusLabel) {
              $mb = '{0:N1} / {1:N1} MB ({2}%)' -f ($got/1MB), ($total/1MB), $pct
              $StatusLabel.Text = "$(T DlProgress) $mb"
            }
          }
          $lastUi = $uiSw.ElapsedMilliseconds
          Invoke-UiPump -Ms 1
        }
      }

      if ($total -gt 0 -and $got -ne $total) {
        throw ((T ErrIncompleteDownload) -f $got, $total)
      }
      if ($got -eq 0) { throw (T ErrEmptyDownload) }
      $fs.Close(); $fs = $null
      if ($Bar) { $Bar.Value = $BarMax }
      Write-Log ((T LogDownloaded) -f $Dest)
      return
    } catch {
      $failure = $_
    } finally {
      try { $timeout.Cancel() } catch {}
      if ($request -and $failure) { try { $request.Abort() } catch {} }
      if ($fs) { try { $fs.Dispose() } catch {} }
      if ($stream) { try { $stream.Dispose() } catch {} }
      if ($resp) { try { $resp.Dispose() } catch {} }
      if ($client) { try { $client.Dispose() } catch {} }
      if ($linked) { try { $linked.Dispose() } catch {} }
      $timeout.Dispose()
      if ($Bar) { $Bar.IsIndeterminate = $false }
    }
    if (Test-Path -LiteralPath $Dest) { Remove-Item -LiteralPath $Dest -Force }
    Assert-NotCanceled
    if ($attempt -ge $attempts) { throw $failure }
    Write-Log ((T LogDownloadRetry) -f $attempt, $attempts, $failure.Exception.Message) 'WARN'
    Wait-UiSlice -Milliseconds (500 * $attempt)
  }
}

function Invoke-ProcessWait {
  param([Parameter(Mandatory)][Diagnostics.Process]$Proc, [int]$TimeoutSec = 600)
  $sw = [Diagnostics.Stopwatch]::StartNew()
  while (-not $Proc.WaitForExit(100)) {
    if ($sw.Elapsed.TotalSeconds -gt $TimeoutSec) {
      try { $Proc.Kill() } catch {}
      throw ((T ErrProcessTimeout) -f $TimeoutSec, $Proc.StartInfo.FileName)
    }
    Wait-UiSlice -Milliseconds 10
  }
  return $Proc.ExitCode
}

function Enter-InstallMutex {
  param([string]$Name, [int]$TimeoutSec = 120)
  $mutex = [Threading.Mutex]::new($false, $Name)
  $acquired = $false
  $sw = [Diagnostics.Stopwatch]::StartNew()
  try {
    do {
      try { $acquired = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $acquired = $true }
      if ($acquired) { return $mutex }
      Assert-NotCanceled
      Wait-UiSlice -Milliseconds 100
    } while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec)
    throw (T ErrInstallBusy)
  } finally {
    if (-not $acquired) { $mutex.Dispose() }
  }
}

# ------------------------------------------------- Install steps ---
function Assert-FileHash {
  param(
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][string]$Expected,
    [ValidateSet('SHA256','SHA512')][string]$Algorithm = 'SHA256'
  )
  $name = [IO.Path]::GetFileName($Path)
  if ((Get-FileHash -LiteralPath $Path -Algorithm $Algorithm).Hash -ne $Expected) {
    throw ((T ErrHashMismatch) -f $Algorithm, $name)
  }
  Write-Log ((T LogHashVerified) -f $Algorithm, $name) 'OK'
}

function Assert-TrustedExecutable {
  param(
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][string[]]$Publisher
  )
  $name = [IO.Path]::GetFileName($Path)
  $sig = Get-AuthenticodeSignature -LiteralPath $Path
  if ($sig.Status -ne 'Valid') {
    throw ((T ErrSignatureInvalid) -f $name, $sig.Status)
  }
  # Для WindowsDesktop Runtime CN может быть «.NET», издатель указан в поле O.
  # Для mpv.net издатель зависит от сертификата релиза, поэтому сверяем
  # ожидаемый идентификатор с полями O/CN субъекта ТОЧНО (без -like).
  if (-not $sig.SignerCertificate) { throw ((T ErrSignerMissing) -f $name) }
  $subject = $sig.SignerCertificate.SubjectName.Name
  $subjectValues = @{}
  foreach ($line in ($sig.SignerCertificate.SubjectName.Decode('UseNewLines') -split '\r?\n')) {
    $entry = $line.Trim()
    $eq = $entry.IndexOf('=')
    if ($eq -le 0) { continue }
    $field = $entry.Substring(0, $eq).Trim().ToUpperInvariant()
    if ($field -notin @('O', 'CN')) { continue }
    if (-not $subjectValues.ContainsKey($field)) {
      $subjectValues[$field] = $entry.Substring($eq + 1).Trim()
    }
  }
  $match = $false
  foreach ($p in $Publisher) {
    foreach ($field in 'O', 'CN') {
      if ($subjectValues.ContainsKey($field) -and
          [string]::Equals($subjectValues[$field], $p, [System.StringComparison]::OrdinalIgnoreCase)) {
        $match = $true
        break
      }
    }
    if ($match) { break }
  }
  if (-not $match) { throw ((T ErrSignerUnexpected) -f $name, $subject, ($Publisher -join ', ')) }
  Write-Log ((T LogSignatureVerified) -f $name) 'OK'
}

function Install-MpvNetSetup {
  param([string]$SetupExe)
  Write-Log ((T LogMpvInstall) -f $SetupExe)
  # Inno Setup: системная установка = /ALLUSERS, требует админа
  $arguments = '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /ALLUSERS'
  $p = [Diagnostics.Process]::Start($SetupExe, $arguments)
  try { $code = Invoke-ProcessWait $p } finally { $p.Dispose() }
  Write-Log ((T LogMpvSetupCode) -f $code)
  if ($code -ne 0) { throw ((T ErrMpvSetupCode) -f $code) }
}

function Install-DotnetRuntime {
  param([string]$InstallerExe)
  Write-Log ((T LogDotnetInstall) -f $InstallerExe)
  $p = [Diagnostics.Process]::Start($InstallerExe, '/install /quiet /norestart')
  try { $code = Invoke-ProcessWait $p } finally { $p.Dispose() }
  Write-Log ((T LogDotnetCode) -f $code)
  # dotnet installer: 0 = ok, 3010 = ok, нужен ребут (подавляем /norestart, считаем успехом)
  if ($code -notin @(0, 3010)) { throw ((T ErrDotnetCode) -f $code) }
  return $code
}

function Expand-ZipFileSafe {
  param(
    [Parameter(Mandatory)][string]$ZipPath,
    [Parameter(Mandatory)][string]$DestinationPath
  )
  Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
  $destFull = [System.IO.Path]::GetFullPath($DestinationPath)
  if (-not $destFull.EndsWith([System.IO.Path]::DirectorySeparatorChar)) {
    $destFull += [System.IO.Path]::DirectorySeparatorChar
  }
  $archive = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
  try {
    foreach ($entry in $archive.Entries) {
      $entryPath = $entry.FullName -replace '/', '\'
      if ([string]::IsNullOrWhiteSpace($entryPath)) { continue }
      $targetPath = [System.IO.Path]::GetFullPath((Join-Path $destFull $entryPath))
      if (-not $targetPath.StartsWith($destFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw ((T ErrZipSlip) -f $entry.FullName)
      }
      $isDir = $entry.FullName.EndsWith('/') -or $entry.FullName.EndsWith('\') -or $entry.Name -eq ''
      if ($isDir) {
        if (-not (Test-Path -LiteralPath $targetPath)) {
          New-Item -Path $targetPath -ItemType Directory -Force | Out-Null
        }
        continue
      }
      $parent = Split-Path -Path $targetPath -Parent
      if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -Path $parent -ItemType Directory -Force | Out-Null
      }
      $entryStream = $entry.Open()
      try {
        $fileStream = [System.IO.File]::Open($targetPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        try { $entryStream.CopyTo($fileStream) } finally { $fileStream.Dispose() }
      } finally {
        $entryStream.Dispose()
      }
    }
  } finally {
    $archive.Dispose()
  }
}

function Assert-MpvNetNotRunning {
  $procs = @(Get-Process -Name 'mpvnet' -ErrorAction SilentlyContinue)
  if ($procs.Count -gt 0) {
    throw (T MpvRunning)
  }
}

function Install-AnimePreset {
  param(
    [ValidateSet('Low','High')][string]$Which,
    [Parameter(Mandatory)][string]$ConfigDir,
    [int]$BarMin = 0,
    [int]$BarMax = 100
  )
  Assert-MpvNetNotRunning
  Assert-NotCanceled
  $presetSource = $Script:Cfg.AnimePresets[$Which]
  $work = New-TempDir
  $zip = Join-Path $work ("Anime4K_$Which.zip")
  $tmp = Join-Path $work 'extract'
  try {
    Invoke-DownloadFile -Url $presetSource.Url -Dest $zip -Bar $Script:Bar -StatusLabel $Script:LblStatus -BarMin $BarMin -BarMax $BarMax
    Assert-FileHash -Path $zip -Expected $presetSource.Sha256

    New-Item -Path $tmp -ItemType Directory -Force | Out-Null
    Write-Log ((T LogExtracting) -f $zip, $tmp)
    Expand-ZipFileSafe -ZipPath $zip -DestinationPath $tmp

    # Принимаем плоскую раскладку или один каталог-обёртку. Системные файлы macOS не копируем.
    $roots = @($tmp; Get-ChildItem -LiteralPath $tmp -Directory | Select-Object -ExpandProperty FullName)
    $sources = @($roots | Where-Object { [IO.File]::Exists((Join-Path $_ 'mpv.conf')) })
    if ($sources.Count -ne 1) { throw (T ErrPresetOneConf) }
    $source = $sources[0]
    $layout = Read-AnimePreset $source
    if ($layout.State -ne $Which) { throw ((T ErrPresetIncomplete) -f $Which) }

    # Кладём шейдеры до конфигов: конфиги начинают ссылаться на них только в конце.
    $files = @($layout.Shaders | ForEach-Object { Join-Path 'shaders' $_.Name }) + @('input.conf', 'mpv.conf')
    Write-Log ((T LogPresetCopying) -f $ConfigDir)
    # До начала транзакции: после неё отмена уже не прерывает замену файлов
    Assert-NotCanceled
    Update-AnimePresetFiles -Source $source -Destination $ConfigDir -Files $files
    $Script:AnimePresetCache = $null
    Write-Log ((T LogPresetInstalled) -f $Which, $ConfigDir) 'OK'
  } finally {
    try { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue } catch {}
  }
}

function Update-AnimePresetFiles {
  param([string]$Source, [string]$Destination, [string[]]$Files)
  $sha = [Security.Cryptography.SHA256]::Create()
  try {
    $key = [IO.Path]::GetFullPath($Destination).TrimEnd('\').ToUpperInvariant()
    $lockName = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($key))).Replace('-', '')
  } finally { $sha.Dispose() }
  $shDir = Join-Path $Destination 'shaders'
  $work = Join-Path $Destination ('.Anime4K-' + [Guid]::NewGuid().ToString('N'))
  $changes = New-Object 'Collections.Generic.List[hashtable]'
  $keepBackup = $false
  $destCreated = $false
  $shadersCreated = $false
  $committed = $false
  $mutex = Enter-InstallMutex "Global\Anime4K-Preset-$lockName"
  try {
    foreach ($dir in @($Destination, $shDir)) {
      if ([IO.Directory]::Exists($dir) -and ([IO.File]::GetAttributes($dir) -band [IO.FileAttributes]::ReparsePoint)) {
        throw ((T ErrDestReparse) -f $dir)
      }
    }
    if (-not [IO.Directory]::Exists($Destination)) {
      [void][IO.Directory]::CreateDirectory($Destination)
      $destCreated = $true
    }
    [void][IO.Directory]::CreateDirectory($work)
    $backupDir = Join-Path $work 'backup'
    [void][IO.Directory]::CreateDirectory($backupDir)

    foreach ($relative in $Files) {
      $name = [IO.Path]::GetFileName($relative)
      $target = Join-Path $Destination $relative
      if ([IO.Directory]::Exists($target) -or ([IO.File]::Exists($target) -and ([IO.File]::GetAttributes($target) -band [IO.FileAttributes]::ReparsePoint))) {
        throw ((T ErrTargetNotFile) -f $target)
      }
      $stage = Join-Path $work $name
      [IO.File]::Copy((Join-Path $Source $relative), $stage)
      $changes.Add(@{ Target = $target; Stage = $stage; Backup = (Join-Path $backupDir $name); Added = $false })
    }

    if (-not [IO.Directory]::Exists($shDir)) {
      [void][IO.Directory]::CreateDirectory($shDir)
      $shadersCreated = $true
    }
    foreach ($change in $changes) {
      if ([IO.File]::Exists($change.Target)) {
        [IO.File]::Replace($change.Stage, $change.Target, $change.Backup)
      } else {
        [IO.File]::Move($change.Stage, $change.Target)
        $change.Added = $true
      }
    }
    $committed = $true
  } catch {
    $failure = $_
    for ($i = $changes.Count - 1; $i -ge 0; $i--) {
      $change = $changes[$i]
      try {
        if ([IO.File]::Exists($change.Backup)) {
          if ([IO.File]::Exists($change.Target)) {
            [IO.File]::Replace($change.Backup, $change.Target, [NullString]::Value)
          } else {
            [IO.File]::Move($change.Backup, $change.Target)
          }
        } elseif ($change.Added) {
          [IO.File]::Delete($change.Target)
        }
      } catch {
        $keepBackup = $true
        Write-Log ((T LogRestoreFailed) -f $change.Target, $_.Exception.Message) 'ERROR'
      }
    }
    if ($keepBackup) {
      $hasBackup = $false
      try { $hasBackup = [IO.Directory]::Exists($backupDir) -and ([IO.Directory]::GetFiles($backupDir).Length -gt 0) } catch {}
      if ($hasBackup) { throw ((T ErrRollbackFailed) -f $failure.Exception.Message, $backupDir) }
      throw ((T ErrRollbackFailedNoBackup) -f $failure.Exception.Message)
    }
    if ($shadersCreated) { try { [IO.Directory]::Delete($shDir) } catch {} }
    throw $failure
  } finally {
    if (-not $keepBackup -and [IO.Directory]::Exists($work)) {
      try { [IO.Directory]::Delete($work, $true) } catch { Write-Log ((T LogCleanupFailed) -f $work) 'WARN' }
    }
    if ($destCreated -and -not $committed -and -not $keepBackup) { try { [IO.Directory]::Delete($Destination) } catch {} }
    $mutex.ReleaseMutex()
    $mutex.Dispose()
  }
}

# ------------------------------------------------- Скроллбар (общий XAML) ---
# Ресурсы между окнами не наследуются, поэтому тонкий тёмный скроллбар держим
# одним фрагментом и подставляем в Window.Resources каждого окна по маркеру
# <!--@SCROLLBAR@--> (подстановка — в New-WpfWindow).
# Вид: трек прозрачный, стрелок нет, ползунок-«пилюля»; при наведении и
# перетаскивании он становится шире и ярче — как в Windows 11 Fluent.
$Script:ScrollBarXaml = @'
    <ControlTemplate x:Key="TplScrollThumbV" TargetType="Thumb">
      <Border x:Name="tb" Background="#40FFFFFF" CornerRadius="4" Margin="3,2"/>
      <ControlTemplate.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter TargetName="tb" Property="Background" Value="#73FFFFFF"/>
          <Setter TargetName="tb" Property="Margin" Value="2,1"/>
        </Trigger>
        <Trigger Property="IsDragging" Value="True">
          <Setter TargetName="tb" Property="Background" Value="#A6FFFFFF"/>
          <Setter TargetName="tb" Property="Margin" Value="2,1"/>
        </Trigger>
      </ControlTemplate.Triggers>
    </ControlTemplate>
    <ControlTemplate x:Key="TplScrollThumbH" TargetType="Thumb">
      <Border x:Name="tb" Background="#40FFFFFF" CornerRadius="4" Margin="2,3"/>
      <ControlTemplate.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter TargetName="tb" Property="Background" Value="#73FFFFFF"/>
          <Setter TargetName="tb" Property="Margin" Value="1,2"/>
        </Trigger>
        <Trigger Property="IsDragging" Value="True">
          <Setter TargetName="tb" Property="Background" Value="#A6FFFFFF"/>
          <Setter TargetName="tb" Property="Margin" Value="1,2"/>
        </Trigger>
      </ControlTemplate.Triggers>
    </ControlTemplate>
    <ControlTemplate x:Key="TplScrollBarV" TargetType="ScrollBar">
      <Grid Background="Transparent">
        <Track x:Name="PART_Track" Orientation="Vertical" IsDirectionReversed="True">
          <Track.DecreaseRepeatButton>
            <RepeatButton Command="ScrollBar.PageUpCommand" Focusable="False" Opacity="0"/>
          </Track.DecreaseRepeatButton>
          <Track.Thumb>
            <Thumb MinHeight="34" Template="{StaticResource TplScrollThumbV}"/>
          </Track.Thumb>
          <Track.IncreaseRepeatButton>
            <RepeatButton Command="ScrollBar.PageDownCommand" Focusable="False" Opacity="0"/>
          </Track.IncreaseRepeatButton>
        </Track>
      </Grid>
    </ControlTemplate>
    <ControlTemplate x:Key="TplScrollBarH" TargetType="ScrollBar">
      <Grid Background="Transparent">
        <Track x:Name="PART_Track" Orientation="Horizontal">
          <Track.DecreaseRepeatButton>
            <RepeatButton Command="ScrollBar.PageLeftCommand" Focusable="False" Opacity="0"/>
          </Track.DecreaseRepeatButton>
          <Track.Thumb>
            <Thumb MinWidth="34" Template="{StaticResource TplScrollThumbH}"/>
          </Track.Thumb>
          <Track.IncreaseRepeatButton>
            <RepeatButton Command="ScrollBar.PageRightCommand" Focusable="False" Opacity="0"/>
          </Track.IncreaseRepeatButton>
        </Track>
      </Grid>
    </ControlTemplate>
    <Style x:Key="FluentScrollBar" TargetType="ScrollBar">
      <Setter Property="Width" Value="12"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template" Value="{StaticResource TplScrollBarV}"/>
      <Style.Triggers>
        <Trigger Property="Orientation" Value="Horizontal">
          <Setter Property="Width" Value="Auto"/>
          <Setter Property="Height" Value="12"/>
          <Setter Property="Template" Value="{StaticResource TplScrollBarH}"/>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style TargetType="ScrollBar" BasedOn="{StaticResource FluentScrollBar}"/>
'@

# ------------------------------------------------- XAML: главное окно ---
$Script:MainXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="mpv.net + Anime4K — Установщик" Height="935" Width="1100"
        MinHeight="600" MinWidth="820" WindowStartupLocation="CenterScreen"
        ResizeMode="CanMinimize"
        Background="Transparent" Foreground="#E6E6E6" FontFamily="Segoe UI Variable, Segoe UI" FontSize="14">
  <Window.Resources>
    <!--@SCROLLBAR@-->
    <!-- Токены: только Brush (Color->Brush через StaticResource падает).
         Фон — Transparent, поверхности с альфой (AARRGGBB): сквозь них видна Mica
         на Windows 11. Если backdrop недоступен, Enable-FluentChrome вернёт сплошной
         #202020, и полупрозрачные поверхности смешаются с ним как раньше. -->
    <SolidColorBrush x:Key="B_Card" Color="#A62B2B2B"/>
    <SolidColorBrush x:Key="B_CardHover" Color="#C0323232"/>
    <SolidColorBrush x:Key="B_Subtle" Color="#A62D2D2D"/>
    <SolidColorBrush x:Key="B_Pressed" Color="#E0262626"/>
    <SolidColorBrush x:Key="B_Log" Color="#D9101010"/>
    <SolidColorBrush x:Key="B_LogText" Color="#D6D6D6"/>
    <SolidColorBrush x:Key="B_Border" Color="#59333333"/>
    <SolidColorBrush x:Key="B_BorderStrong" Color="#73454545"/>
    <SolidColorBrush x:Key="B_Accent" Color="#60CDFF"/>
    <SolidColorBrush x:Key="B_AccentHover" Color="#70D3FF"/>
    <SolidColorBrush x:Key="B_AccentPressed" Color="#40B0E0"/>
    <SolidColorBrush x:Key="B_OnAccent" Color="#000000"/>
    <SolidColorBrush x:Key="B_TextPrimary" Color="#FFFFFF"/>
    <SolidColorBrush x:Key="B_TextSec" Color="#C7C7C7"/>
    <SolidColorBrush x:Key="B_Success" Color="#6CCB5F"/>
    <SolidColorBrush x:Key="B_Warning" Color="#FCE100"/>
    <SolidColorBrush x:Key="B_Error" Color="#FF99A4"/>
    <SolidColorBrush x:Key="B_SuccessBg" Color="#1A3320"/>
    <SolidColorBrush x:Key="B_WarningBg" Color="#3A3000"/>
    <SolidColorBrush x:Key="B_ErrorBg" Color="#3A1D20"/>
    <!-- Консоль логов: фон и цвета уровней (строки красит Write-Log) -->
    <SolidColorBrush x:Key="B_Console" Color="#E60E0E12"/>
    <SolidColorBrush x:Key="B_LogTs" Color="#7C8494"/>
    <SolidColorBrush x:Key="B_LogInfo" Color="#60CDFF"/>
    <SolidColorBrush x:Key="B_LogWarn" Color="#FCE100"/>
    <SolidColorBrush x:Key="B_LogError" Color="#FF99A4"/>
    <FontFamily x:Key="F_Mono">Cascadia Code, Consolas</FontFamily>
    <FontFamily x:Key="F_Icons">Segoe MDL2 Assets</FontFamily>
    <!-- Focus-ring: только рамка (AdornedElementPlaceholder здесь лишний) -->
    <Style x:Key="FocusRing">
      <Setter Property="Control.Template">
        <Setter.Value>
          <ControlTemplate>
            <Rectangle Margin="-3" RadiusX="5" RadiusY="5" StrokeThickness="2"
                       Stroke="{StaticResource B_Accent}" SnapsToDevicePixels="True"/>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <!-- Карточка: без Margin в стиле, ритм задают explicit Margin у инстансов -->
    <Style x:Key="Card" TargetType="Border">
      <Setter Property="Background" Value="{StaticResource B_Card}"/>
      <Setter Property="BorderBrush" Value="{StaticResource B_Border}"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="CornerRadius" Value="8"/>
      <Setter Property="Padding" Value="16"/>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter Property="BorderBrush" Value="{StaticResource B_BorderStrong}"/>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="Muted" TargetType="TextBlock">
      <Setter Property="Foreground" Value="{StaticResource B_TextSec}"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="TextWrapping" Value="Wrap"/>
      <Setter Property="LineHeight" Value="17"/>
    </Style>
    <Style x:Key="H2" TargetType="TextBlock">
      <Setter Property="FontSize" Value="14"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Foreground" Value="{StaticResource B_TextPrimary}"/>
      <Setter Property="Margin" Value="0,8,0,8"/>
    </Style>
    <Style x:Key="Badge" TargetType="Border">
      <Setter Property="CornerRadius" Value="4"/>
      <Setter Property="Padding" Value="8,3"/>
      <Setter Property="Margin" Value="0,8,0,0"/>
      <Setter Property="HorizontalAlignment" Value="Left"/>
    </Style>
    <Style x:Key="Kbd" TargetType="Border">
      <Setter Property="Background" Value="{StaticResource B_Log}"/>
      <Setter Property="BorderBrush" Value="{StaticResource B_BorderStrong}"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="CornerRadius" Value="4"/>
      <Setter Property="Padding" Value="6,2"/>
      <Setter Property="Margin" Value="0,0,6,0"/>
    </Style>
    <!-- Два шаблона: secondary и primary (общий hover не должен перебивать accent) -->
    <ControlTemplate x:Key="TplButton" TargetType="Button">
      <Border x:Name="b" Background="{TemplateBinding Background}"
              BorderBrush="{TemplateBinding BorderBrush}"
              BorderThickness="{TemplateBinding BorderThickness}"
              CornerRadius="4" Padding="{TemplateBinding Padding}">
        <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
      </Border>
      <ControlTemplate.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter TargetName="b" Property="Background" Value="{StaticResource B_CardHover}"/>
        </Trigger>
        <Trigger Property="IsPressed" Value="True">
          <Setter TargetName="b" Property="Background" Value="{StaticResource B_Pressed}"/>
        </Trigger>
        <Trigger Property="IsEnabled" Value="False">
          <Setter TargetName="b" Property="Opacity" Value="0.45"/>
        </Trigger>
      </ControlTemplate.Triggers>
    </ControlTemplate>
    <ControlTemplate x:Key="TplPrimary" TargetType="Button">
      <Border x:Name="b" Background="{TemplateBinding Background}"
              CornerRadius="8" Padding="{TemplateBinding Padding}">
        <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
      </Border>
      <ControlTemplate.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter TargetName="b" Property="Background" Value="{StaticResource B_AccentHover}"/>
        </Trigger>
        <Trigger Property="IsPressed" Value="True">
          <Setter TargetName="b" Property="Background" Value="{StaticResource B_AccentPressed}"/>
        </Trigger>
        <Trigger Property="IsEnabled" Value="False">
          <Setter TargetName="b" Property="Opacity" Value="0.45"/>
        </Trigger>
      </ControlTemplate.Triggers>
    </ControlTemplate>
    <Style TargetType="Button">
      <Setter Property="MinHeight" Value="32"/>
      <Setter Property="Padding" Value="12,6"/>
      <Setter Property="Margin" Value="0,0,8,0"/>
      <Setter Property="Background" Value="{StaticResource B_Subtle}"/>
      <Setter Property="Foreground" Value="{StaticResource B_TextPrimary}"/>
      <Setter Property="BorderBrush" Value="{StaticResource B_BorderStrong}"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{StaticResource FocusRing}"/>
      <Setter Property="Template" Value="{StaticResource TplButton}"/>
    </Style>
    <Style x:Key="PrimaryButton" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Template" Value="{StaticResource TplPrimary}"/>
      <Setter Property="Background" Value="{StaticResource B_Accent}"/>
      <Setter Property="Foreground" Value="{StaticResource B_OnAccent}"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="FontSize" Value="14"/>
      <Setter Property="MinHeight" Value="44"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="HorizontalAlignment" Value="Stretch"/>
    </Style>
    <!-- Выбор пресета: акцентный «чип» вместо стандартной радиокнопки.
         Состояние видно по заливке, рамке, закрашенному кружку с галочкой и
         бейджу справа (текст бейджа — в Tag, чтобы переводить его в Set-Language).
         Шаблон растягивается на всю ширину карточки, поэтому клик по ней тоже
         переключает пресет. -->
    <Style x:Key="PresetRadio" TargetType="RadioButton">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{StaticResource FocusRing}"/>
      <Setter Property="Foreground" Value="{StaticResource B_TextPrimary}"/>
      <Setter Property="FontSize" Value="14"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="HorizontalAlignment" Value="Stretch"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <Border x:Name="chip" CornerRadius="8" BorderThickness="1"
                    BorderBrush="#30FFFFFF" Background="#08FFFFFF" Padding="9,7">
              <Grid>
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="Auto"/>
                  <ColumnDefinition Width="*"/>
                  <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <!-- Индикатор: пустое кольцо -> акцентный круг с галочкой -->
                <Grid Width="18" Height="18" Margin="0,0,10,0" VerticalAlignment="Center">
                  <Ellipse x:Name="ring" Stroke="#7E8798" StrokeThickness="1.5" Fill="Transparent"/>
                  <Ellipse x:Name="core" Width="10" Height="10" Fill="{StaticResource B_Accent}" Opacity="0"/>
                  <TextBlock x:Name="tick" FontFamily="{StaticResource F_Icons}" FontSize="10"
                             Text="&#xE73E;" Foreground="#00131A" Opacity="0" Margin="0,0,0,1"
                             HorizontalAlignment="Center" VerticalAlignment="Center"/>
                </Grid>
                <ContentPresenter x:Name="header" Grid.Column="1" VerticalAlignment="Center"
                                  HorizontalAlignment="Left"
                                  TextBlock.Foreground="{StaticResource B_TextSec}"/>
                <!-- Бейдж состояния: он есть и у невыбранного профиля, чтобы правая
                     часть карточки не пустовала. Текст берём из Tag (выбран) и
                     AutomationProperties.HelpText (не выбран) — оба переводятся. -->
                <Border x:Name="badge" Grid.Column="2" CornerRadius="4" Padding="7,2"
                        Background="#12FFFFFF" VerticalAlignment="Center">
                  <Grid>
                    <TextBlock x:Name="lblUnsel"
                               Text="{Binding RelativeSource={RelativeSource TemplatedParent}, Path=(AutomationProperties.HelpText)}"
                               Foreground="#8A8F9C" FontSize="10" FontWeight="SemiBold"/>
                    <TextBlock x:Name="lblSel" Text="{TemplateBinding Tag}" Visibility="Collapsed"
                               Foreground="{StaticResource B_Accent}" FontSize="10" FontWeight="Bold"/>
                  </Grid>
                </Border>
              </Grid>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="chip" Property="Background" Value="#14FFFFFF"/>
              </Trigger>
              <Trigger Property="IsChecked" Value="False">
                <Setter TargetName="chip" Property="Background" Value="#08FFFFFF"/>
                <Setter TargetName="chip" Property="BorderBrush" Value="#30FFFFFF"/>
                <Setter TargetName="badge" Property="Background" Value="#12FFFFFF"/>
                <Setter TargetName="lblSel" Property="Visibility" Value="Collapsed"/>
                <Setter TargetName="lblUnsel" Property="Visibility" Value="Visible"/>
                <Setter TargetName="header" Property="TextBlock.Foreground" Value="{StaticResource B_TextSec}"/>
              </Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="chip" Property="Background" Value="#1260CDFF"/>
                <Setter TargetName="chip" Property="BorderBrush" Value="#8060CDFF"/>
                <Setter TargetName="ring" Property="Stroke" Value="{StaticResource B_Accent}"/>
                <Setter TargetName="core" Property="Opacity" Value="1"/>
                <Setter TargetName="tick" Property="Opacity" Value="1"/>
                <Setter TargetName="badge" Property="Background" Value="#2A60CDFF"/>
                <Setter TargetName="lblSel" Property="Visibility" Value="Visible"/>
                <Setter TargetName="lblUnsel" Property="Visibility" Value="Collapsed"/>
                <Setter TargetName="header" Property="TextBlock.Foreground" Value="{StaticResource B_TextPrimary}"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="chip" Property="Opacity" Value="0.45"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <!-- Язык: один сегмент «пилюли» RU | EN. Подложку-акцент рисует соседний
         langInd (см. XAML шапки), поэтому фон сегмента прозрачный, а текст
         активного сегмента — тёмный (B_OnAccent), чтобы читался на акценте. -->
    <Style x:Key="LangSegment" TargetType="RadioButton">
      <Setter Property="Width" Value="44"/>
      <Setter Property="Height" Value="28"/>
      <Setter Property="Foreground" Value="{StaticResource B_TextSec}"/>
      <Setter Property="FontSize" Value="12.5"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{StaticResource FocusRing}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <Border x:Name="seg" Background="Transparent" CornerRadius="7">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True">
                <Setter Property="Foreground" Value="{StaticResource B_OnAccent}"/>
              </Trigger>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="seg" Property="Background" Value="#26FFFFFF"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <!-- Прогресс: PART_Track=фон, PART_Indicator=заливка; indeterminate=мягкий pulse -->
    <Style x:Key="FluentProgress" TargetType="ProgressBar">
      <Setter Property="Height" Value="8"/>
      <Setter Property="Minimum" Value="0"/>
      <Setter Property="Maximum" Value="100"/>
      <Setter Property="Background" Value="{StaticResource B_Border}"/>
      <Setter Property="Foreground" Value="{StaticResource B_Accent}"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ProgressBar">
            <Grid ClipToBounds="True">
              <Border x:Name="PART_Track" Background="{TemplateBinding Background}" CornerRadius="4"/>
              <Border x:Name="PART_Indicator" Background="{TemplateBinding Foreground}"
                      CornerRadius="4" HorizontalAlignment="Left"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsIndeterminate" Value="True">
                <Setter TargetName="PART_Indicator" Property="HorizontalAlignment" Value="Stretch"/>
                <Trigger.EnterActions>
                  <BeginStoryboard>
                    <Storyboard RepeatBehavior="Forever" AutoReverse="True">
                      <DoubleAnimation Storyboard.TargetName="PART_Indicator"
                                       Storyboard.TargetProperty="Opacity"
                                       From="0.35" To="0.9" Duration="0:0:0.6"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.EnterActions>
                <Trigger.ExitActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="PART_Indicator"
                                       Storyboard.TargetProperty="Opacity"
                                       To="1" Duration="0:0:0.15"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.ExitActions>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <!-- Окно логов: карточка с кастомной шапкой (иконка терминала + анимированный
         шеврон) и тёмной консолью внутри. Строки красит Write-Log через RichTextBox. -->
    <Style x:Key="LogExpander" TargetType="Expander">
      <Setter Property="Foreground" Value="{StaticResource B_TextSec}"/>
      <Setter Property="Margin" Value="0,10,0,0"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Expander">
            <Border Background="{StaticResource B_Card}" BorderBrush="{StaticResource B_Border}"
                    BorderThickness="1" CornerRadius="8">
              <DockPanel>
                <ToggleButton x:Name="HeaderSite" DockPanel.Dock="Top" Cursor="Hand"
                              Content="{TemplateBinding Header}"
                              Foreground="{TemplateBinding Foreground}"
                              FocusVisualStyle="{StaticResource FocusRing}"
                              IsChecked="{Binding IsExpanded, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}">
                  <ToggleButton.Template>
                    <ControlTemplate TargetType="ToggleButton">
                      <Grid>
                        <Border x:Name="hb" Background="Transparent" CornerRadius="6" Margin="4"/>
                        <Grid Margin="14,9,12,9">
                          <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="Auto"/>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="Auto"/>
                          </Grid.ColumnDefinitions>
                          <TextBlock Text="&#xE756;" FontFamily="{StaticResource F_Icons}" FontSize="15"
                                     Foreground="{StaticResource B_Accent}" VerticalAlignment="Center" Margin="0,0,10,0"/>
                          <ContentPresenter Grid.Column="1" Content="{TemplateBinding Content}" VerticalAlignment="Center"
                                            TextElement.Foreground="{TemplateBinding Foreground}"
                                            TextElement.FontWeight="SemiBold"/>
                          <Path x:Name="chev" Grid.Column="2" Data="M 1 1 L 6 6 L 11 1" Stroke="{StaticResource B_TextSec}"
                                StrokeThickness="1.7" StrokeStartLineCap="Round" StrokeEndLineCap="Round"
                                VerticalAlignment="Center" Margin="12,0,2,0" RenderTransformOrigin="0.5,0.5">
                            <Path.RenderTransform>
                              <RotateTransform Angle="0"/>
                            </Path.RenderTransform>
                          </Path>
                        </Grid>
                      </Grid>
                      <ControlTemplate.Triggers>
                        <Trigger Property="IsMouseOver" Value="True">
                          <Setter TargetName="hb" Property="Background" Value="{StaticResource B_CardHover}"/>
                          <Setter Property="Foreground" Value="{StaticResource B_TextPrimary}"/>
                          <Setter TargetName="chev" Property="Stroke" Value="{StaticResource B_TextPrimary}"/>
                        </Trigger>
                        <Trigger Property="IsChecked" Value="True">
                          <Setter TargetName="chev" Property="Stroke" Value="{StaticResource B_Accent}"/>
                          <Trigger.EnterActions>
                            <BeginStoryboard>
                              <Storyboard>
                                <DoubleAnimation Storyboard.TargetName="chev"
                                                 Storyboard.TargetProperty="(UIElement.RenderTransform).(RotateTransform.Angle)"
                                                 To="180" Duration="0:0:0.18">
                                  <DoubleAnimation.EasingFunction>
                                    <CubicEase EasingMode="EaseOut"/>
                                  </DoubleAnimation.EasingFunction>
                                </DoubleAnimation>
                              </Storyboard>
                            </BeginStoryboard>
                          </Trigger.EnterActions>
                          <Trigger.ExitActions>
                            <BeginStoryboard>
                              <Storyboard>
                                <DoubleAnimation Storyboard.TargetName="chev"
                                                 Storyboard.TargetProperty="(UIElement.RenderTransform).(RotateTransform.Angle)"
                                                 To="0" Duration="0:0:0.18"/>
                              </Storyboard>
                            </BeginStoryboard>
                          </Trigger.ExitActions>
                        </Trigger>
                      </ControlTemplate.Triggers>
                    </ControlTemplate>
                  </ToggleButton.Template>
                </ToggleButton>
                <Border x:Name="Console" Visibility="Collapsed" Background="{StaticResource B_Console}"
                        BorderBrush="{StaticResource B_Border}" BorderThickness="0,1,0,0"
                        CornerRadius="0,0,7,7" Padding="12,10,8,10">
                  <ContentPresenter/>
                </Border>
              </DockPanel>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsExpanded" Value="True">
                <Setter TargetName="Console" Property="Visibility" Value="Visible"/>
                <Trigger.EnterActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="Console" Storyboard.TargetProperty="Opacity"
                                       From="0" To="1" Duration="0:0:0.15"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.EnterActions>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <!-- Консоль: прозрачный фон (его даёт Border шаблона), моноширинный шрифт -->
    <Style x:Key="LogConsole" TargetType="RichTextBox">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Foreground" Value="{StaticResource B_LogText}"/>
      <Setter Property="FontFamily" Value="{StaticResource F_Mono}"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Padding" Value="0"/>
      <Setter Property="IsReadOnly" Value="True"/>
      <Setter Property="IsReadOnlyCaretVisible" Value="False"/>
      <Setter Property="IsUndoEnabled" Value="False"/>
      <Setter Property="VerticalScrollBarVisibility" Value="Auto"/>
      <Setter Property="HorizontalScrollBarVisibility" Value="Disabled"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
    </Style>
  </Window.Resources>
  <ScrollViewer VerticalScrollBarVisibility="Auto" Padding="20">
    <StackPanel>
      <!-- Header -->
      <Grid Margin="0,0,0,12">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <StackPanel>
          <TextBlock Text="mpv.net + Anime4K" FontSize="24" FontWeight="Bold"/>
          <TextBlock x:Name="txtSubtitle" Style="{StaticResource Muted}" Text="Системная установка • .NET 10 Desktop Runtime • GLSL-пресеты v4.0.1"/>
        </StackPanel>
        <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
          <!-- Сегментный переключатель RU | EN: серая «пилюля», акцентная подложка
               (langInd) плавно съезжает под активный сегмент; сдвиг анимирует
               Set-Language (шаг = ширина сегмента, 44). -->
          <Border x:Name="langSwitch" Margin="0,0,8,0" Padding="3" CornerRadius="9"
                  Background="{StaticResource B_Subtle}"
                  BorderBrush="{StaticResource B_BorderStrong}" BorderThickness="1"
                  ToolTip="RU / EN">
            <Grid>
              <Border x:Name="langInd" Width="44" Height="28" CornerRadius="7"
                      Background="{StaticResource B_Accent}" HorizontalAlignment="Left">
                <Border.RenderTransform>
                  <TranslateTransform X="0"/>
                </Border.RenderTransform>
              </Border>
              <StackPanel Orientation="Horizontal">
                <RadioButton x:Name="btnLangRu" GroupName="Lang" Content="RU"
                             Style="{StaticResource LangSegment}" ToolTip="Русский"/>
                <RadioButton x:Name="btnLangEn" GroupName="Lang" Content="EN"
                             Style="{StaticResource LangSegment}" ToolTip="English"/>
              </StackPanel>
            </Grid>
          </Border>
          <Button x:Name="btnRecheck" Content="⟳ Проверить снова" Margin="0,0,0,0"/>
        </StackPanel>
      </Grid>

      <!-- Step 1: статус -->
      <TextBlock x:Name="txtStep1" Style="{StaticResource H2}" Text="Шаг 1 — Проверка компонентов"/>
      <UniformGrid Columns="2">
        <Border Style="{StaticResource Card}" Margin="0,0,6,12">
          <StackPanel>
            <StackPanel Orientation="Horizontal">
              <Ellipse x:Name="dotMpv" Width="12" Height="12" Fill="#8A8F9C" Margin="0,0,8,0" VerticalAlignment="Center"/>
              <TextBlock x:Name="txtMpvTitle" Text="mpv.net (системно)" FontWeight="SemiBold"/>
            </StackPanel>
            <TextBlock x:Name="lblMpvStatus" Style="{StaticResource Muted}" Text="Проверка…" Margin="0,6,0,0"/>
            <TextBlock x:Name="txtMpvSub" Style="{StaticResource Muted}" Text="Установщик: *-setup-x64.exe, ключи /VERYSILENT /ALLUSERS"/>
          </StackPanel>
        </Border>
        <Border Style="{StaticResource Card}" Margin="6,0,0,12">
          <StackPanel>
            <StackPanel Orientation="Horizontal">
              <Ellipse x:Name="dotNet" Width="12" Height="12" Fill="#8A8F9C" Margin="0,0,8,0" VerticalAlignment="Center"/>
              <TextBlock Text=".NET Desktop Runtime 10.0.13 x64" FontWeight="SemiBold"/>
            </StackPanel>
            <TextBlock x:Name="lblDotStatus" Style="{StaticResource Muted}" Text="Проверка…" Margin="0,6,0,0"/>
            <TextBlock Style="{StaticResource Muted}" Text="windowsdesktop-runtime-10.0.13-win-x64.exe, /quiet"/>
          </StackPanel>
        </Border>
      </UniformGrid>

      <!-- Step 2: пресет -->
      <TextBlock x:Name="txtStep2" Style="{StaticResource H2}" Text="Шаг 2 — Пресет Anime4K (активная папка конфигурации mpv.net)"/>
      <!-- Статус: какой пресет уже установлен (детект по mpv.conf/input.conf) -->
      <StackPanel Orientation="Horizontal" Margin="0,0,0,8">
        <Ellipse x:Name="dotPreset" Width="12" Height="12" Fill="#8A8F9C" Margin="0,0,8,0" VerticalAlignment="Center"/>
        <TextBlock x:Name="lblPresetStatus" Style="{StaticResource Muted}" Text="Проверка…" VerticalAlignment="Center"/>
      </StackPanel>
      <UniformGrid Columns="2">
        <Border Style="{StaticResource Card}" Margin="0,0,6,12">
          <StackPanel>
            <RadioButton x:Name="rbLow" Style="{StaticResource PresetRadio}" Content="Low-end GPU" Tag="ВЫБРАНО" AutomationProperties.HelpText="НЕ ВЫБРАНО" GroupName="Preset"/>
            <TextBlock x:Name="txtLowDesc" Style="{StaticResource Muted}" Text="GTX 980, GTX 1060, RX 570. Быстрые шейдеры, меньше нагрузка." Margin="0,6,0,0"/>
            <TextBlock Style="{StaticResource Muted}" Text="GLSL_Windows_Low-end.zip (Tama47 v4.0.1)"/>
          </StackPanel>
        </Border>
        <Border Style="{StaticResource Card}" Margin="6,0,0,12">
          <StackPanel>
            <RadioButton x:Name="rbHigh" Style="{StaticResource PresetRadio}" Content="High-end GPU" Tag="ВЫБРАНО" AutomationProperties.HelpText="НЕ ВЫБРАНО" GroupName="Preset" IsChecked="True"/>
            <TextBlock x:Name="txtHighDesc" Style="{StaticResource Muted}" Text="GTX 1080, RTX 2070/3060, RX 590, Vega 56, 5700XT, 6600XT." Margin="0,6,0,0"/>
            <TextBlock Style="{StaticResource Muted}" Text="GLSL_Windows_High-end.zip (Tama47 v4.0.1)"/>
          </StackPanel>
        </Border>
      </UniformGrid>
      <TextBlock x:Name="txtShaderNote" Style="{StaticResource Muted}" Margin="0,0,0,12" Text="Порядок и приоритет шейдеров берутся из mpv.conf внутри архива — скрипт их не переписывает, только копирует файлы с перезаписью."/>

      <!-- Step 3: установка -->
      <TextBlock x:Name="txtStep3" Style="{StaticResource H2}" Text="Шаг 3 — Установка"/>
      <!-- Одно главное действие: слева — что именно будет сделано, справа — кнопка.
           Подпись, иконку и пояснение обновляет Update-InstallAction по результатам
           проверки, поэтому кнопка не обещает «всё», когда часть уже установлена. -->
      <Border Background="{StaticResource B_Card}" BorderBrush="{StaticResource B_Border}"
              BorderThickness="1" CornerRadius="10" Padding="14,10" Margin="0,0,0,10">
        <Grid>
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="Auto"/>
          </Grid.ColumnDefinitions>
          <Border Width="36" Height="36" CornerRadius="18" Background="#2460CDFF"
                  VerticalAlignment="Center" Margin="0,0,12,0">
            <TextBlock x:Name="icoInstallPlan" FontFamily="{StaticResource F_Icons}" FontSize="16"
                       Foreground="{StaticResource B_Accent}" Text="&#xE7B8;"
                       HorizontalAlignment="Center" VerticalAlignment="Center"/>
          </Border>
          <StackPanel Grid.Column="1" VerticalAlignment="Center" Margin="0,0,16,0">
            <TextBlock x:Name="txtInstallTitle" Text="Нужна установка" FontSize="14" FontWeight="SemiBold"/>
            <TextBlock x:Name="txtInstallHint" Style="{StaticResource Muted}" Margin="0,3,0,0"
                       Text="Устанавливаются только отсутствующие компоненты, пресет копируется заново."/>
          </StackPanel>
          <Button x:Name="btnInstall" Grid.Column="2" Style="{StaticResource PrimaryButton}"
                  Height="46" MinWidth="248" Padding="18,0" VerticalAlignment="Center"
                  ToolTip="Установить недостающие компоненты и развернуть выбранный пресет">
            <StackPanel Orientation="Horizontal">
              <TextBlock x:Name="icoInstall" FontFamily="{StaticResource F_Icons}" FontSize="15"
                         Text="&#xE896;" VerticalAlignment="Center" Margin="0,0,10,0"/>
              <TextBlock x:Name="txtInstallBtn" Text="Установить всё" VerticalAlignment="Center"/>
            </StackPanel>
          </Button>
        </Grid>
      </Border>
      <ProgressBar x:Name="progressBar" Style="{StaticResource FluentProgress}" Margin="0,0,0,6" Minimum="0" Maximum="100" Value="0"/>
      <Grid>
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <TextBlock x:Name="txtStatus" Style="{StaticResource Muted}" Text="Готов. Выберите пресет и нажмите кнопку установки." VerticalAlignment="Center"/>
        <Button x:Name="btnCancel" Grid.Column="1" Content="Отменить" Margin="12,0,0,0"
                Padding="12,4" MinHeight="28" Visibility="Collapsed" VerticalAlignment="Center"/>
      </Grid>
      <Expander x:Name="expLog" Style="{StaticResource LogExpander}" Header="Логи" IsExpanded="False">
        <RichTextBox x:Name="txtLog" Height="124" Style="{StaticResource LogConsole}">
          <FlowDocument PagePadding="0" LineHeight="18"/>
        </RichTextBox>
      </Expander>

      <!-- Quick Usage -->
      <Border Style="{StaticResource Card}" Margin="0,12,0,12" BorderBrush="#7AA2F7">
        <StackPanel>
          <TextBlock x:Name="txtQuickTitle" Text="Quick Usage — как пользоваться Anime4K" FontWeight="Bold" FontSize="15" Margin="0,0,0,6"/>
          <TextBlock x:Name="txtQuickSub" Style="{StaticResource Muted}" Text="Mode A включён автоматически (так задано в mpv.conf из шаблона). Вручную:"/>
          <TextBlock Margin="0,6,0,0" TextWrapping="Wrap"><Run Foreground="#60CDFF" FontWeight="Bold" Text="Ctrl+1"/> — <Run x:Name="runModeA" Text="Mode A (оптимально для 1080p)"/></TextBlock>
          <TextBlock TextWrapping="Wrap"><Run Foreground="#60CDFF" FontWeight="Bold" Text="Ctrl+2"/> — <Run x:Name="runModeB" Text="Mode B (оптимально для 720p)"/></TextBlock>
          <TextBlock TextWrapping="Wrap"><Run Foreground="#60CDFF" FontWeight="Bold" Text="Ctrl+3"/> — <Run x:Name="runModeC" Text="Mode C (оптимально для 480p)"/></TextBlock>
          <TextBlock TextWrapping="Wrap"><Run Foreground="#9ECE6A" FontWeight="Bold" Text="Ctrl+4/5/6"/> — <Run x:Name="runBoost" Text="усиленные (двойной проход: A+A / B+B / C+A)"/></TextBlock>
          <TextBlock TextWrapping="Wrap"><Run Foreground="#FF99A4" FontWeight="Bold" Text="Ctrl+0"/> — <Run x:Name="runModeOff" Text="сбросить шейдеры (выключить Anime4K)"/></TextBlock>
        </StackPanel>
      </Border>

      <!-- Footer: строки источников больше нет — вся информация в «О программе» -->
      <StackPanel Orientation="Horizontal" HorizontalAlignment="Left">
        <Button x:Name="btnAdvanced" Content="📖 Подробная инструкция" Background="#31364A" Foreground="White"/>
        <Button x:Name="btnOpenConfig" Content="📁 Открыть папку конфига"/>
        <Button x:Name="btnAbout" Content="ℹ О программе" Margin="0,0,0,0"/>
      </StackPanel>
    </StackPanel>
  </ScrollViewer>
</Window>
'@

# ------------------------------------------------- XAML: Advanced окно (RU) ---
$Script:AdvancedXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Подробная инструкция — Anime4K GLSL / MPV v4.x" Height="820" Width="960"
        MinHeight="620" MinWidth="760" WindowStartupLocation="CenterScreen"
        ResizeMode="CanMinimize"
        Background="Transparent" Foreground="#E6E6E6" FontFamily="Segoe UI Variable, Segoe UI" FontSize="13.5">
  <Window.Resources>
    <!--@SCROLLBAR@-->
  </Window.Resources>
  <Grid Margin="0">
    <FlowDocumentScrollViewer Background="Transparent" VerticalScrollBarVisibility="Auto" Padding="24">
      <FlowDocument Background="Transparent" Foreground="#E6E6E6" FontFamily="Segoe UI Variable, Segoe UI" FontSize="13.5" PagePadding="0">
        <Paragraph Margin="0,0,0,4">
          <Run FontSize="22" FontWeight="Bold" Text="Подробная инструкция "/>
          <Run FontSize="13" Foreground="#C7C7C7" Text="(GLSL / MPV, v4.x)"/>
        </Paragraph>
        <Paragraph Foreground="#C7C7C7" Margin="0,0,0,12">
          <Run Text="Порядок шейдеров и значения по умолчанию — как в mpv.conf из архива пресета. Ниже — что означают режимы и как собрать свой пайплайн."/>
        </Paragraph>

        <Paragraph Margin="0,12,0,4"><Run FontSize="16" FontWeight="Bold" Foreground="#60CDFF" Text="1. Режимы: A, B, C и вторичные"/></Paragraph>
        <Paragraph><Run Text="Маленькие CNN не могут одинаково хорошо чинить все типы деградаций, поэтому выбор режима — за вами. Проще всего прогнать A → B → C глазами: обычно правильный тот, что выглядит лучше. Режим A при неправильном использовании даёт самые заметные артефакты, B и C на низком разрешении различить сложнее. Для роста перцептуального качества используйте вторичный режим (вторая строка таблицы)."/></Paragraph>
        <Paragraph Foreground="#C7C7C7"><Run Text="Соответствие: A → A+A,  B → B+B,  C → C+A. Вторичные режимы — только при апскейле ×2 и выше (на экране 1080p режим A+A поверх 1080p-видео чаще перешарпит картинку)."/></Paragraph>

        <Table CellSpacing="0" BorderBrush="#333333" BorderThickness="1" Margin="0,8,0,8">
          <Table.Columns>
            <TableColumn Width="70"/><TableColumn Width="190"/><TableColumn Width="220"/><TableColumn Width="220"/>
          </Table.Columns>
          <TableRowGroup>
            <TableRow Background="#2D2D2D" FontWeight="Bold">
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run Text="Режим"/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run Text="Для чего"/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run Text="Плюсы"/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,1,1,1" Padding="8"><Paragraph><Run Text="Минусы при неверном выборе"/></Paragraph></TableCell>
            </TableRow>
            <TableRow>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run FontWeight="Bold" Foreground="#60CDFF" Text="A"/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run Text="Большинство 1080p, часть старых 720p/SD. Много блюра, ресемплинг, смазы компрессии."/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run Text="Высокое перцептуальное качество, чинит линии, убирает блюр/шум/компрессию."/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,0,1" Padding="8"><Paragraph><Run Text="Может усилить рингинг/бэндинг, сгладить текстуры сильным денойзом."/></Paragraph></TableCell>
            </TableRow>
            <TableRow Background="#232323">
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run FontWeight="Bold" Foreground="#60CDFF" Text="B"/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run Text="Часть 1080p, большинство 720p, 1080p→720p. Мало блюра, рингинг от даунскейла."/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run Text="Чинит линии, режет шум/блюр/рингинг/алиасинг."/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,0,1" Padding="8"><Paragraph><Run Text="Часть артефактов может остаться, линии — мягкими."/></Paragraph></TableCell>
            </TableRow>
            <TableRow>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run FontWeight="Bold" Foreground="#60CDFF" Text="C"/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run Text="1080p→480p, редко 1080p-мувики, чистые арты/обои/Pixiv."/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run Text="Самый высокий PSNR, денойз."/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,0,1" Padding="8"><Paragraph><Run Text="Низкое перцептуальное качество, может усилить рингинг."/></Paragraph></TableCell>
            </TableRow>
            <TableRow Background="#232323">
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,0" Padding="8"><Paragraph><Run FontWeight="Bold" Foreground="#FCE100" Text="A+A / B+B / C+A"/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,0" Padding="8"><Paragraph><Run Text="Те же случаи, что у первичного режима. Максимальное качество."/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,0" Padding="8"><Paragraph><Run Text="Почти все линии восстановлены (A+A — топ)."/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,0,0" Padding="8"><Paragraph><Run Text="Медленнее; A+A может дать сильный рингинг/бэндинг/алиасинг."/></Paragraph></TableCell>
            </TableRow>
          </TableRowGroup>
        </Table>

        <Paragraph Margin="0,12,0,4"><Run FontSize="16" FontWeight="Bold" Foreground="#60CDFF" Text="2. Горячие клавиши (из input.conf шаблона)"/></Paragraph>
        <Paragraph FontFamily="Cascadia Code, Consolas" Background="#101010" Padding="10" Foreground="#D6D6D6">
          <Run Text="CTRL+1  → Mode A (1080p)  |  CTRL+2  → Mode B (720p)  |  CTRL+3  → Mode C (480p)  |  CTRL+0  → выключить шейдеры"/>
        </Paragraph>

        <Paragraph Margin="0,12,0,4"><Run FontSize="16" FontWeight="Bold" Foreground="#60CDFF" Text="3. Из чего состоит пайплайн"/></Paragraph>
        <Paragraph><Run Text="Базовые цепочки (Clamp_Highlights и AutoDownscalePre опущены для краткости): A = Restore → Upscale → Upscale; B = Restore_Soft → Upscale → Upscale; C = Upscale_Denoise → Upscale; A+A = Restore → Upscale → Restore → Upscale; B+B = Restore_Soft → Upscale → Restore_Soft → Upscale; C+A = Upscale_Denoise → Restore → Upscale."/></Paragraph>
        <Paragraph><Run Text="Правила: каждый .glsl-файл можно использовать только один раз (дубли — копируйте и переименовывайте); порядок обработки = порядок в input.conf (кроме Clamp_Highlights — он замеряет статистику в точке вставки, а клампит в конце); вариант CNN S/M/L/VL/UL — каждая ступень ×2 ко времени (M 5мс → L ~10мс → VL ~20мс); не-CNN шейдеры быстрее, но слабее."/></Paragraph>

        <Table CellSpacing="0" BorderBrush="#333333" BorderThickness="1" Margin="0,8,0,8">
          <Table.Columns><TableColumn Width="190"/><TableColumn Width="510"/></Table.Columns>
          <TableRowGroup>
            <TableRow Background="#2D2D2D" FontWeight="Bold">
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run Text="Тип шейдера"/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,0,1" Padding="8"><Paragraph><Run Text="Эффект"/></Paragraph></TableCell>
            </TableRow>
            <TableRow><TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="6"><Paragraph><Run Text="Restore / Restore_Soft"/></Paragraph></TableCell><TableCell BorderBrush="#333333" BorderThickness="0,0,0,1" Padding="6"><Paragraph><Run Text="Главная фишка Anime4K. Чинит картинку ДО апскейла: компрессия, блюр, рингинг. Restore — против апскейл-артефактов и блюра, Soft — против даунскейла и алиасинга."/></Paragraph></TableCell></TableRow>
            <TableRow Background="#232323"><TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="6"><Paragraph><Run Text="Upscale / Upscale_Denoise"/></Paragraph></TableCell><TableCell BorderBrush="#333333" BorderThickness="0,0,0,1" Padding="6"><Paragraph><Run Text="Апскейл ×2. Denoise-версия чистит шум без потери скорости. Режим без Restore обязан начинаться с Upscale_Denoise/Denoise (компрессия почти всегда lossy)."/></Paragraph></TableCell></TableRow>
            <TableRow><TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="6"><Paragraph><Run Text="Clamp_Highlights"/></Paragraph></TableCell><TableCell BorderBrush="#333333" BorderThickness="0,0,0,1" Padding="6"><Paragraph><Run Text="Ставьте в начало: запоминает статистику и в конце режет выбросы — меньше рингинга. Снятие даёт чуть больше скорости."/></Paragraph></TableCell></TableRow>
            <TableRow Background="#232323"><TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="6"><Paragraph><Run Text="Darken / Thin / Denoise / Deblur"/></Paragraph></TableCell><TableCell BorderBrush="#333333" BorderThickness="0,0,0,1" Padding="6"><Paragraph><Run Text="Затемнение/утоньшение линий (на вкус), денойз, деблюр без овершута."/></Paragraph></TableCell></TableRow>
            <TableRow><TableCell BorderBrush="#333333" BorderThickness="0,0,1,0" Padding="6"><Paragraph><Run Text="AutoDownscalePre_x4 / _x2"/></Paragraph></TableCell><TableCell BorderBrush="#333333" BorderThickness="0,0,0,0" Padding="6"><Paragraph><Run Text="Уменьшают картинку между апскейлами под размер экрана — быстрее без потери качества. _x4 — между двумя Upscale, _x2 — после первого Upscale."/></Paragraph></TableCell></TableRow>
          </TableRowGroup>
        </Table>
        <Paragraph Foreground="#C7C7C7"><Run Text="Как читать составные режимы (пример C+A+B): 1) C(Upscale)→A(Restore→Upscale)→B(Restore_Soft→Upscale); 2) раз нет Restore в начале — C становится Upscale_Denoise; 3) итог: Upscale_Denoise → Restore → Upscale → Restore_Soft → Upscale. Все режимы добивают апскейл до ~×4 (480p→4K ≈ ×4.5)."/></Paragraph>

        <Paragraph Margin="0,12,0,4"><Run FontSize="16" FontWeight="Bold" Foreground="#60CDFF" Text="4. Best practices и производительность"/></Paragraph>
        <Paragraph><Run Text="• Clamp_Highlights в начале почти всегда полезен. • Restore после апскейла = лучше перцептуально, но медленнее и возможны артефакты. • Шейдер после ×2-апскейла стоит ×4 времени: если до апскейла 10мс — после будет ~40мс; лечится вариантом на 2 ступени ниже (L→S). • На высоких разрешениях артефакты S/M-вариантов почти не видны — так можно снизить шум/нагрев GPU."/></Paragraph>
        <Paragraph><Run Text="Ориентир — уложиться в кадр: 24fps → 41мс, 30fps → 33мс, 60fps → 16мс. Проверка: профайлер mpv — Shift+I, затем 2 (верхний ряд). Если есть дропы — спускайтесь по вариантам CNN."/></Paragraph>
        <Paragraph Foreground="#C7C7C7"><Run Text="Файлы лежат в активной папке mpv.net (по умолчанию %APPDATA%\mpv.net). Открыть её можно кнопкой в главном окне."/></Paragraph>
      </FlowDocument>
    </FlowDocumentScrollViewer>
  </Grid>
</Window>
'@

# ------------------------------------------------- XAML: Advanced окно (EN) ---
$Script:AdvancedXamlEn = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Advanced Usage Instructions — Anime4K GLSL / MPV v4.x" Height="820" Width="960"
        MinHeight="620" MinWidth="760" WindowStartupLocation="CenterScreen"
        ResizeMode="CanMinimize"
        Background="Transparent" Foreground="#E6E6E6" FontFamily="Segoe UI Variable, Segoe UI" FontSize="13.5">
  <Window.Resources>
    <!--@SCROLLBAR@-->
  </Window.Resources>
  <Grid Margin="0">
    <FlowDocumentScrollViewer Background="Transparent" VerticalScrollBarVisibility="Auto" Padding="24">
      <FlowDocument Background="Transparent" Foreground="#E6E6E6" FontFamily="Segoe UI Variable, Segoe UI" FontSize="13.5" PagePadding="0">
        <Paragraph Margin="0,0,0,4">
          <Run FontSize="22" FontWeight="Bold" Text="Advanced Usage Instructions "/>
          <Run FontSize="13" Foreground="#C7C7C7" Text="(GLSL / MPV, v4.x)"/>
        </Paragraph>
        <Paragraph Foreground="#C7C7C7" Margin="0,0,0,12">
          <Run Text="Shader order and defaults come from mpv.conf inside the preset archive. Below: what the modes mean and how to build your own pipeline."/>
        </Paragraph>

        <Paragraph Margin="0,12,0,4"><Run FontSize="16" FontWeight="Bold" Foreground="#60CDFF" Text="1. Modes: A, B, C and secondary modes"/></Paragraph>
        <Paragraph><Run Text="Small CNNs cannot fix every type of degradation, so the mode choice is yours. The easiest way is to eyeball A → B → C: usually the correct mode is the one that looks best. Mode A shows the most visible artifacts of the three when used incorrectly; B and C can be harder to tell apart on low-resolution anime. For higher perceptual quality, use the corresponding secondary mode (second row of the table)."/></Paragraph>
        <Paragraph Foreground="#C7C7C7"><Run Text="Mapping: A → A+A,  B → B+B,  C → C+A. Secondary modes only make sense at upscale ratios of x2 or higher (on a 1080p screen, A+A over 1080p video will most likely oversharpen the image)."/></Paragraph>

        <Table CellSpacing="0" BorderBrush="#333333" BorderThickness="1" Margin="0,8,0,8">
          <Table.Columns>
            <TableColumn Width="70"/><TableColumn Width="190"/><TableColumn Width="220"/><TableColumn Width="220"/>
          </Table.Columns>
          <TableRowGroup>
            <TableRow Background="#2D2D2D" FontWeight="Bold">
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run Text="Mode"/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run Text="Optimized for"/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run Text="Pros"/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,1,1,1" Padding="8"><Paragraph><Run Text="Cons if misused"/></Paragraph></TableCell>
            </TableRow>
            <TableRow>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run FontWeight="Bold" Foreground="#60CDFF" Text="A"/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run Text="Most 1080p, some old 720p/SD. Heavy blur, resampling artifacts, compression smearing."/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run Text="High perceptual quality, restores lines, removes blur/noise/compression."/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,0,1" Padding="8"><Paragraph><Run Text="May amplify ringing/banding, strong denoise may blur textures."/></Paragraph></TableCell>
            </TableRow>
            <TableRow Background="#232323">
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run FontWeight="Bold" Foreground="#60CDFF" Text="B"/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run Text="Some 1080p, most 720p, 1080p→720p. Little blur, downsampling ringing."/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run Text="Restores lines, cuts noise/blur/ringing/aliasing."/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,0,1" Padding="8"><Paragraph><Run Text="Some artifacts may remain, lines may stay soft."/></Paragraph></TableCell>
            </TableRow>
            <TableRow>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run FontWeight="Bold" Foreground="#60CDFF" Text="C"/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run Text="1080p→480p, rarely 1080p movies, clean art/wallpapers/Pixiv."/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run Text="Highest PSNR, denoise."/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,0,1" Padding="8"><Paragraph><Run Text="Low perceptual quality, may amplify ringing."/></Paragraph></TableCell>
            </TableRow>
            <TableRow Background="#232323">
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,0" Padding="8"><Paragraph><Run FontWeight="Bold" Foreground="#FCE100" Text="A+A / B+B / C+A"/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,0" Padding="8"><Paragraph><Run Text="Same cases as the primary mode. Maximum quality."/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,0" Padding="8"><Paragraph><Run Text="Almost all lines restored (A+A is the best)."/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,0,0" Padding="8"><Paragraph><Run Text="Slower; A+A may cause strong ringing/banding/aliasing."/></Paragraph></TableCell>
            </TableRow>
          </TableRowGroup>
        </Table>

        <Paragraph Margin="0,12,0,4"><Run FontSize="16" FontWeight="Bold" Foreground="#60CDFF" Text="2. Hotkeys (from the template input.conf)"/></Paragraph>
        <Paragraph FontFamily="Cascadia Code, Consolas" Background="#101010" Padding="10" Foreground="#D6D6D6">
          <Run Text="CTRL+1  → Mode A (1080p)  |  CTRL+2  → Mode B (720p)  |  CTRL+3  → Mode C (480p)  |  CTRL+0  → clear shaders"/>
        </Paragraph>

        <Paragraph Margin="0,12,0,4"><Run FontSize="16" FontWeight="Bold" Foreground="#60CDFF" Text="3. What the pipeline is made of"/></Paragraph>
        <Paragraph><Run Text="Base chains (Clamp_Highlights and AutoDownscalePre omitted for clarity): A = Restore → Upscale → Upscale; B = Restore_Soft → Upscale → Upscale; C = Upscale_Denoise → Upscale; A+A = Restore → Upscale → Restore → Upscale; B+B = Restore_Soft → Upscale → Restore_Soft → Upscale; C+A = Upscale_Denoise → Restore → Upscale."/></Paragraph>
        <Paragraph><Run Text="Rules: each .glsl file may be used only once (for duplicates, copy and rename); processing order = order in input.conf (except Clamp_Highlights — it measures stats at its position but clamps at the end); CNN variant S/M/L/VL/UL — each step is ~x2 time (M 5ms → L ~10ms → VL ~20ms); non-CNN shaders are faster but weaker."/></Paragraph>

        <Table CellSpacing="0" BorderBrush="#333333" BorderThickness="1" Margin="0,8,0,8">
          <Table.Columns><TableColumn Width="190"/><TableColumn Width="510"/></Table.Columns>
          <TableRowGroup>
            <TableRow Background="#2D2D2D" FontWeight="Bold">
              <TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="8"><Paragraph><Run Text="Shader type"/></Paragraph></TableCell>
              <TableCell BorderBrush="#333333" BorderThickness="0,0,0,1" Padding="8"><Paragraph><Run Text="Effect"/></Paragraph></TableCell>
            </TableRow>
            <TableRow><TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="6"><Paragraph><Run Text="Restore / Restore_Soft"/></Paragraph></TableCell><TableCell BorderBrush="#333333" BorderThickness="0,0,0,1" Padding="6"><Paragraph><Run Text="What makes Anime4K special. Fixes the image BEFORE upscaling: compression, blur, ringing. Restore targets upscale artifacts and blur, Soft targets downscale artifacts and aliasing."/></Paragraph></TableCell></TableRow>
            <TableRow Background="#232323"><TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="6"><Paragraph><Run Text="Upscale / Upscale_Denoise"/></Paragraph></TableCell><TableCell BorderBrush="#333333" BorderThickness="0,0,0,1" Padding="6"><Paragraph><Run Text="x2 upscale. The Denoise variant cleans noise at no speed cost. A mode without Restore must start with Upscale_Denoise/Denoise (compression is almost always lossy)."/></Paragraph></TableCell></TableRow>
            <TableRow><TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="6"><Paragraph><Run Text="Clamp_Highlights"/></Paragraph></TableCell><TableCell BorderBrush="#333333" BorderThickness="0,0,0,1" Padding="6"><Paragraph><Run Text="Put it first: it records stats and clamps overshoot at the end — less ringing. Removing it is slightly faster."/></Paragraph></TableCell></TableRow>
            <TableRow Background="#232323"><TableCell BorderBrush="#333333" BorderThickness="0,0,1,1" Padding="6"><Paragraph><Run Text="Darken / Thin / Denoise / Deblur"/></Paragraph></TableCell><TableCell BorderBrush="#333333" BorderThickness="0,0,0,1" Padding="6"><Paragraph><Run Text="Line darkening/thinning (to taste), denoise, overshoot-free deblur."/></Paragraph></TableCell></TableRow>
            <TableRow><TableCell BorderBrush="#333333" BorderThickness="0,0,1,0" Padding="6"><Paragraph><Run Text="AutoDownscalePre_x4 / _x2"/></Paragraph></TableCell><TableCell BorderBrush="#333333" BorderThickness="0,0,0,0" Padding="6"><Paragraph><Run Text="Downscale between upscales to screen size — faster with no visible quality loss. _x4 goes between two Upscales, _x2 goes after the first Upscale."/></Paragraph></TableCell></TableRow>
          </TableRowGroup>
        </Table>
        <Paragraph Foreground="#C7C7C7"><Run Text="How to read combined modes (example C+A+B): 1) C(Upscale)→A(Restore→Upscale)→B(Restore_Soft→Upscale); 2) no Restore at the start, so C becomes Upscale_Denoise; 3) result: Upscale_Denoise → Restore → Upscale → Restore_Soft → Upscale. All modes upscale to ~x4 total (480p→4K is ~x4.5)."/></Paragraph>

        <Paragraph Margin="0,12,0,4"><Run FontSize="16" FontWeight="Bold" Foreground="#60CDFF" Text="4. Best practices and performance"/></Paragraph>
        <Paragraph><Run Text="• Clamp_Highlights first is almost always worth it. • Restore after upscale = better perceptually, but slower and may add artifacts. • A shader after a x2 upscale costs x4 time: 10ms before upscale becomes ~40ms after; fix it with a variant two steps smaller (L→S). • At high resolutions S/M-variant artifacts are barely visible — use them to cut GPU noise/heat."/></Paragraph>
        <Paragraph><Run Text="Budget per frame: 24fps → 41ms, 30fps → 33ms, 60fps → 16ms. Check with the mpv profiler — Shift+I, then 2 (top row). If frames drop, step down the CNN variants."/></Paragraph>
        <Paragraph Foreground="#C7C7C7"><Run Text="Files live in the active mpv.net config folder (%APPDATA%\mpv.net by default). Open it with the button in the main window."/></Paragraph>
      </FlowDocument>
    </FlowDocumentScrollViewer>
  </Grid>
</Window>
'@

# ------------------------------------------------- XAML: О программе ---
$Script:AboutXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="О программе" SizeToContent="Height" Width="500"
        WindowStartupLocation="CenterOwner" ResizeMode="NoResize" ShowInTaskbar="False"
        Background="Transparent" Foreground="#E6E6E6" FontFamily="Segoe UI Variable, Segoe UI" FontSize="13.5">
  <Window.Resources>
    <!--@SCROLLBAR@-->
    <!-- Свои ресурсы: стили главного окна между окнами не наследуются -->
    <Style x:Key="SoftButton" TargetType="Button">
      <Setter Property="Background" Value="#A62D2D2D"/>
      <Setter Property="Foreground" Value="#FFFFFF"/>
      <Setter Property="BorderBrush" Value="#73454545"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="12,6"/>
      <Setter Property="Margin" Value="0,0,8,8"/>
      <Setter Property="MinHeight" Value="32"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" Background="{TemplateBinding Background}"
                    BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="{TemplateBinding BorderThickness}"
                    CornerRadius="4" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="b" Property="Background" Value="#C0323232"/>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Setter TargetName="b" Property="Background" Value="#E0262626"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="H2" TargetType="TextBlock">
      <Setter Property="FontSize" Value="15"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Foreground" Value="#FFFFFF"/>
      <Setter Property="Margin" Value="0,18,0,8"/>
    </Style>
    <Style x:Key="Muted" TargetType="TextBlock">
      <Setter Property="Foreground" Value="#C7C7C7"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="TextWrapping" Value="Wrap"/>
      <Setter Property="LineHeight" Value="17"/>
    </Style>
    <!-- Иконки соцсетей: векторные контуры брендов (без внешних шрифтов/картинок).
         FillRule=EvenOdd (по умолчанию) вырезает внутренние детали — треугольник
         play у YouTube, самолётик у Telegram, буквы VK. Dzen — 4 лепестка. -->
    <PathGeometry x:Key="Ic_YouTube" Figures="M23.498 6.186a3.016 3.016 0 0 0-2.122-2.136C19.505 3.545 12 3.545 12 3.545s-7.505 0-9.377.505A3.017 3.017 0 0 0 .502 6.186C0 8.07 0 12 0 12s0 3.93.502 5.814a3.016 3.016 0 0 0 2.122 2.136c1.871.505 9.376.505 9.376.505s7.505 0 9.377-.505a3.015 3.015 0 0 0 2.122-2.136C24 15.93 24 12 24 12s0-3.93-.502-5.814zM9.545 15.568V8.432L15.818 12l-6.273 3.568z"/>
    <PathGeometry x:Key="Ic_Telegram" Figures="M11.944 0A12 12 0 0 0 0 12a12 12 0 0 0 12 12 12 12 0 0 0 12-12A12 12 0 0 0 12 0a12 12 0 0 0-.056 0zm4.962 7.224c.1-.002.321.023.465.14a.506.506 0 0 1 .171.325c.016.093.036.306.02.472-.18 1.898-.962 6.502-1.36 8.627-.168.9-.499 1.201-.82 1.23-.696.065-1.225-.46-1.9-.902-1.056-.693-1.653-1.124-2.678-1.8-1.185-.78-.417-1.21.258-1.91.177-.184 3.247-2.977 3.307-3.23.007-.032.014-.15-.056-.212s-.174-.041-.249-.024c-.106.024-1.793 1.14-5.061 3.345-.48.33-.913.49-1.302.48-.428-.008-1.252-.241-1.865-.44-.752-.245-1.349-.374-1.297-.789.027-.216.325-.437.893-.663 3.498-1.524 5.83-2.529 6.998-3.014 3.332-1.386 4.025-1.627 4.476-1.635z"/>
    <PathGeometry x:Key="Ic_Vk" Figures="m9.489.004.729-.003h3.564l.73.003.914.01.433.007.418.011.403.014.388.016.374.021.36.025.345.03.333.033c1.74.196 2.933.616 3.833 1.516.9.9 1.32 2.092 1.516 3.833l.034.333.029.346.025.36.02.373.025.588.012.41.013.644.009.915.004.98-.001 3.313-.003.73-.01.914-.007.433-.011.418-.014.403-.016.388-.021.374-.025.36-.03.345-.033.333c-.196 1.74-.616 2.933-1.516 3.833-.9.9-2.092 1.32-3.833 1.516l-.333.034-.346.029-.36.025-.373.02-.588.025-.41.012-.644.013-.915.009-.98.004-3.313-.001-.73-.003-.914-.01-.433-.007-.418-.011-.403-.014-.388-.016-.374-.021-.36-.025-.345-.03-.333-.033c-1.74-.196-2.933-.616-3.833-1.516-.9-.9-1.32-2.092-1.516-3.833l-.034-.333-.029-.346-.025-.36-.02-.373-.025-.588-.012-.41-.013-.644-.009-.915-.004-.98.001-3.313.003-.73.01-.914.007-.433.011-.418.014-.403.016-.388.021-.374.025-.36.03-.345.033-.333c.196-1.74.616-2.933 1.516-3.833.9-.9 2.092-1.32 3.833-1.516l.333-.034.346-.029.36-.025.373-.02.588-.025.41-.012.644-.013.915-.009ZM6.79 7.3H4.05c.13 6.24 3.25 9.99 8.72 9.99h.31v-3.57c2.01.2 3.53 1.67 4.14 3.57h2.84c-.78-2.84-2.83-4.41-4.11-5.01 1.28-.74 3.08-2.54 3.51-4.98h-2.58c-.56 1.98-2.22 3.78-3.8 3.95V7.3H10.5v6.92c-1.6-.4-3.62-2.34-3.71-6.92Z"/>
    <PathGeometry x:Key="Ic_Dzen" Figures="M24.72 0c.12 9.73.79 15.2 4.44 18.84 3.65 3.65 9.12 4.31 18.85 4.44C47.63 10.59 37.41.37 24.72 0ZM18.85 18.84C22.5 15.2 23.16 9.73 23.28 0 10.59.37.37 10.59 0 23.28c9.73-.12 15.2-.79 18.85-4.44ZM0 24.72c.37 12.69 10.59 22.91 23.28 23.28-.12-9.73-.79-15.2-4.44-18.84-3.65-3.65-9.12-4.31-18.85-4.44ZM48 24.72c-9.73.12-15.2.79-18.85 4.44-3.65 3.65-4.31 9.12-4.44 18.84 12.69-.37 22.91-10.59 23.28-23.28Z"/>
    <!-- Сбербанк: галочка логотипа (рисуется поверх зелёного круга) -->
    <PathGeometry x:Key="Ic_Sber" Figures="M41.605469 9.546875C42.699219 10.976562 43.613281 12.542969 44.386719 14.203125L23.3125 29.925781L14.460938 24.300781L14.460938 17.570312L23.265625 23.148438Z"/>
  </Window.Resources>
  <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled" Padding="24">
    <StackPanel>
      <TextBlock Text="mpv.net + Anime4K" FontSize="24" FontWeight="Bold"/>
      <TextBlock x:Name="abtSubtitle" Foreground="#60CDFF" Margin="0,4,0,0" Text="Установщик • Лицензия GPL-3.0"/>
      <TextBlock x:Name="abtDesc" Style="{StaticResource Muted}" FontSize="13" Margin="0,12,0,0"/>

      <TextBlock x:Name="abtSocialTitle" Style="{StaticResource H2}" Text="Соцсети автора"/>
      <WrapPanel>
        <Button x:Name="btnYouTube" Style="{StaticResource SoftButton}" ToolTip="YouTube">
          <StackPanel Orientation="Horizontal">
            <Path Data="{StaticResource Ic_YouTube}" Fill="#FF0000" Width="16" Height="16"
                  Stretch="Uniform" VerticalAlignment="Center" Margin="0,0,7,0"/>
            <TextBlock Text="YouTube" VerticalAlignment="Center"/>
          </StackPanel>
        </Button>
        <Button x:Name="btnTelegram" Style="{StaticResource SoftButton}" ToolTip="Telegram">
          <StackPanel Orientation="Horizontal">
            <Path Data="{StaticResource Ic_Telegram}" Fill="#26A5E4" Width="16" Height="16"
                  Stretch="Uniform" VerticalAlignment="Center" Margin="0,0,7,0"/>
            <TextBlock Text="Telegram" VerticalAlignment="Center"/>
          </StackPanel>
        </Button>
        <Button x:Name="btnVk" Style="{StaticResource SoftButton}" ToolTip="VK">
          <StackPanel Orientation="Horizontal">
            <Path Data="{StaticResource Ic_Vk}" Fill="#0077FF" Width="16" Height="16"
                  Stretch="Uniform" VerticalAlignment="Center" Margin="0,0,7,0"/>
            <TextBlock Text="VK" VerticalAlignment="Center"/>
          </StackPanel>
        </Button>
        <Button x:Name="btnDzen" Style="{StaticResource SoftButton}" ToolTip="Dzen">
          <StackPanel Orientation="Horizontal">
            <Path Data="{StaticResource Ic_Dzen}" Fill="#FFFFFF" Width="16" Height="16"
                  Stretch="Uniform" VerticalAlignment="Center" Margin="0,0,7,0"/>
            <TextBlock Text="Dzen" VerticalAlignment="Center"/>
          </StackPanel>
        </Button>
      </WrapPanel>

      <TextBlock x:Name="abtDonateTitle" Style="{StaticResource H2}" Text="Поддержать автора"/>
      <!-- Донат: номер карты — в отдельном «поле» на всю ширину блока (по центру),
           кнопка копирования — той же высоты справа. Шапка — одна строка: слева
           логотип Сбера с подписью, справа «Спасибо…»/подтверждение копирования
           (два TextBlock в одной ячейке, переключаются Opacity — высота и ширина
           блока не меняются, пустых полос нет). -->
      <Border Background="#A62B2B2B" BorderBrush="#59333333" BorderThickness="1" CornerRadius="10" Padding="14">
        <Grid>
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="Auto"/>
          </Grid.ColumnDefinitions>
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
          </Grid.RowDefinitions>

          <StackPanel Grid.Row="0" Grid.Column="0" Orientation="Horizontal">
            <Grid Width="18" Height="18" VerticalAlignment="Center">
              <Ellipse Fill="#21A038"/>
              <Path Data="{StaticResource Ic_Sber}" Fill="#FFFFFF" Stretch="Uniform" Margin="3.5"/>
            </Grid>
            <TextBlock x:Name="abtCardHint" Style="{StaticResource Muted}" Margin="8,0,0,0"
                       VerticalAlignment="Center" Text="Перевод по номеру карты — SBER"/>
          </StackPanel>
          <TextBlock x:Name="abtThanks" Grid.Row="0" Grid.Column="1" Style="{StaticResource Muted}"
                     Margin="12,0,0,0" HorizontalAlignment="Right" VerticalAlignment="Center"
                     Text="Спасибо за поддержку!"/>
          <TextBlock x:Name="lblCopyState" Grid.Row="0" Grid.Column="1" Style="{StaticResource Muted}"
                     Foreground="#6CCB5F" Opacity="0" Margin="12,0,0,0"
                     HorizontalAlignment="Right" VerticalAlignment="Center"
                     Text="✓ Номер скопирован"/>

          <Border Grid.Row="1" Grid.Column="0" Background="#8C1B1B1B" BorderBrush="#33FFFFFF"
                  BorderThickness="1" CornerRadius="6" Padding="12,7" Margin="0,10,0,0">
            <TextBlock x:Name="txtCard" Text="2202 2050 1464 4675" FontFamily="Cascadia Code, Consolas"
                       FontSize="16" FontWeight="SemiBold" Foreground="#FFFFFF"
                       HorizontalAlignment="Center" VerticalAlignment="Center"/>
          </Border>
          <Button x:Name="btnCopyCard" Grid.Row="1" Grid.Column="1" Style="{StaticResource SoftButton}"
                  Margin="10,10,0,0" Padding="14,0" VerticalAlignment="Stretch" Content="📋 Скопировать"/>
        </Grid>
      </Border>
    </StackPanel>
  </ScrollViewer>
</Window>
'@

# ------------------------------------------------- Локализация ---
$Script:T = @{
  RU = @{
    WinTitle    = 'mpv.net + Anime4K — Установщик'
    Subtitle    = 'Системная установка • .NET 10 Desktop Runtime • GLSL-пресеты v4.0.1'
    Recheck     = '⟳ Проверить снова'
    RecheckDone = '✓ Обновлено'
    Step1       = 'Шаг 1 — Проверка компонентов'
    MpvTitle    = 'mpv.net (системно)'
    Checking    = 'Проверка…'
    Installed   = 'Установлен'
    MpvNotFound = 'Не найден — будет установлен системно (Program Files).'
    MpvSub      = 'Установщик: *-setup-x64.exe, ключи /VERYSILENT /ALLUSERS'
    DotNotFound = 'Не найден — будет установлен 10.0.13.'
    Step2       = 'Шаг 2 — Пресет Anime4K (активная папка конфигурации mpv.net)'
    Selected    = 'ВЫБРАНО'
    NotSelected = 'НЕ ВЫБРАНО'
    LowDesc     = 'GTX 980, GTX 1060, RX 570. Быстрые шейдеры, меньше нагрузка.'
    HighDesc    = 'GTX 1080, RTX 2070/3060, RX 590, Vega 56, 5700XT, 6600XT.'
    ShaderNote  = 'Порядок и приоритет шейдеров берутся из mpv.conf внутри архива — скрипт их не переписывает, только копирует файлы с перезаписью.'
    PstNone     = 'Anime4K-шейдеры не установлены — будет развёрнут выбранный пресет.'
    PstLow      = 'Уже установлен пресет Low-end GPU.'
    PstHigh     = 'Уже установлен пресет High-end GPU.'
    PstUnknown  = 'Пресет изменён или установлен не полностью.'
    PstLog      = 'Состояние шейдеров до установки: {0}'
    Step3       = 'Шаг 3 — Установка'
    PlanTitleInstall = 'Нужна установка'
    PlanTitleReady   = 'Всё уже установлено'
    PlanTitleSwitch  = 'Выбран другой пресет'
    PlanTitleUnknown = 'Пресет не распознан'
    PlanMissing      = 'Будет установлено: {0}.'
    PlanDeploy       = 'Пресет {0} будет развёрнут в mpv.net.'
    PlanSwitch       = 'Сейчас установлен {1}; будет развёрнут {0}.'
    PlanUnknown      = 'Текущий пресет не распознан; будет развёрнут пресет {0}.'
    PlanUpdate       = 'Пресет {0} уже установлен — файлы будут перезаписаны свежей копией.'
    BtnInstallAll    = 'Установить всё'
    BtnInstallMissing = 'Установить недостающее'
    BtnDeploy        = 'Развернуть пресет'
    BtnUpdate        = 'Обновить пресет'
    BtnInstalling    = 'Установка…'
    InstallTip       = 'Установить недостающие компоненты и развернуть выбранный пресет'
    Ready       = 'Готов. Выберите пресет и нажмите кнопку установки.'
    LogHeader   = 'Логи'
    QuickTitle  = 'Quick Usage — как пользоваться Anime4K'
    QuickSub    = 'Mode A включён автоматически (так задано в mpv.conf из шаблона). Вручную:'
    ModeA       = 'Mode A (оптимально для 1080p)'
    ModeB       = 'Mode B (оптимально для 720p)'
    ModeC       = 'Mode C (оптимально для 480p)'
    ModeOff     = 'сбросить шейдеры (выключить Anime4K)'
    ModeBoost   = 'усиленные (двойной проход: A+A / B+B / C+A)'
    AdvBtn      = '📖 Подробная инструкция'
    OpenCfg     = '📁 Открыть папку конфига'
    AboutBtn    = 'ℹ О программе'
    AboutTitle  = 'О программе'
    AboutSubtitle = 'Установщик • Лицензия GPL-3.0'
    AboutDesc   = 'Однофайловый установщик на чистом PowerShell: ставит mpv.net системно, проверяет и при необходимости добавляет .NET Desktop Runtime, а затем разворачивает GLSL-пресет Anime4K v4.0.1 в конфиг mpv.net. Тёмный WPF-интерфейс с Mica, поддержкой RU/EN и живым прогрессом.'
    AboutSocial = 'Соцсети автора'
    AboutDonate = 'Поддержать автора'
    AboutCardHint = 'Перевод по номеру карты — SBER'
    AboutCopy   = '📋 Скопировать'
    AboutCopied = '✓ Номер скопирован'
    AboutThanks = 'Спасибо за поддержку!'
    AdminTitle  = 'Нужны права администратора'
    AdminMsg    = "Для установки недостающих системных компонентов нужны права администратора. Пресет будет установлен для текущего пользователя.`n`nПродолжить с запросом UAC?"
    AdminStatus = 'Установка системных компонентов не была запущена.'
    AdminLog    = 'Нет прав администратора — установка остановлена.'
    AdminCanceled = 'Запрос прав администратора был отменён. Системные компоненты не устанавливались.'
    AdminInstalling = 'Установка системных компонентов с правами администратора…'
    AdminFailed = 'Системная установка завершилась с кодом {0}. Подробности: Anime4K-SystemInstall.log в %TEMP% учётной записи администратора.'
    NoSelfPath  = 'Не удалось определить путь к файлу скрипта. Запустите установщик как файл: powershell -ExecutionPolicy Bypass -STA -File .\Install-Anime4K.ps1'
    StDetect    = 'Определение последней версии mpv.net…'
    StInstMpv   = 'Установка mpv.net системно (тихо)…'
    MpvPostInstallMissing = 'mpv.net не найден после системной установки.'
    MpvRunning  = 'mpv.net сейчас запущен. Закройте mpv.net и повторите установку пресета.'
    StDlNet     = 'Скачивание .NET Desktop Runtime 10.0.13…'
    StInstNet   = 'Установка .NET Runtime (тихо)…'
    NetPostInstallMissing = '.NET Desktop Runtime x64 не найден после установки.'
    StPreset    = 'Установка пресета Anime4K ({0})…'
    StDone      = 'Готово. Пресет {0} в {1}. Ctrl+1/2/3 — режимы, Ctrl+4/5/6 — усиленные, Ctrl+0 — выкл.'
    DlProgress  = 'Скачивание…'
    DoneTitle   = 'Anime4K установлен'
    DoneHead    = 'Готово!'
    DoneMsg     = "mpv.net и .NET Desktop Runtime готовы.`nПресет Anime4K ({0}) установлен в папку:"
    DoneHint    = "Порядок шейдеров — из mpv.conf архива.`nCtrl+1/2/3 — режимы A/B/C, Ctrl+4/5/6 — усиленные, Ctrl+0 — выключить."
    DlgOk       = 'Хорошо'
    BtnYes      = 'Да'
    BtnNo       = 'Нет'
    CopyTip     = 'Скопировать путь в буфер обмена'
    CopiedTip   = 'Скопировано'
    ErrTitle    = 'Ошибка'
    ErrLogLabel = 'Подробности сохранены в файле:'
    ErrStatus   = 'Ошибка: {0}'
    ErrMsg      = "Ошибка установки:`n{0}"
    StartLog    = '--- Старт установки ---'
    DoneLog     = '--- Установка завершена успешно ---'
    MpvHas      = 'mpv.net уже установлен: {0} @ {1}'
    NetHas      = '.NET уже установлен: {0}'
    OpenLog     = 'Открыт установщик (WPF).'
    S1          = '[1/3] mpv.net…'
    S2          = '[2/3] .NET 10.0.13…'
    S3          = '[3/3] Anime4K пресет {0}…'
    Sdone       = 'Готово: {0}'
    SneedAdmin  = 'Silent-режим с системной установкой требует запуска от администратора.'
    # --- Локализованные ошибки и служебные сообщения ---
    TadEmpty        = 'TargetAppData пуст, а %APPDATA% недоступен.'
    TadQuotes       = 'Недопустимый TargetAppData: кавычки запрещены.'
    TadControl      = 'Недопустимый TargetAppData: управляющие символы запрещены.'
    TadExtended     = 'Недопустимый TargetAppData: extended-length пути запрещены.'
    TadUnc          = 'Недопустимый TargetAppData: UNC-пути запрещены.'
    TadRelative     = 'Недопустимый TargetAppData: путь должен быть абсолютным.'
    TadLocalDrive   = 'Недопустимый TargetAppData: разрешены только локальные диски.'
    TadNoAppData    = 'APPDATA недоступен — проверить TargetAppData невозможно.'
    TadOtherUser    = 'Недопустимый TargetAppData: разрешён только %APPDATA% текущего пользователя.'
    ErrDownloadTimeout = 'Превышен таймаут загрузки.'
    ErrNeed64Bit    = 'Установщик требует 64-битную Windows.'
    LogMpvNoAsset   = 'В последнем релизе mpv.net нет подходящего x64-установщика с SHA-256; используется закреплённый релиз.'
    LogMpvApiFallback = 'GitHub API недоступен, используется закреплённый релиз: {0}'
    LogDownloading  = 'Скачивание: {0} -> {1}'
    ErrIncompleteDownload = 'Неполная загрузка: получено {0} из {1} байт.'
    ErrEmptyDownload = 'Скачан пустой файл.'
    LogDownloaded   = 'Скачано: {0}'
    LogDownloadRetry = 'Ошибка скачивания (попытка {0} из {1}): {2}'
    ErrProcessTimeout = 'Процесс превысил таймаут {0} с: {1}'
    ErrInstallBusy  = 'Истекло время ожидания другой запущенной установки.'
    ErrHashMismatch = 'Не совпал {0} скачанного файла: {1}'
    LogHashVerified = 'Проверено {0}: {1}'
    ErrSignatureInvalid = 'Недействительная Authenticode-подпись у файла {0}: {1}'
    ErrSignerMissing = 'У файла {0} отсутствует сертификат подписи.'
    ErrSignerUnexpected = 'Неожиданный издатель у файла {0}: {1} (ожидался: {2})'
    LogSignatureVerified = 'Проверена подпись исполняемого файла: {0}'
    LogMpvInstall   = 'Системная установка mpv.net: {0} /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /ALLUSERS'
    LogMpvSetupCode = 'Код возврата установщика mpv.net: {0}'
    ErrMpvSetupCode = 'Установщик mpv.net вернул код {0}'
    LogDotnetInstall = 'Установка .NET Runtime: {0} /install /quiet /norestart'
    LogDotnetCode   = 'Код возврата установщика .NET Runtime: {0}'
    ErrDotnetCode   = 'Установщик .NET Runtime вернул код {0}'
    ErrZipSlip      = 'Небезопасный путь внутри ZIP-архива: {0}'
    LogExtracting   = 'Распаковка {0} -> {1}'
    ErrPresetOneConf = 'В архиве пресета должен быть ровно один mpv.conf.'
    ErrPresetIncomplete = 'В архиве нет полного пресета Anime4K {0}.'
    LogPresetCopying = 'Копирование проверенного пресета в {0}'
    LogPresetInstalled = 'Пресет {0} установлен в {1}'
    ErrDestReparse  = 'Папка назначения не должна быть ссылкой: {0}'
    ErrTargetNotFile = 'Вместо обычного файла найден каталог или ссылка: {0}'
    LogRestoreFailed = 'Не удалось восстановить {0}: {1}'
    ErrRollbackFailed = 'Не удалось полностью откатить установку: {0}. Резервные файлы: {1}'
    LogCleanupFailed = 'Не удалось очистить временную папку {0}'
    RestartSta      = 'Перезапуск в STA-режиме для WPF…'
    BtnCancel       = 'Отменить'
    CancelRequested = 'Отмена запрошена — прерву после текущего шага…'
    CanceledStatus  = 'Установка отменена.'
    LogInstallCanceled = '--- Установка отменена ---'
    LogRebootRequired = 'Установка .NET вернула 3010: требуется перезагрузка. Продолжаю установку пресета.'
    RebootHint      = 'Для .NET Desktop Runtime может потребоваться перезагрузка Windows.'
    ErrRollbackFailedNoBackup = 'Не удалось полностью откатить установку: {0}.'
  }
  EN = @{
    WinTitle    = 'mpv.net + Anime4K — Installer'
    Subtitle    = 'System-wide install • .NET 10 Desktop Runtime • GLSL presets v4.0.1'
    Recheck     = '⟳ Check again'
    RecheckDone = '✓ Updated'
    Step1       = 'Step 1 — Check components'
    MpvTitle    = 'mpv.net (system-wide)'
    Checking    = 'Checking…'
    Installed   = 'Installed'
    MpvNotFound = 'Not found — will be installed system-wide (Program Files).'
    MpvSub      = 'Installer: *-setup-x64.exe, flags /VERYSILENT /ALLUSERS'
    DotNotFound = 'Not found — 10.0.13 will be installed.'
    Step2       = 'Step 2 — Anime4K preset (active mpv.net config folder)'
    Selected    = 'SELECTED'
    NotSelected = 'NOT SELECTED'
    LowDesc     = 'GTX 980, GTX 1060, RX 570. Fast shaders, lower GPU load.'
    HighDesc    = 'GTX 1080, RTX 2070/3060, RX 590, Vega 56, 5700XT, 6600XT.'
    ShaderNote  = 'Shader order and priority come from mpv.conf inside the archive — the script does not rewrite them, it only copies files with overwrite.'
    PstNone     = 'Anime4K shaders are not installed — the selected preset will be deployed.'
    PstLow      = 'Already installed: Low-end GPU preset.'
    PstHigh     = 'Already installed: High-end GPU preset.'
    PstUnknown  = 'The preset is modified or incomplete.'
    PstLog      = 'Shader state before install: {0}'
    Step3       = 'Step 3 — Install'
    PlanTitleInstall = 'Installation required'
    PlanTitleReady   = 'Everything is already installed'
    PlanTitleSwitch  = 'A different preset is selected'
    PlanTitleUnknown = 'Unrecognized preset'
    PlanMissing      = 'Will be installed: {0}.'
    PlanDeploy       = 'Preset {0} will be deployed to mpv.net.'
    PlanSwitch       = 'Currently installed: {1}; will be deployed: {0}.'
    PlanUnknown      = 'The current preset is unrecognized; preset {0} will be deployed.'
    PlanUpdate       = 'Preset {0} is already installed — files will be overwritten with a fresh copy.'
    BtnInstallAll    = 'Install all'
    BtnInstallMissing = 'Install missing'
    BtnDeploy        = 'Deploy preset'
    BtnUpdate        = 'Update preset'
    BtnInstalling    = 'Installing…'
    InstallTip       = 'Install missing components and deploy the selected preset'
    Ready       = 'Ready. Select a preset and click the install button.'
    LogHeader   = 'Log'
    QuickTitle  = 'Quick Usage — how to use Anime4K'
    QuickSub    = 'Mode A is enabled automatically (as set in the template mpv.conf). Manually:'
    ModeA       = 'Mode A (best for 1080p)'
    ModeB       = 'Mode B (best for 720p)'
    ModeC       = 'Mode C (best for 480p)'
    ModeOff     = 'clear shaders (disable Anime4K)'
    ModeBoost   = 'boost (double-pass: A+A / B+B / C+A)'
    AdvBtn      = '📖 Detailed guide'
    OpenCfg     = '📁 Open config folder'
    AboutBtn    = 'ℹ About'
    AboutTitle  = 'About'
    AboutSubtitle = 'Installer • GPL-3.0 license'
    AboutDesc   = 'Single-file pure-PowerShell installer: installs mpv.net system-wide, checks and installs the .NET Desktop Runtime when needed, then deploys the Anime4K v4.0.1 GLSL preset into the mpv.net config. Dark WPF UI with Mica, RU/EN support and live progress.'
    AboutSocial = 'Follow the author'
    AboutDonate = 'Support the author'
    AboutCardHint = 'Bank transfer by card number — SBER'
    AboutCopy   = '📋 Copy'
    AboutCopied = '✓ Number copied'
    AboutThanks = 'Thank you for your support!'
    AdminTitle  = 'Administrator rights required'
    AdminMsg    = "Installing missing system components requires administrator rights. The preset will be installed for the current user.`n`nContinue with UAC?"
    AdminStatus = 'System component installation did not start.'
    AdminLog    = 'No administrator rights — install aborted.'
    AdminCanceled = 'Administrator elevation request was canceled. System components were not installed.'
    AdminInstalling = 'Installing system components as administrator…'
    AdminFailed = 'System installation exited with code {0}. See Anime4K-SystemInstall.log in %TEMP% for the administrator account.'
    NoSelfPath  = 'Could not determine the script file path. Run the installer as a file: powershell -ExecutionPolicy Bypass -STA -File .\Install-Anime4K.ps1'
    StDetect    = 'Resolving latest mpv.net version…'
    StInstMpv   = 'Installing mpv.net system-wide (silent)…'
    MpvPostInstallMissing = 'mpv.net was not found after system installation.'
    MpvRunning  = 'mpv.net is currently running. Close mpv.net and try installing the preset again.'
    StDlNet     = 'Downloading .NET Desktop Runtime 10.0.13…'
    StInstNet   = 'Installing .NET Runtime (silent)…'
    NetPostInstallMissing = '.NET Desktop Runtime x64 was not found after installation.'
    StPreset    = 'Installing Anime4K preset ({0})…'
    StDone      = 'Done. Preset {0} in {1}. Ctrl+1/2/3 — modes, Ctrl+4/5/6 — boost, Ctrl+0 — off.'
    DlProgress  = 'Downloading…'
    DoneTitle   = 'Anime4K installed'
    DoneHead    = 'Done!'
    DoneMsg     = "mpv.net and .NET Desktop Runtime are ready.`nAnime4K preset ({0}) was installed in:"
    DoneHint    = "Shader order — from the archive mpv.conf.`nCtrl+1/2/3 — modes A/B/C, Ctrl+4/5/6 — boost, Ctrl+0 — off."
    DlgOk       = 'OK'
    BtnYes      = 'Yes'
    BtnNo       = 'No'
    CopyTip     = 'Copy path to clipboard'
    CopiedTip   = 'Copied'
    ErrTitle    = 'Error'
    ErrLogLabel = 'Details are saved to:'
    ErrStatus   = 'Error: {0}'
    ErrMsg      = "Install failed:`n{0}"
    StartLog    = '--- Install started ---'
    DoneLog     = '--- Install finished successfully ---'
    MpvHas      = 'mpv.net already installed: {0} @ {1}'
    NetHas      = '.NET already installed: {0}'
    OpenLog     = 'Installer window opened (WPF).'
    S1          = '[1/3] mpv.net…'
    S2          = '[2/3] .NET 10.0.13…'
    S3          = '[3/3] Anime4K preset {0}…'
    Sdone       = 'Done: {0}'
    SneedAdmin  = 'Silent mode with system-wide install requires running as administrator.'
    # --- Localized errors and service messages ---
    TadEmpty        = 'TargetAppData is empty and %APPDATA% is unavailable.'
    TadQuotes       = 'Invalid TargetAppData: quotes are not allowed.'
    TadControl      = 'Invalid TargetAppData: control characters are not allowed.'
    TadExtended     = 'Invalid TargetAppData: extended-length paths are not allowed.'
    TadUnc          = 'Invalid TargetAppData: UNC paths are not allowed.'
    TadRelative     = 'Invalid TargetAppData: path must be absolute.'
    TadLocalDrive   = 'Invalid TargetAppData: only local drive paths are allowed.'
    TadNoAppData    = 'APPDATA is unavailable; cannot validate TargetAppData.'
    TadOtherUser    = 'Invalid TargetAppData: only the current user APPDATA path is allowed.'
    ErrDownloadTimeout = 'Download timed out.'
    ErrNeed64Bit    = 'The installer requires 64-bit Windows.'
    LogMpvNoAsset   = 'The latest mpv.net release has no suitable x64 setup with SHA-256; using the pinned release.'
    LogMpvApiFallback = 'GitHub API is unavailable; using the pinned release: {0}'
    LogDownloading  = 'Downloading: {0} -> {1}'
    ErrIncompleteDownload = 'Incomplete download: received {0} of {1} bytes.'
    ErrEmptyDownload = 'The downloaded file is empty.'
    LogDownloaded   = 'Downloaded: {0}'
    LogDownloadRetry = 'Download failed (attempt {0} of {1}): {2}'
    ErrProcessTimeout = 'Process timed out after {0}s: {1}'
    ErrInstallBusy  = 'Timed out waiting for another running installation.'
    ErrHashMismatch = '{0} mismatch for the downloaded file: {1}'
    LogHashVerified = 'Verified {0}: {1}'
    ErrSignatureInvalid = 'Invalid Authenticode signature for {0}: {1}'
    ErrSignerMissing = 'Missing signer certificate for {0}.'
    ErrSignerUnexpected = 'Unexpected signer for {0}: {1} (expected: {2})'
    LogSignatureVerified = 'Verified executable signature: {0}'
    LogMpvInstall   = 'Installing mpv.net system-wide: {0} /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /ALLUSERS'
    LogMpvSetupCode = 'mpv.net setup exit code: {0}'
    ErrMpvSetupCode = 'mpv.net installer returned code {0}'
    LogDotnetInstall = 'Installing .NET Runtime: {0} /install /quiet /norestart'
    LogDotnetCode   = '.NET Runtime installer exit code: {0}'
    ErrDotnetCode   = '.NET Runtime installer returned code {0}'
    ErrZipSlip      = 'Unsafe path inside the ZIP archive: {0}'
    LogExtracting   = 'Extracting {0} -> {1}'
    ErrPresetOneConf = 'The preset archive must contain exactly one mpv.conf.'
    ErrPresetIncomplete = 'The archive does not contain the full Anime4K {0} preset.'
    LogPresetCopying = 'Copying the verified preset to {0}'
    LogPresetInstalled = 'Preset {0} installed to {1}'
    ErrDestReparse  = 'The destination folder must not be a link: {0}'
    ErrTargetNotFile = 'A directory or link was found instead of a regular file: {0}'
    LogRestoreFailed = 'Failed to restore {0}: {1}'
    ErrRollbackFailed = 'Could not fully roll back the installation: {0}. Backup files: {1}'
    LogCleanupFailed = 'Failed to clean up the temporary folder {0}'
    RestartSta      = 'Restarting in STA mode for WPF…'
    BtnCancel       = 'Cancel'
    CancelRequested = 'Cancellation requested — it will stop after the current step…'
    CanceledStatus  = 'Installation canceled.'
    LogInstallCanceled = '--- Installation canceled ---'
    LogRebootRequired = '.NET installation returned 3010: a reboot is required. Continuing with the preset installation.'
    RebootHint      = 'Windows may need to be restarted for the .NET Desktop Runtime.'
    ErrRollbackFailedNoBackup = 'Could not fully roll back the installation: {0}.'
  }
}

function T {
  param([Parameter(Mandatory)][string]$Key)
  $Script:T[$Script:Lang][$Key]
}

# Валидация TargetAppData после таблицы T, чтобы ошибки были локализованы.
if (-not $Elevated) {
  $Script:TargetAppData = Resolve-SafeTargetAppData -Path $TargetAppData
}

function Set-Language {
  param([ValidateSet('RU','EN')][string]$Lang)
  $Script:Lang = $Lang
  $w = $Script:Window
  $w.Title = T WinTitle
  $w.FindName('txtSubtitle').Text    = T Subtitle
  $w.FindName('btnRecheck').Content  = T Recheck
  $w.FindName('btnCancel').Content   = T BtnCancel
  # Если в этот момент активен тост «✓ Обновлено», останавливаем его — иначе таймер
  # вернёт старую подпись на прежнем языке и затрёт свежий перевод кнопки.
  if ($Script:RecheckTimer) { try { $Script:RecheckTimer.Stop() } catch {} }
  # Язык в сегментном переключателе: активный сегмент + акцентная подложка
  # langInd под ним. Сдвиг анимируем (шаг 44 = ширина сегмента LangSegment).
  $w.FindName('btnLangRu').IsChecked = ($Lang -eq 'RU')
  $w.FindName('btnLangEn').IsChecked = ($Lang -eq 'EN')
  $ind = $w.FindName('langInd')
  if ($ind) {
    $to = 0.0
    if ($Lang -eq 'EN') { $to = 44.0 }
    $anim = New-Object System.Windows.Media.Animation.DoubleAnimation
    $anim.To = $to
    $anim.Duration = (New-Object System.Windows.Duration -ArgumentList ([TimeSpan]::FromMilliseconds(180)))
    $ease = New-Object System.Windows.Media.Animation.CubicEase
    $ease.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut
    $anim.EasingFunction = $ease
    $w.FindName('langInd').RenderTransform.BeginAnimation(
      [System.Windows.Media.TranslateTransform]::XProperty, $anim)
  }
  $w.FindName('txtStep1').Text       = T Step1
  $w.FindName('txtMpvTitle').Text    = T MpvTitle
  $w.FindName('txtMpvSub').Text      = T MpvSub
  $w.FindName('txtStep2').Text       = T Step2
  # Текст бейджа активного пресета живёт в Tag радиокнопок (он же подставляется
  # в шаблон через TemplateBinding), поэтому при смене языка обновляем и его.
  $w.FindName('rbLow').Tag           = T Selected
  $w.FindName('rbHigh').Tag          = T Selected
  [Windows.Automation.AutomationProperties]::SetHelpText($w.FindName('rbLow'),  (T NotSelected))
  [Windows.Automation.AutomationProperties]::SetHelpText($w.FindName('rbHigh'), (T NotSelected))
  $w.FindName('txtLowDesc').Text     = T LowDesc
  $w.FindName('txtHighDesc').Text    = T HighDesc
  $w.FindName('txtShaderNote').Text  = T ShaderNote
  $w.FindName('txtStep3').Text       = T Step3
  # Подпись главной кнопки не фиксированная: её вместе с пояснением обновляет
  # Update-InstallAction (вызывается из Update-StatusUI ниже) по текущему состоянию.
  $w.FindName('expLog').Header       = T LogHeader
  $w.FindName('txtQuickTitle').Text  = T QuickTitle
  $w.FindName('txtQuickSub').Text    = T QuickSub
  $w.FindName('runModeA').Text       = T ModeA
  $w.FindName('runModeB').Text       = T ModeB
  $w.FindName('runModeC').Text       = T ModeC
  $w.FindName('runModeOff').Text     = T ModeOff
  $w.FindName('runBoost').Text       = T ModeBoost
  $w.FindName('btnAdvanced').Content   = T AdvBtn
  $w.FindName('btnOpenConfig').Content = T OpenCfg
  $w.FindName('btnAbout').Content      = T AboutBtn
  # «Готов…» переводим на новый язык, но результат последней операции
  # (успех/ошибка/ход установки в статусной строке) не затираем
  $readyTexts = @($Script:T['RU']['Ready'], $Script:T['EN']['Ready'])
  $status = $Script:LblStatus
  if ($null -ne $status -and ([string]::IsNullOrEmpty($status.Text) -or $status.Text -in $readyTexts)) {
    $status.Text = T Ready
  }
  Update-StatusUI
}

# ------------------------------------------------- UI helpers ---
# ------------------------------------------------- Иконка приложения ---
# Иконка проекта (favicon.ico из RustAnime4K) зашита в скрипт в base64, чтобы
# установщик остался однофайловым. Кадры 16/24/32/48/64 сжаты в PNG: заголовку
# нужен 16 px, панели задач и Alt+Tab — 24/32/48/64 при масштабе DPI 100–200 %.
# Кадры отдаём как есть (не один большой PNG): Window.Icon получает всю иконку,
# и Windows сама берёт кадр под нужный размер HICON — поэтому в заголовке иконка
# резкая, а не размытая масштабированием.
$Script:AppIconBase64 = @'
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
TkSuQmCC
'@

function Get-AppIcon {
  if ($Script:AppIcon) { return $Script:AppIcon }
  try {
    # Переносы строк в base64 стоят только для читаемости — вырезаем их
    $bytes = [Convert]::FromBase64String(($Script:AppIconBase64 -split '\s+' -join ''))
    $ms = New-Object System.IO.MemoryStream ($bytes, $false)
    $dec = New-Object System.Windows.Media.Imaging.IconBitmapDecoder($ms,
      [System.Windows.Media.Imaging.BitmapCreateOptions]::PreservePixelFormat,
      [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad)
    # Любой кадр подходит: Windows всё равно выберет из иконки нужный размер
    $Script:AppIcon = $dec.Frames[$dec.Frames.Count - 1]
  } catch {
    # Иконка — украшение: если декодер недоступен, окно просто останется с иконкой хоста
    $Script:AppIcon = $null
  }
  return $Script:AppIcon
}

function New-WpfWindow {
  param([string]$Xaml)
  Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase | Out-Null
  # Ресурсы между окнами не наследуются, а копировать стиль скроллбара в каждый
  # XAML — лишнее дублирование: в маркер подставляем общий фрагмент один раз.
  $Xaml = $Xaml.Replace('<!--@SCROLLBAR@-->', $Script:ScrollBarXaml)
  $xml = [xml]$Xaml
  $reader = New-Object Xml.XmlNodeReader $xml
  $win = [Windows.Markup.XamlReader]::Load($reader)
  # Одна и та же иконка всем окнам: заголовок, панель задач, Alt+Tab
  $icon = Get-AppIcon
  if ($icon) { $win.Icon = $icon }
  return $win
}

# Окна фиксированные (ResizeMode=CanMinimize) — размер и разворот пользователю
# недоступны, остаются только «Свернуть» и «Закрыть». Поэтому размер подгоняем
# сами при старте: иначе на 1366x768 нижний край с кнопками уедет за пределы
# экрана и до него не будет доступа. Содержимое окон лежит в ScrollViewer, так
# что уменьшение безопасно — появляется прокрутка.
# MinWidth/MinHeight в XAML — нижняя граница этой подгонки.
function Resize-WindowToWorkArea {
  param($Window)
  $wa = [Windows.SystemParameters]::WorkArea
  if ($Window.Width -gt ($wa.Width - 8)) {
    $Window.Width = [Math]::Max($Window.MinWidth, $wa.Width - 8)
  }
  if ($Window.Height -gt ($wa.Height - 8)) {
    $Window.Height = [Math]::Max($Window.MinHeight, $wa.Height - 8)
  }
}

# ------------------------------------------------- Стилизованный диалог (замена MessageBox) ---
# Вместо системного [Windows.MessageBox] (который на тёмном UI выглядит инородно)
# показываем обычное WPF-окно в палитре приложения: Mica/тёмный заголовок,
# карточка с alpha-фоном, accent-кнопки и иконка по типу сообщения.
# Kind = Info|Success|Warning|Error задаёт глиф и цвет; Path рисует «чип» с путём
# (моноширинно) и кнопкой копирования; Hint — приглушённый текст под чипом.
# Возвращает 'Primary' (основная кнопка) или 'Secondary' (вторая/закрытие).
function Show-StyledDialog {
  param(
    [Parameter(Mandatory)][string]$Title,
    [Parameter(Mandatory)][string]$Heading,
    [Parameter(Mandatory)][string]$PrimaryText,
    [string]$Message = '',
    [ValidateSet('Info','Success','Warning','Error')][string]$Kind = 'Info',
    [string]$Path = '',
    [string]$PathLabel = '',
    [string]$Hint = '',
    [string]$SecondaryText = ''
  )
  # Глиф — Segoe MDL2 Assets (как иконки в главном окне); Fg/Bg — цвет значка и круга
  $k = @{
    Info    = @{ G = [char]0xE946; Fg = '#60CDFF'; Bg = '#2660CDFF' }
    Success = @{ G = [char]0xE73E; Fg = '#6CCB5F'; Bg = '#266CCB5F' }
    Warning = @{ G = [char]0xE7BA; Fg = '#FCE100'; Bg = '#26FCE100' }
    Error   = @{ G = [char]0xE783; Fg = '#FF99A4'; Bg = '#26FF99A4' }
  }[$Kind]

  # __FG__/__BG__ подставляем строкой: Color->Brush через StaticResource в XAML падает
  $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="" Width="540" SizeToContent="Height"
        WindowStartupLocation="CenterOwner" ResizeMode="NoResize" ShowInTaskbar="False"
        Background="Transparent" Foreground="#E6E6E6" FontFamily="Segoe UI Variable, Segoe UI"
        FontSize="14" SnapsToDevicePixels="True" UseLayoutRounding="True">
  <Window.Resources>
    <!--@SCROLLBAR@-->
    <SolidColorBrush x:Key="B_Card" Color="#A62B2B2B"/>
    <SolidColorBrush x:Key="B_CardHover" Color="#C0323232"/>
    <SolidColorBrush x:Key="B_Subtle" Color="#A62D2D2D"/>
    <SolidColorBrush x:Key="B_Pressed" Color="#E0262626"/>
    <SolidColorBrush x:Key="B_Border" Color="#59333333"/>
    <SolidColorBrush x:Key="B_BorderStrong" Color="#73454545"/>
    <SolidColorBrush x:Key="B_Accent" Color="#60CDFF"/>
    <SolidColorBrush x:Key="B_AccentHover" Color="#70D3FF"/>
    <SolidColorBrush x:Key="B_AccentPressed" Color="#40B0E0"/>
    <SolidColorBrush x:Key="B_OnAccent" Color="#000000"/>
    <SolidColorBrush x:Key="B_TextPrimary" Color="#FFFFFF"/>
    <SolidColorBrush x:Key="B_TextSec" Color="#C7C7C7"/>
    <Style x:Key="FocusRing">
      <Setter Property="Control.Template">
        <Setter.Value>
          <ControlTemplate>
            <Rectangle Margin="-3" RadiusX="5" RadiusY="5" StrokeThickness="2"
                       Stroke="{StaticResource B_Accent}" SnapsToDevicePixels="True"/>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <ControlTemplate x:Key="TplButton" TargetType="Button">
      <Border x:Name="b" Background="{TemplateBinding Background}"
              BorderBrush="{TemplateBinding BorderBrush}"
              BorderThickness="{TemplateBinding BorderThickness}"
              CornerRadius="4" Padding="{TemplateBinding Padding}">
        <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
      </Border>
      <ControlTemplate.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter TargetName="b" Property="Background" Value="{StaticResource B_CardHover}"/>
        </Trigger>
        <Trigger Property="IsPressed" Value="True">
          <Setter TargetName="b" Property="Background" Value="{StaticResource B_Pressed}"/>
        </Trigger>
        <Trigger Property="IsEnabled" Value="False">
          <Setter TargetName="b" Property="Opacity" Value="0.45"/>
        </Trigger>
      </ControlTemplate.Triggers>
    </ControlTemplate>
    <ControlTemplate x:Key="TplPrimary" TargetType="Button">
      <Border x:Name="b" Background="{TemplateBinding Background}"
              CornerRadius="8" Padding="{TemplateBinding Padding}">
        <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
      </Border>
      <ControlTemplate.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter TargetName="b" Property="Background" Value="{StaticResource B_AccentHover}"/>
        </Trigger>
        <Trigger Property="IsPressed" Value="True">
          <Setter TargetName="b" Property="Background" Value="{StaticResource B_AccentPressed}"/>
        </Trigger>
        <Trigger Property="IsEnabled" Value="False">
          <Setter TargetName="b" Property="Opacity" Value="0.45"/>
        </Trigger>
      </ControlTemplate.Triggers>
    </ControlTemplate>
    <Style TargetType="Button">
      <Setter Property="MinHeight" Value="34"/>
      <Setter Property="Padding" Value="14,7"/>
      <Setter Property="Background" Value="{StaticResource B_Subtle}"/>
      <Setter Property="Foreground" Value="{StaticResource B_TextPrimary}"/>
      <Setter Property="BorderBrush" Value="{StaticResource B_BorderStrong}"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{StaticResource FocusRing}"/>
      <Setter Property="Template" Value="{StaticResource TplButton}"/>
    </Style>
    <Style x:Key="PrimaryButton" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Template" Value="{StaticResource TplPrimary}"/>
      <Setter Property="Background" Value="{StaticResource B_Accent}"/>
      <Setter Property="Foreground" Value="{StaticResource B_OnAccent}"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="BorderThickness" Value="0"/>
    </Style>
  </Window.Resources>
  <Border Background="{StaticResource B_Card}" BorderBrush="{StaticResource B_Border}"
          BorderThickness="1" CornerRadius="10" Margin="12" Padding="22">
    <StackPanel>
      <Grid>
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>
        <Border Width="42" Height="42" CornerRadius="21" Background="__BG__" VerticalAlignment="Top">
          <TextBlock x:Name="dlgIcon" FontFamily="Segoe MDL2 Assets" FontSize="19"
                     Foreground="__FG__" HorizontalAlignment="Center" VerticalAlignment="Center"/>
        </Border>
        <TextBlock x:Name="dlgHeading" Grid.Column="1" Margin="14,0,0,0" VerticalAlignment="Center"
                   FontSize="18" FontWeight="SemiBold" Foreground="{StaticResource B_TextPrimary}"
                   TextWrapping="Wrap"/>
      </Grid>
      <ScrollViewer x:Name="dlgMsgScroll" MaxHeight="320" Margin="0,16,0,0" Padding="0"
                    VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled"
                    Focusable="False">
        <TextBlock x:Name="dlgMessage" TextWrapping="Wrap" Foreground="{StaticResource B_TextSec}"
                   FontSize="13.5" LineHeight="20"/>
      </ScrollViewer>
      <StackPanel x:Name="dlgPathPanel" Margin="0,16,0,0" Visibility="Collapsed">
        <TextBlock x:Name="dlgPathLabel" Foreground="{StaticResource B_TextSec}" FontSize="12.5"
                   Margin="0,0,0,7" TextWrapping="Wrap"/>
        <Border Background="#8C1B1B1B" BorderBrush="#33FFFFFF" BorderThickness="1"
                CornerRadius="6" Padding="12,7">
          <Grid>
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="*"/>
              <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>
            <TextBlock x:Name="dlgPath" FontFamily="Cascadia Code, Consolas" FontSize="12.5"
                       Foreground="{StaticResource B_TextPrimary}" TextWrapping="Wrap"
                       VerticalAlignment="Center"/>
            <Button x:Name="dlgCopy" Grid.Column="1" Margin="10,0,0,0" Padding="10,5" MinHeight="28"
                    MinWidth="0" VerticalAlignment="Center" Content="&#x1F4CB;"/>
          </Grid>
        </Border>
      </StackPanel>
      <TextBlock x:Name="dlgHint" Margin="0,14,0,0" Visibility="Collapsed" TextWrapping="Wrap"
                 Foreground="{StaticResource B_TextSec}" FontSize="12.5" LineHeight="19"/>
      <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,22,0,0">
        <Button x:Name="dlgSecondary" Visibility="Collapsed" Margin="0" MinWidth="112"/>
        <Button x:Name="dlgPrimary" Style="{StaticResource PrimaryButton}" Margin="8,0,0,0" MinWidth="124"/>
      </StackPanel>
    </StackPanel>
  </Border>
</Window>
'@

  $xaml = $xaml.Replace('__FG__', $k.Fg).Replace('__BG__', $k.Bg)
  $w = New-WpfWindow $xaml
  try { $w.Owner = $Script:Window } catch {}
  $w.Title = $Title
  $w.FindName('dlgIcon').Text    = [string]$k.G
  $w.FindName('dlgHeading').Text = $Heading

  if ([string]::IsNullOrWhiteSpace($Message)) {
    $w.FindName('dlgMsgScroll').Visibility = 'Collapsed'
  } else {
    $w.FindName('dlgMessage').Text = $Message
  }

  if ($Path) {
    $w.FindName('dlgPathPanel').Visibility = 'Visible'
    $w.FindName('dlgPath').Text = $Path
    if ($PathLabel) { $w.FindName('dlgPathLabel').Text = $PathLabel }
    else { $w.FindName('dlgPathLabel').Visibility = 'Collapsed' }
    $w.FindName('dlgCopy').ToolTip = T CopyTip
  }

  if ($Hint) {
    $w.FindName('dlgHint').Visibility = 'Visible'
    $w.FindName('dlgHint').Text = $Hint
  }

  $prim = $w.FindName('dlgPrimary')
  $prim.Content = $PrimaryText
  $prim.IsDefault = $true
  $sec = $w.FindName('dlgSecondary')
  if ($SecondaryText) {
    $sec.Content = $SecondaryText
    $sec.Visibility = 'Visible'
    $sec.IsCancel = $true
  }

  # Как и в остальных окнах: обработчики работают через $Script: (GetNewClosure здесь
  # не годится — он исполняет код в отдельном модуле, где не видны функции скрипта).
  $Script:DlgWindow = $w
  $Script:DlgResult = $null
  $Script:DlgPath   = $Path
  $prim.Add_Click({ $Script:DlgResult = 'Primary';   $Script:DlgWindow.DialogResult = $true })
  $sec.Add_Click({  $Script:DlgResult = 'Secondary'; $Script:DlgWindow.DialogResult = $false })

  if ($Path) {
    $w.FindName('dlgCopy').Add_Click({
      try {
        Set-Clipboard -Value $Script:DlgPath
        $c = $Script:DlgWindow.FindName('dlgCopy')
        $c.Content = '✓'
        $c.ToolTip = T CopiedTip
        if ($Script:DlgCopyTimer) { try { $Script:DlgCopyTimer.Stop() } catch {} }
        $t = New-Object System.Windows.Threading.DispatcherTimer
        $t.Interval = [TimeSpan]::FromSeconds(1.6)
        $t.Add_Tick({
          $Script:DlgCopyTimer.Stop()
          $c2 = $Script:DlgWindow.FindName('dlgCopy')
          if ($c2) { $c2.Content = [char]::ConvertFromUtf32(0x1F4CB); $c2.ToolTip = T CopyTip }
        })
        $Script:DlgCopyTimer = $t
        $t.Start()
      } catch {}
    })
  }

  # Esc закрывает; если второй кнопки нет — это то же, что основное действие
  $w.Add_KeyDown({
    if ($args[1].Key -eq [Windows.Input.Key]::Escape) { $Script:DlgWindow.Close() }
  })
  $w.Add_SourceInitialized({ [void](Enable-FluentChrome $Script:DlgWindow) })
  try {
    $w.ShowDialog() | Out-Null
  } finally {
    if ($Script:DlgCopyTimer) {
      $Script:DlgCopyTimer.Stop()
      $Script:DlgCopyTimer = $null
    }
    $Script:DlgWindow = $null
  }

  $r = $Script:DlgResult
  if (-not $r) { if ($SecondaryText) { return 'Secondary' } else { return 'Primary' } }
  return $r
}

# ------------------------------------------------- Fluent chrome (dark titlebar + Mica) ---
# Guard: повторный Add-Type в той же сессии падает, поэтому -as [type] проверка.
# Загружаем лениво: в -Silent WPF и DWM вообще не нужны.
function Initialize-DwmApi {
  try {
    if (-not ('Win.DwmApi' -as [type])) {
      Add-Type -Namespace Win -Name DwmApi -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(System.IntPtr hwnd, int attr, ref int val, int size);
[System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)] public struct MARGINS { public int left; public int right; public int top; public int bottom; }
[System.Runtime.InteropServices.DllImport("dwmapi.dll")] public static extern int DwmExtendFrameIntoClientArea(System.IntPtr hwnd, ref MARGINS margins);
'@
    }
  } catch {}
}

function Get-WindowsBuild {
  # Реестр не врёт о номере сборки, в отличие от Environment.OSVersion (нужен манифест).
  # Кэшируем: вызывается из Test-MicaUsable и Enable-FluentChrome для каждого окна.
  if ($null -ne $Script:WindowsBuild) { return $Script:WindowsBuild }
  $b = 0
  try {
    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
    if ($cv -and $cv.PSObject.Properties['CurrentBuildNumber']) {
      [void][int]::TryParse([string]$cv.CurrentBuildNumber, [ref]$b)
    }
  } catch {}
  if ($b -le 0) {
    try { $b = [Environment]::OSVersion.Version.Build } catch { $b = 0 }
  }
  $Script:WindowsBuild = $b
  return $b
}

function Test-MicaUsable {
  # Mica рисует DWM: нужны Windows 11, включённые эффекты прозрачности, локальная сессия
  if ($null -ne $Script:MicaUsable) { return $Script:MicaUsable }
  $ok = $true
  if ((Get-WindowsBuild) -lt 22000) { $ok = $false }
  if ($ok) {
    try {
      $tp = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -ErrorAction SilentlyContinue
      if ($tp -and $tp.PSObject.Properties['EnableTransparency'] -and [int]$tp.EnableTransparency -eq 0) { $ok = $false }
    } catch {}
  }
  if ($ok -and $env:SESSIONNAME -like 'RDP*') { $ok = $false }
  $Script:MicaUsable = $ok
  return $ok
}

# DWMWA_USE_IMMERSIVE_DARK_MODE (20) — тёмный заголовок.
# DWMWA_SYSTEMBACKDROP_TYPE (38): 2 = Mica (MAINWINDOW), 3 = Acrylic (TRANSIENTWINDOW); сборка 22621+.
# DWMWA_MICA_EFFECT (1029): legacy-путь для 22000 (21H2), где атрибута 38 ещё нет.
function Enable-FluentChrome {
  param($win)
  Initialize-DwmApi
  $solid = $null
  try {
    $h = (New-Object System.Windows.Interop.WindowInteropHelper -ArgumentList $win).Handle
    if ($h -eq [IntPtr]::Zero) { return $false } # ещё нет HWND — вызовет SourceInitialized

    $dark = 1; [void][Win.DwmApi]::DwmSetWindowAttribute($h, 20, [ref]$dark, 4)

    $backdrop = -1
    if (Test-MicaUsable) {
      if ((Get-WindowsBuild) -ge 22621) {
        $mica = 2
        if ([Win.DwmApi]::DwmSetWindowAttribute($h, 38, [ref]$mica, 4) -eq 0) { $backdrop = 2 }
        else {
          $acrylic = 3 # Acrylic — если Mica недоступна (VM), но backdrop-атрибут поддерживается
          if ([Win.DwmApi]::DwmSetWindowAttribute($h, 38, [ref]$acrylic, 4) -eq 0) { $backdrop = 3 }
        }
      }
      if ($backdrop -lt 0) {
        $on = 1
        if ([Win.DwmApi]::DwmSetWindowAttribute($h, 1029, [ref]$on, 4) -eq 0) { $backdrop = 1 } # 21H2
      }
    }

    if ($backdrop -gt 0) {
      # Для обычных Win32/WPF-окон материал проявляется только в области "glass-frame":
      # без расширения DWM заливает клиент сплошным fallback-цветом, а Mica виден лишь
      # в заголовке. MARGINS=-1 растягивает область на весь клиент (проверено на 26H2).
      $m = New-Object 'Win.DwmApi+MARGINS'
      $m.left = -1; $m.right = -1; $m.top = -1; $m.bottom = -1
      [void][Win.DwmApi]::DwmExtendFrameIntoClientArea($h, [ref]$m)
      # Ключ к Mica в WPF: HwndTarget должен очищать поверхность в прозрачность,
      # иначе сплошная заливка WPF полностью закроет текстуру DWM.
      # AllowsTransparency при этом остаётся False (слоёные окна Mica не получают).
      $src = [Windows.Interop.HwndSource]::FromHwnd($h)
      if ($src -and $src.CompositionTarget) {
        $src.CompositionTarget.BackgroundColor = [Windows.Media.Colors]::Transparent
      }
      $win.Background = [Windows.Media.Brushes]::Transparent
      return $true
    }

    # Windows 10 / выключены эффекты прозрачности / атрибут не принят — сплошной фон
    if (-not $solid) {
      try { $solid = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#202020')) } catch {}
    }
    if ($solid) { $win.Background = $solid }
    return $false
  } catch {
    if (-not $solid) {
      try { $solid = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#202020')) } catch {}
    }
    if ($solid) { try { $win.Background = $solid } catch {} }
    return $false
  }
}

# Обратная связь по кнопке «Проверить снова»: на 2 секунды подменяем подпись на
# «✓ Обновлено» и возвращаем исходную — иначе клик выглядит так, будто ничего не произошло.
function Show-RecheckFeedback {
  $btn = $Script:Window.FindName('btnRecheck')
  if (-not $btn) { return }
  $Script:RecheckText = T Recheck
  $btn.Content = T RecheckDone
  if (-not $Script:RecheckTimer) {
    $t = New-Object System.Windows.Threading.DispatcherTimer
    $t.Interval = [TimeSpan]::FromSeconds(2)
    $t.Add_Tick({
      $Script:RecheckTimer.Stop()
      $b = $Script:Window.FindName('btnRecheck')
      if ($b) { $b.Content = $Script:RecheckText }
    })
    $Script:RecheckTimer = $t
  }
  $Script:RecheckTimer.Stop()
  $Script:RecheckTimer.Start()
}

# План установки у главной кнопки: вместо безликого «Установить / Обновить всё»
# показываем реальное действие — доустановить недостающее, развернуть другой
# пресет или просто обновить уже установленный. Так кнопка не врёт, когда часть
# компонентов уже стоит, и пользователь понимает последствия клика до него.
function Update-InstallAction {
  if (-not $Script:TxtInstallBtn -or -not $Script:RbLow -or -not $Script:RbHigh) { return }
  $Script:BtnInstall.ToolTip = T InstallTip
  if ($Script:InstallRunning) { $Script:TxtInstallBtn.Text = T BtnInstalling; return }

  $mpvOk = [bool](Get-MpvNetStatus).Installed
  $dnOk  = [bool](Get-DotnetStatus).Installed
  $pst   = Get-AnimePresetStatus
  $which = if ($Script:RbLow -and $Script:RbLow.IsChecked) { 'Low' } else { 'High' }
  $name  = [string]$Script:RbHigh.Content
  if ($which -eq 'Low') { $name = [string]$Script:RbLow.Content }
  $curName = ''
  if ($pst.State -eq 'Low') { $curName = [string]$Script:RbLow.Content }
  elseif ($pst.State -eq 'High') { $curName = [string]$Script:RbHigh.Content }

  $missing = @()
  if (-not $mpvOk) { $missing += 'mpv.net' }
  if (-not $dnOk) { $missing += '.NET 10' }

  if ($missing.Count -gt 0) {
    $Script:TxtInstallTitle.Text = T PlanTitleInstall
    $hint = (T PlanMissing) -f ($missing -join ', ')
    if ($pst.State -ne $which) { $hint += ' ' + ((T PlanDeploy) -f $name) }
    $Script:TxtInstallHint.Text = $hint
    # «Установить всё» — только когда не стоит вообще ничего и пресет тоже чужой
    $btnText = T BtnInstallMissing
    if ($missing.Count -eq 2 -and $pst.State -ne $which) { $btnText = T BtnInstallAll }
    $Script:TxtInstallBtn.Text = $btnText
    $Script:IcoInstall.Text = [string][char]0xE896
    return
  }

  if ($pst.State -eq $which) {
    $Script:TxtInstallTitle.Text = T PlanTitleReady
    $Script:TxtInstallHint.Text  = (T PlanUpdate) -f $name
    $Script:TxtInstallBtn.Text   = T BtnUpdate
    $Script:IcoInstall.Text      = [string][char]0xE895
    return
  }

  $Script:TxtInstallTitle.Text = T PlanTitleInstall
  $hint = (T PlanDeploy) -f $name
  if ($pst.State -eq 'Unknown') {
    $Script:TxtInstallTitle.Text = T PlanTitleUnknown
    $hint = (T PlanUnknown) -f $name
  } elseif ($pst.State -eq 'Low' -or $pst.State -eq 'High') {
    $Script:TxtInstallTitle.Text = T PlanTitleSwitch
    $hint = (T PlanSwitch) -f $name, $curName
  }
  $Script:TxtInstallHint.Text = $hint
  $Script:TxtInstallBtn.Text = T BtnDeploy
  $Script:IcoInstall.Text    = [string][char]0xE896
}

function Update-StatusUI {
  param([switch]$Notify, [switch]$Force)
  $mpv = Get-MpvNetStatus -Force:$Force
  $dn = Get-DotnetStatus -Force:$Force
  # Кисти кэшируются в Get-LogBrush; раньше на каждый вызов создавались заново
  $ok = Get-LogBrush 'B_Success' '#6CCB5F'
  $bad = Get-LogBrush 'B_LogError' '#FF99A4'
  $warn = Get-LogBrush 'B_LogWarn' '#FCE100'
  if ($mpv.Installed) {
    $Script:LblMpv.Text = $(T Installed) + $(if ($mpv.Version) { " • v$($mpv.Version)" }) + $(if ($mpv.Exe) { "`n$($mpv.Exe)" })
    $Script:DotMpv.Fill = $ok
  } else {
    $Script:LblMpv.Text = T MpvNotFound
    $Script:DotMpv.Fill = $bad
  }
  if ($dn.Installed) {
    $Script:LblDot.Text = "$(T Installed) • $($dn.Detail)"
    $Script:DotNet.Fill = $ok
  } else {
    $Script:LblDot.Text = T DotNotFound
    $Script:DotNet.Fill = $bad
  }
  # Шаг 2: какой пресет шейдеров уже установлен (Low/High/не распознан/нет)
  $pst = Get-AnimePresetStatus -Force:$Force
  $Script:LblPreset.Text = Get-PresetStateText $pst
  $Script:DotPreset.Fill = switch ($pst.State) {
    'Low'     { $ok }
    'High'    { $ok }
    'Unknown' { $warn }
    default   { $bad }
  }
  Update-InstallAction
  if ($Notify) { Show-RecheckFeedback }
}

function Show-AdvancedWindow {
  $x = if ($Script:Lang -eq 'EN') { $Script:AdvancedXamlEn } else { $Script:AdvancedXaml }
  $w = New-WpfWindow $x
  # Окно фиксированное (NoResize) — ужимаем под рабочую область до показа
  Resize-WindowToWorkArea $w
  try { $w.Owner = $Script:Window } catch {}
  # Как у главного окна: обработчик обращается к переменной скрипта. GetNewClosure()
  # использовать нельзя — он исполняет код в отдельном модуле, где не видны функции
  # скрипта (падало с CommandNotFoundException на Enable-FluentChrome).
  $Script:GuideWindow = $w
  $w.Add_SourceInitialized({ [void](Enable-FluentChrome $Script:GuideWindow) })
  $w.ShowDialog() | Out-Null
}

function Show-AboutWindow {
  $w = New-WpfWindow $Script:AboutXaml
  try { $w.Owner = $Script:Window } catch {}
  # Тексты — из локализации, ссылки и донат — из README (хранятся в $Script:Cfg)
  $w.Title = T AboutTitle
  $w.FindName('abtSubtitle').Text    = T AboutSubtitle
  $w.FindName('abtDesc').Text        = T AboutDesc
  $w.FindName('abtSocialTitle').Text = T AboutSocial
  $w.FindName('abtDonateTitle').Text = T AboutDonate
  $w.FindName('abtCardHint').Text    = T AboutCardHint
  $w.FindName('abtThanks').Text      = T AboutThanks
  $w.FindName('lblCopyState').Text   = T AboutCopied
  $w.FindName('btnCopyCard').Content = T AboutCopy
  $w.FindName('txtCard').Text        = $Script:Cfg.DonateSber
  $w.FindName('btnYouTube').Add_Click({  Start-Process $Script:Cfg.SocialYouTube })
  $w.FindName('btnTelegram').Add_Click({ Start-Process $Script:Cfg.SocialTelegram })
  $w.FindName('btnVk').Add_Click({       Start-Process $Script:Cfg.SocialVk })
  $w.FindName('btnDzen').Add_Click({     Start-Process $Script:Cfg.SocialDzen })
  $w.FindName('btnCopyCard').Add_Click({
    # В буфер кладём номер без пробелов — его удобно вставить в банковское приложение
    try {
      Set-Clipboard -Value ($Script:Cfg.DonateSber -replace '\D', '')
      # Подтверждение показываем в шапке блока поверх «Спасибо…» (Opacity, не Visibility:
      # место под строку уже занято, поэтому ничего не прыгает и не появляется пустота).
      $Script:AboutWindow.FindName('abtThanks').Opacity    = 0
      $Script:AboutWindow.FindName('lblCopyState').Opacity = 1
      $Script:AboutCopyTimer.Stop()
      $Script:AboutCopyTimer.Start()
    } catch {}
  })
  # Через 3 секунды шапка возвращается к «Спасибо за поддержку!»
  if ($Script:AboutCopyTimer) { try { $Script:AboutCopyTimer.Stop() } catch {} }
  $toast = New-Object System.Windows.Threading.DispatcherTimer
  $toast.Interval = [TimeSpan]::FromSeconds(3)
  $toast.Add_Tick({
    $Script:AboutCopyTimer.Stop()
    $Script:AboutWindow.FindName('abtThanks').Opacity    = 1
    $Script:AboutWindow.FindName('lblCopyState').Opacity = 0
  })
  $Script:AboutCopyTimer = $toast
  # Как у остальных окон: обработчик через переменную скрипта (GetNewClosure не работает
  # с функциями скрипта), Mica/тёмный заголовок — после появления HWND
  $Script:AboutWindow = $w
  $w.Add_SourceInitialized({ [void](Enable-FluentChrome $Script:AboutWindow) })
  $w.ShowDialog() | Out-Null
}

# ------------------------------------------------- Системные компоненты ---
function Install-SystemComponents {
  param([switch]$MpvNet, [switch]$Dotnet)
  Assert-64BitWindows
  if (-not (Test-IsAdmin)) { throw (T SneedAdmin) }

  $mutex = Enter-InstallMutex 'Global\Anime4K-SystemComponents' -TimeoutSec 7200
  $work = $null
  try {
    Assert-NotCanceled
    if ($MpvNet -and -not (Get-MpvNetStatus -SystemOnly).Installed) {
      if ($Silent) { Write-Host (T S1) }
      $work = New-TempDir
      $latest = Get-LatestMpvSetupUrl
      Write-Log ("mpv.net release: {0} / {1}" -f $latest.Tag, $latest.Name)
      $setup = Join-Path $work $latest.Name
      Invoke-DownloadFile -Url $latest.Url -Dest $setup -Bar $Script:Bar -StatusLabel $Script:LblStatus -BarMin 10 -BarMax 40
      Assert-FileHash -Path $setup -Expected $latest.Sha256
      Assert-TrustedExecutable -Path $setup -Publisher @('Frank Skare', 'stax76', 'Open Source Developer, Frank Skare')
      if ($Script:LblStatus) { $Script:LblStatus.Text = T StInstMpv }
      if ($Script:Bar) { $Script:Bar.IsIndeterminate = $true }
      Assert-NotCanceled
      Install-MpvNetSetup -SetupExe $setup
      Assert-NotCanceled
      if (-not (Get-MpvNetStatus -SystemOnly).Installed) { throw (T MpvPostInstallMissing) }
    }
    if ($Dotnet -and -not (Get-DotnetStatus -SystemOnly).Installed) {
      if ($Silent) { Write-Host (T S2) }
      if (-not $work) { $work = New-TempDir }
      if ($Script:LblStatus) { $Script:LblStatus.Text = T StDlNet }
      $installer = Join-Path $work ([IO.Path]::GetFileName($Script:Cfg.DotnetUrl))
      Invoke-DownloadFile -Url $Script:Cfg.DotnetUrl -Dest $installer -Bar $Script:Bar -StatusLabel $Script:LblStatus -BarMin 60 -BarMax 70
      Assert-FileHash -Path $installer -Expected $Script:Cfg.DotnetSha512 -Algorithm SHA512
      Assert-TrustedExecutable -Path $installer -Publisher 'Microsoft Corporation'
      if ($Script:LblStatus) { $Script:LblStatus.Text = T StInstNet }
      if ($Script:Bar) { $Script:Bar.IsIndeterminate = $true }
      $dotnetExit = Install-DotnetRuntime -InstallerExe $installer
      Assert-NotCanceled
      if (-not (Get-DotnetStatus -SystemOnly).Installed) {
        # 3010 = установка успешна, но файлы могут стать доступны только после ребута
        if ($dotnetExit -eq 3010) {
          $Script:RebootRequired = $true
          Write-Log (T LogRebootRequired) 'WARN'
        } else {
          throw (T NetPostInstallMissing)
        }
      }
    }
  } finally {
    if ($work) { try { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue } catch {} }
    if ($Script:Bar) { $Script:Bar.IsIndeterminate = $false }
    $Script:MpvStatusCache = $null
    $Script:DotnetStatusCache = $null
    $mutex.ReleaseMutex()
    $mutex.Dispose()
  }
}

# ------------------------------------------------- Главная процедура установки (UI-поток) ---
function Start-FullInstall {
  if ($Script:InstallRunning) { return }
  $which = if ($Script:RbLow.IsChecked) { 'Low' } else { 'High' }
  $Script:InstallRunning = $true
  $Script:RebootRequired = $false
  $Script:InstallCts = [Threading.CancellationTokenSource]::new()
  if ($Script:BtnCancel) {
    $Script:BtnCancel.Visibility = 'Visible'
    $Script:BtnCancel.IsEnabled = $true
  }
  $Script:BtnInstall.IsEnabled = $false
  if ($Script:BtnRecheck) { $Script:BtnRecheck.IsEnabled = $false }
  # Пресет фиксируется в $which до старта — переключать его во время установки
  # бессмысленно, поэтому блокируем выбор до завершения.
  $Script:RbLow.IsEnabled  = $false
  $Script:RbHigh.IsEnabled = $false
  $Script:TxtInstallBtn.Text = T BtnInstalling
  $Script:Bar.IsIndeterminate = $false
  try { $Script:Bar.Foreground = $Script:Window.FindResource('B_Accent') } catch {}
  try {
    Assert-64BitWindows
    $Script:Bar.Value = 5
    $Script:LblStatus.Text = T StDetect
    Write-Log $(T StartLog)
    $mpv = Get-MpvNetStatus -Force
    $dn = Get-DotnetStatus -Force
    if ($mpv.Installed) { Write-Log ($(T MpvHas) -f $mpv.Version, $mpv.Exe) }
    if ($dn.Installed) { Write-Log ($(T NetHas) -f $dn.Detail) }

    if (-not $mpv.Installed -or -not $dn.Installed) {
      if (Test-IsAdmin) {
        Install-SystemComponents -MpvNet:(-not $mpv.Installed) -Dotnet:(-not $dn.Installed)
      } else {
        $r = Show-StyledDialog -Title (T AdminTitle) -Heading (T AdminTitle) `
          -Message (T AdminMsg) -Kind Warning -PrimaryText (T BtnYes) -SecondaryText (T BtnNo)
        if ($r -ne 'Primary') {
          Write-Log (T AdminLog) 'WARN'
          $Script:LblStatus.Text = T AdminStatus
          return
        }
        $components = if ($mpv.Installed) { 'Dotnet' } elseif ($dn.Installed) { 'MpvNet' } else { 'Both' }
        $Script:LblStatus.Text = T AdminInstalling
        $Script:Bar.IsIndeterminate = $true
        Write-Log (T AdminInstalling)
        try {
          $p = Start-InstallerProcess -SystemComponents $components
        } catch {
          $nativeCode = 0
          $ex = $_.Exception
          if ($ex -is [System.ComponentModel.Win32Exception]) { $nativeCode = [int]$ex.NativeErrorCode }
          elseif ($ex.InnerException -is [System.ComponentModel.Win32Exception]) { $nativeCode = [int]$ex.InnerException.NativeErrorCode }
          if ($nativeCode -eq 1223) {
            Write-Log (T AdminCanceled) 'WARN'
            $Script:LblStatus.Text = T AdminCanceled
            return
          }
          throw
        }
        try { $code = Invoke-ProcessWait -Proc $p -TimeoutSec 14400 }
        finally {
          $p.Dispose()
          $Script:Bar.IsIndeterminate = $false
          $Script:MpvStatusCache = $null
          $Script:DotnetStatusCache = $null
        }
        Assert-NotCanceled
        if ($code -eq 3010) { $Script:RebootRequired = $true }
        elseif ($code -ne 0) { throw ((T AdminFailed) -f $code) }
      }
      $mpv = Get-MpvNetStatus -Force
      $dn = Get-DotnetStatus -Force
      if (-not $mpv.Installed) { throw (T MpvPostInstallMissing) }
      if (-not $dn.Installed) {
        if ($Script:RebootRequired) { Write-Log (T LogRebootRequired) 'WARN' }
        else { throw (T NetPostInstallMissing) }
      }
    }

    $prev = Get-AnimePresetStatus -Force
    Write-Log ($(T PstLog) -f (Get-PresetStateText $prev))
    $dir = $prev.Path
    Assert-MpvNetNotRunning
    $Script:LblStatus.Text = $(T StPreset) -f $which
    $Script:Bar.Value = 80
    Install-AnimePreset -Which $which -ConfigDir $dir -BarMin 80 -BarMax 93

    $Script:Bar.Value = 100
    try { $Script:Bar.Foreground = $Script:Window.FindResource('B_Success') } catch {}
    $Script:LblStatus.Text = $(T StDone) -f $which, $dir
    Write-Log $(T DoneLog)
    $doneHint = T DoneHint
    if ($Script:RebootRequired) { $doneHint += "`n" + (T RebootHint) }
    [void](Show-StyledDialog -Title (T DoneTitle) -Heading (T DoneHead) -Kind Success `
      -Message ((T DoneMsg) -f $which) -Path $dir -Hint $doneHint `
      -PrimaryText (T DlgOk))
  } catch [System.OperationCanceledException] {
    Write-Log (T LogInstallCanceled) 'WARN'
    $Script:LblStatus.Text = T CanceledStatus
    $Script:Bar.IsIndeterminate = $false
  } catch {
    $msg = $_.Exception.Message
    Write-Log $msg 'ERROR'
    Write-Log ($_.ScriptStackTrace) 'ERROR'
    $Script:LblStatus.Text = $(T ErrStatus) -f $msg
    $Script:Bar.IsIndeterminate = $false
    try { $Script:Bar.Foreground = $Script:Window.FindResource('B_Error') } catch {}
    [void](Show-StyledDialog -Title (T ErrTitle) -Heading (T ErrTitle) -Kind Error `
      -Message ((T ErrMsg) -f $msg) -PathLabel (T ErrLogLabel) -Path $Script:Cfg.LogFile `
      -PrimaryText (T DlgOk))
  } finally {
    $Script:InstallRunning = $false
    if ($Script:InstallCts) {
      try { $Script:InstallCts.Dispose() } catch {}
      $Script:InstallCts = $null
    }
    if ($Script:BtnCancel) {
      $Script:BtnCancel.Visibility = 'Collapsed'
      $Script:BtnCancel.IsEnabled = $true
    }
    $Script:Bar.IsIndeterminate = $false
    $Script:RbLow.IsEnabled  = $true
    $Script:RbHigh.IsEnabled = $true
    $Script:BtnInstall.IsEnabled = $true
    if ($Script:BtnRecheck) { $Script:BtnRecheck.IsEnabled = $true }
    Update-StatusUI -Force
  }
}

# ------------------------------------------------- Silent-режим ---
function Start-SilentInstall {
  Assert-64BitWindows
  if (-not (Test-IsAdmin)) { throw $(T SneedAdmin) }
  $mpv = Get-MpvNetStatus -Force
  $dn = Get-DotnetStatus -Force
  if ($mpv.Installed) { Write-Host ($(T MpvHas) -f $mpv.Version, $mpv.Exe) }
  if ($dn.Installed) { Write-Host ($(T NetHas) -f $dn.Detail) }
  if (-not $mpv.Installed -or -not $dn.Installed) {
    Install-SystemComponents -MpvNet:(-not $mpv.Installed) -Dotnet:(-not $dn.Installed)
    $mpv = Get-MpvNetStatus -Force
    $dn = Get-DotnetStatus -Force
    if (-not $mpv.Installed) { throw (T MpvPostInstallMissing) }
    if (-not $dn.Installed) {
      if ($Script:RebootRequired) { Write-Host (T LogRebootRequired) }
      else { throw (T NetPostInstallMissing) }
    }
  }
  $dir = Get-MpvNetConfigDir $mpv
  Assert-MpvNetNotRunning
  Write-Host ($(T S3) -f $Preset)
  Install-AnimePreset -Which $Preset -ConfigDir $dir
  Write-Host ($(T Sdone) -f $dir)
}

# ------------------------------------------------- Точка входа ---
if ($Elevated) {
  try {
    Install-SystemComponents -MpvNet:($SystemComponents -ne 'Dotnet') -Dotnet:($SystemComponents -ne 'MpvNet')
    if ($Script:RebootRequired) { exit 3010 }
    exit 0
  } catch {
    Write-Log $_.Exception.Message 'ERROR'
    Write-Log $_.ScriptStackTrace 'ERROR'
    exit 1
  } finally { Close-LogWriter }
}

if ($Silent) {
  try {
    Start-SilentInstall
  } catch {
    Write-Log $_.Exception.Message 'ERROR'
    Write-Log $_.ScriptStackTrace 'ERROR'
    throw
  } finally { Close-LogWriter }
  return
}

# WPF требует STA
if ([Threading.Thread]::CurrentThread.ApartmentState -ne 'STA') {
  Write-Host (T RestartSta)
  $p = Start-InstallerProcess -Preset $Preset
  $p.Dispose()
  return
}

# Свой AppUserModelID: без него панель задач считает окно частью группы Windows
# PowerShell и показывает иконку хоста. Со своим ID окно становится отдельной
# «приложением» и получает иконку из ICON_BIG (её WPF ставит из Window.Icon).
if (-not ('Win.Shell32' -as [type])) {
  Add-Type -Namespace Win -Name Shell32 -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("shell32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
public static extern int SetCurrentProcessExplicitAppUserModelID(string appId);
'@
}
try { [void][Win.Shell32]::SetCurrentProcessExplicitAppUserModelID('avencores.Anime4K.Installer') } catch {}

$Script:Window = New-WpfWindow $Script:MainXaml
# Окно фиксированное (ResizeMode=CanMinimize): размер подобран так, чтобы весь
# контент (включая раскрытый лог) был виден без прокрутки. Резизить вручную нельзя,
# поэтому на маленьких экранах подгоняем размер под рабочую область — MinWidth/
# MinHeight в XAML задают нижнюю границу, дальше контент уходит в прокрутку.
Resize-WindowToWorkArea $Script:Window
$Script:LblMpv    = $Script:Window.FindName('lblMpvStatus')
$Script:LblDot    = $Script:Window.FindName('lblDotStatus')
$Script:DotMpv    = $Script:Window.FindName('dotMpv')
$Script:DotNet    = $Script:Window.FindName('dotNet')
$Script:LblPreset = $Script:Window.FindName('lblPresetStatus')
$Script:DotPreset = $Script:Window.FindName('dotPreset')
$Script:RbLow     = $Script:Window.FindName('rbLow')
$Script:RbHigh    = $Script:Window.FindName('rbHigh')
$Script:BtnInstall = $Script:Window.FindName('btnInstall')
$Script:BtnRecheck = $Script:Window.FindName('btnRecheck')
$Script:BtnCancel  = $Script:Window.FindName('btnCancel')
$Script:TxtInstallBtn   = $Script:Window.FindName('txtInstallBtn')
$Script:TxtInstallTitle = $Script:Window.FindName('txtInstallTitle')
$Script:TxtInstallHint  = $Script:Window.FindName('txtInstallHint')
$Script:IcoInstall      = $Script:Window.FindName('icoInstall')
$Script:Bar       = $Script:Window.FindName('progressBar')
$Script:LblStatus = $Script:Window.FindName('txtStatus')
$Script:TxtLog    = $Script:Window.FindName('txtLog')

if ($Preset -eq 'Low') { $Script:RbLow.IsChecked = $true } else { $Script:RbHigh.IsChecked = $true }
# Смена пресета меняет и план у кнопки (например, «Развернуть пресет», а не
# «Обновить пресет»), поэтому пересчитываем подпись сразу после выбора.
$Script:RbLow.Add_Checked({ Update-InstallAction })
$Script:RbHigh.Add_Checked({ Update-InstallAction })

$Script:BtnRecheck.Add_Click({
  if ($Script:InstallRunning) { return }
  Update-StatusUI -Notify -Force
})
# RadioButton сам держит взаимоисключение (GroupName=Lang); Set-Language лишь
# применяет перевод. Guard — чтобы IsChecked изнутри Set-Language не ушёл в рекурсию.
$Script:Window.FindName('btnLangRu').Add_Checked({
  if ($Script:Lang -ne 'RU') { Set-Language 'RU' }
})
$Script:Window.FindName('btnLangEn').Add_Checked({
  if ($Script:Lang -ne 'EN') { Set-Language 'EN' }
})
$Script:BtnInstall.Add_Click({ Start-FullInstall })
$Script:BtnCancel.Add_Click({
  if (-not $Script:InstallRunning -or -not $Script:InstallCts) { return }
  if ($Script:InstallCts.IsCancellationRequested) { return }
  try { $Script:InstallCts.Cancel() } catch {}
  $Script:BtnCancel.IsEnabled = $false
  $Script:LblStatus.Text = T CancelRequested
  Write-Log (T CancelRequested) 'WARN'
})
$Script:Window.FindName('btnAdvanced').Add_Click({ Show-AdvancedWindow })
$Script:Window.FindName('btnAbout').Add_Click({ Show-AboutWindow })
$Script:Window.FindName('btnOpenConfig').Add_Click({
  try {
    $d = Get-MpvNetConfigDir (Get-MpvNetStatus -Force)
    [void][IO.Directory]::CreateDirectory($d)
    $explorer = Join-Path ([Environment]::GetFolderPath('Windows')) 'explorer.exe'
    Start-Process -FilePath $explorer -ArgumentList (ConvertTo-ProcessArgument $d)
  } catch {
    Write-Log $_.Exception.Message 'ERROR'
  }
})

Write-Log $(T OpenLog)
# Перевод и первый детект — только после появления окна: иначе старт визуально
# висит, пока сканируется реестр и (в fallback) запускается dotnet.
$Script:Window.Add_Loaded({
  Set-Language $Script:Lang
})
# HWND готов только здесь; вызов раньше вернёт Zero и Mica не применится
$Script:Window.Add_SourceInitialized({ [void](Enable-FluentChrome $Script:Window) })
# Во время установки не даём закрыть окно: код продолжит работать с уже
# уничтоженными контролами.
$Script:Window.Add_Closing({
  if ($Script:InstallRunning) { $args[1].Cancel = $true }
})
# Последний рубеж: исключение в обработчике WPF не должно молча убивать установщик.
$Script:Window.Dispatcher.Add_UnhandledException({
  $e = $args[1]
  if ($e) { $e.Handled = $true }
  $ex = if ($e) { $e.Exception } else { $null }
  $msg = if ($ex) { $ex.Message } else { [string]$args[0] }
  try { Write-Log $msg 'ERROR' } catch {}
  if ($ex -and $ex.StackTrace) { try { Write-Log $ex.StackTrace 'ERROR' } catch {} }
  if ($Script:HandlingUnhandledException) { return }
  $Script:HandlingUnhandledException = $true
  try {
    [void](Show-StyledDialog -Title (T ErrTitle) -Heading (T ErrTitle) -Kind Error `
      -Message ((T ErrMsg) -f $msg) -PathLabel (T ErrLogLabel) -Path $Script:Cfg.LogFile `
      -PrimaryText (T DlgOk))
  } catch {
    try { Write-Log $_.Exception.Message 'ERROR' } catch {}
  } finally {
    $Script:HandlingUnhandledException = $false
  }
})
try {
  [void]$Script:Window.ShowDialog()
} finally {
  Close-LogWriter
}
