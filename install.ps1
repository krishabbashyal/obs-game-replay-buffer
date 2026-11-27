<#
.SYNOPSIS
  Installs the Game-Aware Replay Buffer script for OBS Studio (Windows).

.DESCRIPTION
  * Copies game_replay_buffer.lua and ClipToast.cs into the OBS scripts folder.
  * Compiles ClipToast.exe (the overlay toast) with the C# compiler built into Windows.
  * Optionally makes OBS start minimized to the tray when you log in to Windows,
    so the replay buffer is ready whenever you launch a game.

.EXAMPLE
  .\install.ps1                      # install / update the script
  .\install.ps1 -StartWithWindows    # ...and start OBS at login
  .\install.ps1 -RemoveStartup       # stop OBS from starting at login
#>
param(
  [string]$ScriptsDir = "$env:APPDATA\obs-studio\scripts",
  [switch]$StartWithWindows,
  [switch]$RemoveStartup
)
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$shortcut = Join-Path ([Environment]::GetFolderPath('Startup')) 'OBS Studio (replay buffer).lnk'

if ($RemoveStartup) {
  if (Test-Path $shortcut) { Remove-Item $shortcut; "Removed startup shortcut." } else { "No startup shortcut found." }
  return
}

# 1. Copy files
New-Item -ItemType Directory -Force $ScriptsDir | Out-Null
Copy-Item "$here\game_replay_buffer.lua", "$here\ClipToast.cs" $ScriptsDir -Force
"Copied script to $ScriptsDir"

# 2. Compile the toast helper (.NET Framework 4 compiler ships with Windows)
$csc = "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
if (-not (Test-Path $csc)) { throw "C# compiler not found at $csc" }
Get-Process ClipToast -ErrorAction SilentlyContinue | Stop-Process -Force
& $csc /nologo /target:winexe /optimize "/out:$ScriptsDir\ClipToast.exe" `
  /r:System.Windows.Forms.dll /r:System.Drawing.dll "$ScriptsDir\ClipToast.cs"
if ($LASTEXITCODE -ne 0) { throw "ClipToast.exe failed to compile" }
"Built $ScriptsDir\ClipToast.exe"

# 3. Optional: start OBS at login, minimized to the tray
if ($StartWithWindows) {
  $obsDir = $null
  try { $obsDir = (Get-ItemProperty 'HKLM:\SOFTWARE\OBS Studio' -ErrorAction Stop).'(default)' } catch { }
  if (-not $obsDir) { $obsDir = "$env:ProgramFiles\obs-studio" }
  $exe = Join-Path $obsDir 'bin\64bit\obs64.exe'
  if (-not (Test-Path $exe)) { throw "obs64.exe not found at $exe" }

  $ws = New-Object -ComObject WScript.Shell
  $lnk = $ws.CreateShortcut($shortcut)
  $lnk.TargetPath = $exe
  $lnk.WorkingDirectory = Split-Path $exe   # OBS must start from its own folder
  $lnk.Arguments = '--minimize-to-tray --disable-shutdown-check'
  $lnk.WindowStyle = 7                      # minimized
  $lnk.Description = 'Start OBS in the tray so the game replay buffer is ready'
  $lnk.Save()
  "Created startup shortcut: $shortcut"
}

@"

Next step (first install only):
  OBS -> Tools -> Scripts -> '+' -> select
  $ScriptsDir\game_replay_buffer.lua
"@
