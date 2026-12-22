<#
.Synopsis
Sets up a Windows machine and builds the FiveM client.

.Description
Runs the steps from docs/building.md in order: submodules, Python packages, CEF, prebuild,
project generation and MSBuild. Works in Windows PowerShell 5.1 and PowerShell 7.

The client can only be built on Windows.

.Parameter InstallPrerequisites
Installs Git, PowerShell 7, Python, Node.js, Yarn and Visual Studio 2022 with winget first,
and the Windows SDK. Run from an elevated shell.

.Parameter InstallSDK
Installs only the Windows SDK if it is missing. Run from an elevated shell.

.Parameter Configuration
'Release' (default) or 'Debug'.

.Example
powershell -ExecutionPolicy Bypass -File code\tools\fxd\setup-client.ps1 -InstallPrerequisites

.Example
fxd setup-client -Configuration Debug
#>
[CmdletBinding(PositionalBinding=$false)]
param(
	[switch]$InstallPrerequisites,
	[switch]$InstallSDK,
	[ValidateSet('Release', 'Debug')]
	[string]$Configuration = 'Release'
)

$ErrorActionPreference = 'Stop'

if ($env:OS -ne 'Windows_NT') {
	throw 'The FiveM client can only be built on Windows.'
}

$Root = (Resolve-Path "$PSScriptRoot\..\..\..").Path
$VSWhere = "$Root\code\tools\ci\vswhere.exe"

$VSComponents = @(
	'Microsoft.VisualStudio.Workload.ManagedDesktop',
	'Microsoft.VisualStudio.Workload.NativeDesktop',
	'Microsoft.VisualStudio.Workload.Universal',
	'Microsoft.VisualStudio.Component.VC.Tools.x86.x64',
	'Microsoft.Net.Component.4.6.TargetingPack'
)

# the Visual Studio installer no longer adds this SDK (it exits 0 without doing so), so it's installed on its own
$SDKVersion = '10.0.22000.0'
$SDKInstallerUrl = 'https://go.microsoft.com/fwlink/?linkid=2173743'
$SDKHeader = "${env:ProgramFiles(x86)}\Windows Kits\10\Include\$SDKVersion\um\Windows.h"

function Install-WindowsSDK {
	if (Test-Path $SDKHeader) {
		Write-Host "Windows SDK $SDKVersion is already installed"
		return
	}

	Write-Host "Installing Windows SDK $SDKVersion"

	$installer = Join-Path ([IO.Path]::GetTempPath()) 'winsdksetup.exe'
	curl.exe -fsSLo $installer $SDKInstallerUrl

	if ($LASTEXITCODE -ne 0) {
		throw 'Downloading the Windows SDK installer failed'
	}

	$signature = Get-AuthenticodeSignature $installer

	if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
		throw "The Windows SDK installer does not have a valid Microsoft signature"
	}

	$process = Start-Process $installer -Wait -PassThru -ArgumentList '/features', '+', '/quiet', '/norestart'

	# 3010: success, reboot recommended
	if ($process.ExitCode -notin 0, 3010) {
		throw "Windows SDK installer failed with exit code $($process.ExitCode)"
	}
}

function Invoke-Step([string]$Name, [scriptblock]$Command) {
	Write-Host "`n=== $Name ===" -ForegroundColor Cyan

	$global:LASTEXITCODE = 0
	& $Command

	if ($LASTEXITCODE -ne 0) {
		throw "$Name failed with exit code $LASTEXITCODE"
	}
}

function Update-Path {
	$env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' +
		[Environment]::GetEnvironmentVariable('Path', 'User')
}

function Install-WingetPackage([string]$Id, [string[]]$ExtraArgs = @()) {
	winget list --id $Id --exact --accept-source-agreements | Out-Null

	if ($LASTEXITCODE -eq 0) {
		Write-Host "$Id is already installed"
		$global:LASTEXITCODE = 0
		return
	}

	Invoke-Step "Installing $Id" {
		winget install --id $Id --exact --accept-source-agreements --accept-package-agreements @ExtraArgs
	}
}

if ($InstallPrerequisites) {
	Install-WingetPackage 'Git.Git'
	Install-WingetPackage 'Microsoft.PowerShell'
	Install-WingetPackage 'Python.Python.3.12'
	Install-WingetPackage 'OpenJS.NodeJS.LTS'

	$override = '--passive --wait --norestart --includeRecommended ' +
		(($VSComponents | ForEach-Object { "--add $_" }) -join ' ')
	Install-WingetPackage 'Microsoft.VisualStudio.2022.Community' @('--override', $override)

	Update-Path

	if (!(Get-Command yarn -ErrorAction SilentlyContinue)) {
		Invoke-Step 'Installing Yarn' { npm install --global yarn }
		Update-Path
	}
}

if ($InstallPrerequisites -or $InstallSDK) {
	Install-WindowsSDK
}

if (!(Test-Path $SDKHeader)) {
	throw "Windows SDK $SDKVersion was not found. Run again with -InstallSDK from an elevated shell."
}

foreach ($tool in 'git', 'py', 'node', 'yarn') {
	if (!(Get-Command $tool -ErrorAction SilentlyContinue)) {
		throw "'$tool' was not found in PATH. Run again with -InstallPrerequisites, or open a new shell if you just installed it."
	}
}

$VSDir = & $VSWhere -latest -products * -version '[17.0,18.0)' -requires @VSComponents -property installationPath

if (!$VSDir) {
	# name what is actually missing, and include instances the installer left incomplete (e.g. pending reboot)
	$missing = $VSComponents | Where-Object {
		!(& $VSWhere -latest -products * -version '[17.0,18.0)' -requires $_ -property installationPath)
	}
	$state = & $VSWhere -all -products * -version '[17.0,18.0)' -format text |
		Select-String '^(installationPath|isComplete|isLaunchable|isRebootRequired):'

	throw "No usable Visual Studio 2022 was found.`nMissing components:`n  $($missing -join "`n  ")`nInstances:`n  $($state -join "`n  ")"
}

$MSBuild = "$VSDir\MSBuild\Current\Bin\MSBuild.exe"

Push-Location $Root

try {
	Invoke-Step 'Updating submodules' {
		git config core.symlinks true
		git submodule update --init --jobs 16
	}

	Invoke-Step 'Installing Python packages' { py -3 -m pip install setuptools Jinja2 MarkupSafe ply six }
	Invoke-Step 'Downloading CEF' { & "$PSScriptRoot\get-chrome.ps1" }
	Invoke-Step 'Running prebuild' { cmd /c prebuild.cmd }
	Invoke-Step 'Generating projects' { & "$PSScriptRoot\gen.ps1" -Game five }

	# the Platform variable that some shells set breaks the solution build
	Remove-Item Env:\platform -ErrorAction SilentlyContinue

	Invoke-Step "Building FiveM ($Configuration)" {
		& $MSBuild "$Root\code\build\five\CitizenMP.sln" -restore -m -v:minimal -nologo `
			-p:RestorePackagesConfig=true -p:PreferredToolArchitecture=x64 "-p:Configuration=$Configuration"
	}
}
finally {
	Pop-Location
}

Write-Host "`nDone. Output: $Root\code\bin\five\$($Configuration.ToLower())" -ForegroundColor Green
