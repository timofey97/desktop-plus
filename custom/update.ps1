# Windows updater for the custom Desktop Plus build (counterpart of update.sh).
#
#   update.ps1                 check the latest release and install it
#   update.ps1 -Auto           same, for the scheduler: quiet, asks once if the app is running
#   update.ps1 -InstallTask    copy this script to the state dir and register the hourly task
#   update.ps1 -UninstallTask  remove the task and the copied script
#   update.ps1 -Local          build from source (this checkout) and install
[CmdletBinding()]
param(
  [switch]$Auto,
  [switch]$InstallTask,
  [switch]$UninstallTask,
  [switch]$Local
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'  # the progress bar makes Invoke-WebRequest many times slower
$repo = 'timofey97/desktop-plus'
$installDir = Join-Path $env:LOCALAPPDATA 'Programs\Desktop Plus'
$exeName = 'DesktopPlus.exe'
$stateDir = Join-Path $env:LOCALAPPDATA 'desktop-plus-custom'
$cacheDir = Join-Path $stateDir 'cache'
$logFile = Join-Path $stateDir 'update.log'
$taskName = 'Desktop Plus custom update'
$agentScript = Join-Path $stateDir 'update.ps1'
$shortcut = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Desktop Plus.lnk'

New-Item -ItemType Directory -Force $stateDir, $cacheDir | Out-Null

function Log($msg) {
  $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $msg"
  Write-Host $line
  Add-Content -Path $logFile -Value $line
}

function Get-RunningApp {
  # any copy counts, wherever it was started from: they all share one profile
  Get-Process -Name ([IO.Path]::GetFileNameWithoutExtension($exeName)) -ErrorAction SilentlyContinue
}

function Test-Running { [bool](Get-RunningApp) }

function Show-AskDialog($tag) {
  Add-Type -AssemblyName System.Windows.Forms, System.Drawing
  $form = New-Object Windows.Forms.Form
  $form.Text = 'Desktop Plus'
  $form.StartPosition = 'CenterScreen'
  $form.TopMost = $true
  $form.FormBorderStyle = 'FixedDialog'
  $form.MaximizeBox = $false
  $form.MinimizeBox = $false
  $form.ClientSize = New-Object Drawing.Size(420, 130)
  $label = New-Object Windows.Forms.Label
  $label.Text = "Готова новая сборка Desktop Plus ($tag). Обновить сейчас? Приложение закроется и откроется снова."
  $label.SetBounds(15, 15, 390, 55)
  $yes = New-Object Windows.Forms.Button
  $yes.Text = 'Обновить'
  $yes.DialogResult = [Windows.Forms.DialogResult]::Yes
  $yes.SetBounds(215, 85, 90, 30)
  $no = New-Object Windows.Forms.Button
  $no.Text = 'Позже'
  $no.DialogResult = [Windows.Forms.DialogResult]::No
  $no.SetBounds(315, 85, 90, 30)
  $form.Controls.AddRange(@($label, $yes, $no))
  $form.AcceptButton = $yes
  $form.CancelButton = $no
  $timer = New-Object Windows.Forms.Timer
  $timer.Interval = 1800000   # give up after 30 minutes, like the Mac dialog
  $timer.Add_Tick({ $form.DialogResult = [Windows.Forms.DialogResult]::No; $form.Close() })
  $timer.Start()
  $result = $form.ShowDialog()
  $timer.Dispose(); $form.Dispose()
  return ($result -eq [Windows.Forms.DialogResult]::Yes)
}

function Show-Toast($text) {
  try {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $n = New-Object Windows.Forms.NotifyIcon
    $n.Icon = [Drawing.SystemIcons]::Information
    $n.Visible = $true
    $n.ShowBalloonTip(5000, 'Desktop Plus', $text, [Windows.Forms.ToolTipIcon]::Info)
    Start-Sleep -Seconds 6
    $n.Dispose()
  } catch { }
}

# Point every Desktop Plus shortcut (desktop, Start menu, pinned to the taskbar/Start) and the
# sign-in protocol handlers at the installed copy. Safe to run repeatedly.
function Update-Links {
  $target = Join-Path $installDir $exeName
  $ws = New-Object -ComObject WScript.Shell
  $dirs = @(
    [Environment]::GetFolderPath('Desktop'),
    (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'),
    (Join-Path $env:APPDATA 'Microsoft\Internet Explorer\Quick Launch\User Pinned')
  )
  foreach ($dir in $dirs) {
    Get-ChildItem $dir -Recurse -Filter '*.lnk' -ErrorAction SilentlyContinue | ForEach-Object {
      try {
        $l = $ws.CreateShortcut($_.FullName)
        if ($l.TargetPath -like "*\$exeName" -and $l.TargetPath -ne $target) {
          $l.TargetPath = $target
          $l.WorkingDirectory = $installDir
          $l.IconLocation = "$target,0"
          $l.Save()
          Log "Shortcut updated: $($_.FullName)"
        }
      } catch { Log "Could not update $($_.FullName): $($_.Exception.Message)" }
    }
  }
  $command = "`"$target`" --protocol-launcher `"%1`""
  foreach ($proto in 'x-github-desktop-auth', 'x-github-client', 'x-github-desktop-dev-auth') {
    $key = "HKCU:\Software\Classes\$proto\shell\open\command"
    if ((Test-Path $key) -and ((Get-ItemProperty $key).'(default)' -ne $command)) {
      Set-ItemProperty $key '(default)' $command
      Log "Protocol handler updated: $proto"
    }
  }
}

function Install-App($sourceDir, $label) {
  $running = Get-RunningApp
  if ($running) {
    Log 'Quitting Desktop Plus...'
    $running | ForEach-Object { [void]$_.CloseMainWindow() }
    $deadline = (Get-Date).AddSeconds(30)
    while ((Test-Running) -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 1 }
    if (Test-Running) { Get-RunningApp | Stop-Process -Force; Start-Sleep -Seconds 2 }
  }
  if (Test-Path $installDir) { Remove-Item -Recurse -Force $installDir }
  New-Item -ItemType Directory -Force (Split-Path $installDir) | Out-Null
  Move-Item -LiteralPath $sourceDir -Destination $installDir

  $ws = New-Object -ComObject WScript.Shell
  $lnk = $ws.CreateShortcut($shortcut)
  $lnk.TargetPath = Join-Path $installDir $exeName
  $lnk.WorkingDirectory = $installDir
  $lnk.Save()

  Update-Links
  Set-Content -Path (Join-Path $stateDir 'installed') -Value $label
  Log "Installed $label"
}

function Find-Gh {
  $cmd = Get-Command gh -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  foreach ($p in @("$env:ProgramFiles\GitHub CLI\gh.exe", "$env:LOCALAPPDATA\Programs\GitHub CLI\gh.exe")) {
    if (Test-Path $p) { return $p }
  }
  return $null
}

# Newest release that already has the Windows archive (the macOS build creates the release,
# the Windows build attaches its .tar.gz a few minutes later); uses gh when available, the public API otherwise.
function Get-LatestRelease {
  $gh = Find-Gh
  if ($gh) {
    # the list is not guaranteed to be newest first, so sort by publication date
    $tags = & $gh release list --repo $repo --limit 10 --json 'tagName,publishedAt' 2>$null | ConvertFrom-Json |
      Sort-Object { [datetime]$_.publishedAt } -Descending | ForEach-Object { $_.tagName }
    if ($LASTEXITCODE -eq 0 -and $tags) {
      foreach ($t in $tags) {
        $r = & $gh release view $t --repo $repo --json 'tagName,assets' 2>$null | ConvertFrom-Json
        $asset = $r.assets | Where-Object { $_.name -like '*-windows.tar.gz' } | Select-Object -First 1
        if ($asset) { return @{ Tag = $r.tagName; Asset = $asset.name; Url = $asset.url; Gh = $gh } }
      }
      return @{ Tag = $null; Asset = $null; Url = $null; Gh = $gh }
    }
  }
  $list = Invoke-RestMethod "https://api.github.com/repos/$repo/releases?per_page=10" -Headers @{ 'User-Agent' = 'desktop-plus-update' }
  # Windows PowerShell 5.1 returns the JSON array as one object; piping it from a variable unrolls it
  $list = $list | Sort-Object { [datetime]$_.published_at } -Descending
  foreach ($r in $list) {
    $asset = $r.assets | Where-Object { $_.name -like '*-windows.tar.gz' } | Select-Object -First 1
    if ($asset) { return @{ Tag = $r.tag_name; Asset = $asset.name; Url = $asset.browser_download_url; Gh = $null } }
  }
  return @{ Tag = $null; Asset = $null; Url = $null; Gh = $null }
}

# ---- modes -----------------------------------------------------------------

if ($UninstallTask) {
  Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
  Remove-Item -Force $agentScript -ErrorAction SilentlyContinue
  Log 'Auto-update task removed.'
  return
}

if ($InstallTask) {
  Copy-Item -Force $PSCommandPath $agentScript
  # conhost --headless runs PowerShell without any console window (-WindowStyle Hidden still flashes one);
  # the "update now?" dialog is a normal window and still appears.
  $arg = "--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$agentScript`" -Auto"
  $action = New-ScheduledTaskAction -Execute 'conhost.exe' -Argument $arg
  $logon = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
  $hourly = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Hours 1)
  $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit (New-TimeSpan -Hours 2) -MultipleInstances IgnoreNew
  $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited
  Register-ScheduledTask -TaskName $taskName -Action $action -Trigger @($logon, $hourly) `
    -Settings $settings -Principal $principal -Force | Out-Null
  Log "Auto-update task installed. Log: $logFile"
  return
}

if ($Local) {
  $root = Split-Path -Parent $PSScriptRoot
  Push-Location $root
  try {
    $nvmrc = (Get-Content .nvmrc -Raw).Trim().TrimStart('v')
    $nodeDir = if ($env:NVM_HOME) { Join-Path $env:NVM_HOME "v$nvmrc" } else { $null }
    if ($nodeDir -and (Test-Path $nodeDir)) { $env:PATH = "$nodeDir;$env:PATH" }
    if ((node -v).TrimStart('v') -ne $nvmrc) { Write-Warning "Node $(node -v) is not the .nvmrc version v$nvmrc." }
    Remove-Item Env:GITHUB_ACTIONS -ErrorAction SilentlyContinue
    npm ci
    if ($LASTEXITCODE) { throw 'npm ci failed' }
    npm run build:prod
    if ($LASTEXITCODE) { throw 'npm run build:prod failed' }
    $built = Get-ChildItem dist -Directory -Filter '*-win32-x64' | Select-Object -First 1
    if (-not $built) { throw 'dist\*-win32-x64 was not produced' }
    $sha = (git rev-parse --short HEAD)
    git diff --quiet HEAD
    $dirty = if ($LASTEXITCODE) { '+dirty' } else { '' }
    $copy = Join-Path $cacheDir 'local-build'
    if (Test-Path $copy) { Remove-Item -Recurse -Force $copy }
    Copy-Item -Recurse $built.FullName $copy
    Install-App $copy "local-$sha$dirty"
  } finally { Pop-Location }
  Start-Process (Join-Path $installDir $exeName)
  return
}

# ---- normal / -Auto update -------------------------------------------------

try {
  $rel = Get-LatestRelease
  if (-not $rel.Tag -or -not $rel.Asset) { throw 'no Windows archive in the latest release (yet)' }
} catch {
  Log "Could not get the latest release: $($_.Exception.Message)"
  if ($Auto) { return }
  exit 1
}
$tag = $rel.Tag

$installedFile = Join-Path $stateDir 'installed'
if ((Test-Path $installedFile) -and ((Get-Content $installedFile -Raw).Trim() -eq $tag)) {
  Log "Already on the latest build ($tag)."
  if (Test-Path (Join-Path $installDir $exeName)) { Update-Links }
  return
}

$zip = Join-Path $cacheDir "$tag.tar.gz"
if (-not (Test-Path $zip)) {
  Log "Downloading $tag..."
  $tmpZip = "$zip.part"
  try {
    if ($rel.Gh) {
      $tmpDl = Join-Path $cacheDir 'download'
      if (Test-Path $tmpDl) { Remove-Item -Recurse -Force $tmpDl }
      & $rel.Gh release download $tag --repo $repo --pattern '*-windows.tar.gz' --dir $tmpDl
      if ($LASTEXITCODE) { throw 'gh release download failed' }
      Move-Item (Get-ChildItem $tmpDl -Filter *.tar.gz | Select-Object -First 1).FullName $tmpZip -Force
      Remove-Item -Recurse -Force $tmpDl
    } else {
      Invoke-WebRequest $rel.Url -OutFile $tmpZip -UseBasicParsing -Headers @{ 'User-Agent' = 'desktop-plus-update' }
    }
  } catch {
    Log "Download failed: $($_.Exception.Message)"
    Remove-Item -Force $tmpZip -ErrorAction SilentlyContinue
    if ($Auto) { return }
    exit 1
  }
  Get-ChildItem $cacheDir -Filter *.tar.gz | Remove-Item -Force
  Move-Item $tmpZip $zip -Force
}

$reopen = $false
if ($Auto -and (Test-Running)) {
  $notified = Join-Path $stateDir 'notified'
  if ((Test-Path $notified) -and ((Get-Content $notified -Raw).Trim() -eq $tag)) {
    Log "$tag is available, Desktop Plus is running, waiting."
    return
  }
  Set-Content -Path $notified -Value $tag
  if (-not (Show-AskDialog $tag)) {
    Log "$tag is available, postponed until Desktop Plus is closed."
    return
  }
  $reopen = $true
}

$extract = Join-Path $cacheDir 'extract'
if (Test-Path $extract) { Remove-Item -Recurse -Force $extract }
New-Item -ItemType Directory -Path $extract | Out-Null
& "$env:SystemRoot\System32\tar.exe" -xzf $zip -C $extract
if ($LASTEXITCODE) {
  # Windows cannot create symbolic links without extra rights; older archives contain a few (gitignore templates).
  if (Test-Path (Join-Path $extract $exeName)) { Log 'Some symbolic links in the archive were skipped.' }
  else { Log 'Could not unpack the archive.'; if ($Auto) { return }; exit 1 }
}
Install-App $extract $tag
Remove-Item -Force $zip -ErrorAction SilentlyContinue

if ($Auto -and -not $reopen) {
  Show-Toast "Установлена новая сборка $tag."
} else {
  Start-Process (Join-Path $installDir $exeName)
}
