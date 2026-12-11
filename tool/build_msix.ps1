# Builds the Microsoft Store package, with the AI Bridge launcher inside it
# and an app execution alias for it:
#
#   tool\build_msix.ps1 [-Arch x64|arm64] [-OutputPath <dir>] [-OutputName <name>]
#
# -OutputPath and -OutputName are msix's --output-path and --output-name
# (the package is written to <dir>\<name>.msix); left out, msix's defaults
# apply (the Release folder, and the app's name). The Store workflow
# (.github/workflows/store-msix.yml) runs this script.
#
# `dart run msix:create` alone would ship a package without the launcher's
# alias. The msix package can only alias the main executable (its manifest
# generator writes the alias with the app's own `Executable`), so this
# runs the package's documented manual route instead: `msix:build`, edit the
# generated AppxManifest.xml, `msix:pack`. See packaging/MSIX.md.
#
# Needs PowerShell 7 (build_launcher.ps1 does) and a machine of the target
# architecture: neither `flutter build windows` nor `dart compile exe`
# cross-compiles, so -Arch arm64 only works on a Windows arm64 machine.
param(
  [ValidateSet('x64', 'arm64')][string]$Arch = 'x64',
  [string]$OutputPath,
  [string]$OutputName
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

# PowerShell before 7.3 ignores the preference above, so every native step
# is checked here as well.
function Invoke-Step([string]$What, [scriptblock]$Step) {
  & $Step
  if ($LASTEXITCODE -ne 0) { throw "$What failed with exit code $LASTEXITCODE" }
}

$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $root
$release = Join-Path $root "build\windows\$Arch\runner\Release"
$aliasExe = 'secureshellgo-mcp.exe'

Invoke-Step 'flutter build windows' { flutter build windows --release }
# Without this, a build for the other architecture would leave $release
# holding only the launcher, and msix:build would accept it (it only looks
# for "an .exe") and pack a package without the app.
if (-not (Test-Path -LiteralPath (Join-Path $release 'secure_shell_go.exe'))) {
  throw "no secure_shell_go.exe in $release; build on a $Arch machine"
}
& (Join-Path $PSScriptRoot 'build_launcher.ps1') (Join-Path $release $aliasExe)

# Not rebuilt by msix:build (flutter already did it above), so the launcher
# stays in the folder msix:pack packs.
Invoke-Step 'msix:build' { dart run msix:build --build-windows false --architecture $Arch }

$manifestPath = Join-Path $release 'AppxManifest.xml'
$manifest = [IO.File]::ReadAllText($manifestPath)
if ($manifest.Contains($aliasExe)) { throw "$manifestPath already mentions $aliasExe" }

# The alias goes on the app itself, with its own Executable: the console
# launcher inside the package, so it sees the same redirected AppData as the
# app. Windows Terminal declares wt.exe the same way. A second application
# carrying it, hidden with AppListEntry="none", is a "headless app", which
# the Store refuses to take from this account.
$aliasExtension = @"
          <uap3:Extension Category="windows.appExecutionAlias" Executable="$aliasExe" EntryPoint="Windows.FullTrustApplication">
            <uap3:AppExecutionAlias>
              <desktop:ExecutionAlias Alias="$aliasExe" />
            </uap3:AppExecutionAlias>
          </uap3:Extension>

"@
$appEnd = $manifest.IndexOf('</Application>')
if ($appEnd -lt 0) { throw "no </Application> in $manifestPath" }
$appStart = $manifest.LastIndexOf('<Application ', $appEnd)
$extensionsEnd = $manifest.LastIndexOf('</Extensions>', $appEnd)
if ($extensionsEnd -gt $appStart) {
  # The app already has extensions of its own: the alias joins them.
  $manifest = $manifest.Insert($extensionsEnd, $aliasExtension)
} else {
  $manifest = $manifest.Insert($appEnd, "        <Extensions>`n$aliasExtension        </Extensions>`n      ")
}

[xml]$parsed = $manifest   # well-formedness check before it is packed
$apps = @($parsed.Package.Applications.Application)
if ($apps.Count -ne 1) { throw "expected one Application in $manifestPath, found $($apps.Count)" }
[IO.File]::WriteAllText($manifestPath, $manifest, (New-Object Text.UTF8Encoding($false)))

$packArgs = @('--architecture', $Arch)
if ($OutputPath) {
  New-Item -ItemType Directory -Force -Path $OutputPath | Out-Null
  $packArgs += @('--output-path', $OutputPath)
}
if ($OutputName) { $packArgs += @('--output-name', $OutputName) }
Invoke-Step 'msix:pack' { dart run msix:pack @packArgs }
