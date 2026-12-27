# Build the distributable Trae skill package: skill/daily-checkin + tool files
# as assets, zipped into dist\daily-checkin-skill.zip. Import the zip via the
# Trae skill installer (or unzip into the global skills dir).
#   powershell -NoProfile -ExecutionPolicy Bypass -File export_skill.ps1
param(
    [string]$Out = ''   # optional zip output path override
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$SkillSrc = Join-Path $Root 'skill\daily-checkin'
if (-not (Test-Path (Join-Path $SkillSrc 'SKILL.md'))) { throw 'skill\daily-checkin\SKILL.md not found' }

$Dist = if ($Out) { $Out } else { Join-Path $Root 'dist' }
$Zip = Join-Path $Dist 'daily-checkin-skill.zip'
$Stage = Join-Path $env:TEMP ('daily-checkin-skill-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$SkillDst = Join-Path $Stage 'daily-checkin'

New-Item -ItemType Directory -Force -Path $SkillDst, $Dist | Out-Null

# skill files (authored content)
Copy-Item (Join-Path $SkillSrc 'SKILL.md') $SkillDst
if (Test-Path (Join-Path $SkillSrc 'references')) { Copy-Item (Join-Path $SkillSrc 'references') $SkillDst -Recurse }

# tool files as skill assets (what gets copied onto the target machine)
New-Item -ItemType Directory -Force -Path (Join-Path $SkillDst 'assets') | Out-Null
foreach ($f in @('checkin.ps1', 'cdp.js', 'trae_api.js', 'install.ps1', 'detect_apps.ps1', 'server.js', 'apps_config.example.json')) {
    Copy-Item (Join-Path $Root $f) (Join-Path $SkillDst 'assets')
}
if (Test-Path (Join-Path $Root 'public')) { Copy-Item (Join-Path $Root 'public') (Join-Path $SkillDst 'assets\public') -Recurse }

# read the real README as asset documentation too
if (Test-Path (Join-Path $Root 'README.md')) { Copy-Item (Join-Path $Root 'README.md') (Join-Path $SkillDst 'assets') }

if (Test-Path $Zip) { Remove-Item $Zip -Force }
Compress-Archive -Path $SkillDst -DestinationPath $Zip -Force
Remove-Item $Stage -Recurse -Force

Write-Host ("OK {0} ({1} KB)" -f $Zip, [math]::Round((Get-Item $Zip).Length / 1KB))
