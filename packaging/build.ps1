<#
  Builds the portable package and checks it, with the tools of toolchain.ps1
  only: the same on GitHub as on any PC with Git.

  .\toolchain.ps1 -Destination D:\citri-tools
  .\build.ps1 -Toolchain D:\citri-tools

  Leaves build\release\citri-museglimmer15-windows-x64.zip and its .sha256.
  Tests that need an RX 7900 XTX are skipped without one. -VulkanLoader is for
  a machine without a graphics driver (see check-package.ps1).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Toolchain,
    [string]$Scratch = $env:TEMP,
    [string]$VulkanLoader
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# The environment is this console's, too: it gets it back as it was.
$before = [Environment]::GetEnvironmentVariables()
function Restore-Environment {
    foreach ($name in @([Environment]::GetEnvironmentVariables().Keys) + @($before.Keys)) { [Environment]::SetEnvironmentVariable($name, $before[$name]) }
}

function Invoke-Tool([string]$Program, [string[]]$Arguments) {
    & $Program @Arguments
    if ($LASTEXITCODE) { throw "$Program $($Arguments -join ' ') failed ($LASTEXITCODE)" }
}

$paths = $ExecutionContext.SessionState.Path
$Toolchain = $paths.GetUnresolvedProviderPathFromPSPath($Toolchain)
$Scratch = $paths.GetUnresolvedProviderPathFromPSPath($Scratch)
if ($VulkanLoader) { $VulkanLoader = $paths.GetUnresolvedProviderPathFromPSPath($VulkanLoader) }
if (-not (Test-Path "$Toolchain\installed.sha256")) { throw "$Toolchain has no tools: run toolchain.ps1 first" }
$git = Get-Command 'git.exe' -ErrorAction Ignore | Select-Object -First 1
if (-not $git) { throw 'git is not on PATH' }
Push-Location (Split-Path $PSScriptRoot)
try {
    foreach ($name in 'RUBYOPT', 'RUBYLIB', 'GEM_HOME', 'GEM_PATH', 'BUNDLE_GEMFILE') { Remove-Item "Env:$name" -ErrorAction Ignore }
    $system = Join-Path $env:SystemRoot 'System32'
    $env:MSYSTEM = 'UCRT64'
    $env:PATH = @("$Toolchain\ruby\bin", "$Toolchain\msys64\ucrt64\bin", "$Toolchain\msys64\usr\bin", "$Toolchain\node", "$Toolchain\python",
                  $system, $env:SystemRoot, (Split-Path $git.Source)) -join ';'
    $env:ProgramData = "$Toolchain\downloads" # where RubyInstaller writes a file for the whole PC
    $rake = @('-S', 'rake')
    $loader = "$Toolchain\ruby\bin\vulkan-1.dll"
    if ($VulkanLoader) { Copy-Item $VulkanLoader $loader }

    # The tests run on the extension that goes into the package.
    Invoke-Tool 'ruby.exe' ($rake + 'release_native', 'release_shaders')
    New-Item -ItemType Directory -Force 'build\citri-native' | Out-Null
    Copy-Item 'build\release-native\citri_museglimmer15_rx7900xtx.so' 'build\citri-native'
    Invoke-Tool 'ruby.exe' ($rake + 'run_tests')
    Invoke-Tool 'ruby.exe' ($rake + 'windows_release')
    $check = @{ Zip = "$PWD\build\release\citri-museglimmer15-windows-x64.zip"; Scratch = $Scratch; BuiltIn = "$PWD", $Toolchain }
    if ($VulkanLoader) { $check.VulkanLoader = $VulkanLoader }
    & "$PSScriptRoot\check-package.ps1" @check
    if ($LASTEXITCODE) { throw 'the package fails its checks' }
} finally {
    if ($VulkanLoader) { Remove-Item $loader -ErrorAction Ignore }
    Restore-Environment
    Pop-Location
}
