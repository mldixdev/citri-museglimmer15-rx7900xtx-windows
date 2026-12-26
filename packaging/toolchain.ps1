<#
  Puts the tools of toolchain.txt into a directory: Ruby in ruby\, Node.js in
  node\, Python in python\, and GCC, CMake, Ninja, glslc and make in msys64\.
  Each download must have the SHA-256 that the list gives, or nothing is
  installed. Nothing outside the directory changes.

  .\toolchain.ps1 -Destination D:\citri-tools
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Destination,
    [string]$List
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$ProgressPreference = 'SilentlyContinue'
$system = Join-Path $env:SystemRoot 'System32'
# Windows PowerShell has no $PSScriptRoot yet in the parameters' defaults.
if (-not $List) { $List = Join-Path $PSScriptRoot 'toolchain.txt' }

# The environment is this console's, too: it gets it back as it was.
$before = [Environment]::GetEnvironmentVariables()
function Restore-Environment {
    foreach ($name in @([Environment]::GetEnvironmentVariables().Keys) + @($before.Keys)) { [Environment]::SetEnvironmentVariable($name, $before[$name]) }
}

function Invoke-Tool([string]$Program, [string[]]$Arguments) {
    & $Program @Arguments
    if ($LASTEXITCODE) { throw "$Program failed ($LASTEXITCODE)" }
}

$Destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination)
$stamp = Join-Path $Destination 'installed.sha256'
$wanted = (Get-FileHash $List -Algorithm SHA256).Hash
if ((Test-Path $stamp) -and (Get-Content $stamp) -eq $wanted) { Write-Host "Ready: $Destination"; return }
$started = Join-Path $Destination 'installing' # until everything is in place
foreach ($name in 'ruby', 'node', 'python', 'msys64') {
    $there = Join-Path $Destination $name
    if (-not (Test-Path $there)) { continue }
    if (-not (Test-Path $started)) { throw "$there is there from another list: choose an empty directory" }
    Remove-Item $there -Recurse -Force
}

$downloads = Join-Path $Destination 'downloads'
New-Item -ItemType Directory -Force $downloads | Out-Null
$files = @(Get-Content $List | Where-Object { $_ -match '^([0-9a-f]{64})  (https://\S+)$' } | ForEach-Object {
    [pscustomobject]@{ Sha = $Matches[1]; Url = $Matches[2]; Path = Join-Path $downloads ($Matches[2] -split '/')[-1] }
})
function Test-Download($File) { (Test-Path -LiteralPath $File.Path) -and (Get-FileHash -LiteralPath $File.Path -Algorithm SHA256).Hash -eq $File.Sha }

# Those of a run that was cut short are downloaded again.
$missing = @($files | Where-Object { -not (Test-Download $_) })
if ($missing.Count) {
    Write-Host "Downloading $($missing.Count) files"
    $config = Join-Path $downloads 'curl.txt'
    $missing | ForEach-Object { "url = `"$($_.Url)`"", "output = `"$($_.Path -replace '\\', '/')`"" } | Set-Content $config -Encoding ascii
    Invoke-Tool "$system\curl.exe" @('--fail', '--silent', '--show-error', '--location', '--retry', '5', '--parallel', '--parallel-max', '8', '--config', $config)
}
foreach ($file in $missing) {
    if (-not (Test-Download $file)) { throw "$($file.Url) does not have the SHA-256 $($file.Sha): nothing is installed" }
}

Set-Content $started 'packaging\toolchain.ps1 has not finished here'
try {
    Write-Host 'Installing Ruby, Node.js and Python'
    foreach ($name in 'ruby', 'node') {
        $archive = @($files | Where-Object Path -Like "*\$name*-x64.*")[0].Path
        Invoke-Tool "$system\tar.exe" @('-xf', $archive, '-C', $Destination)
        Rename-Item "$Destination\$([IO.Path]::GetFileNameWithoutExtension($archive))" $name
    }
    New-Item -ItemType Directory "$Destination\python" | Out-Null
    $archive = @($files | Where-Object Path -Like '*\python*.nupkg')[0].Path
    Invoke-Tool "$system\tar.exe" @('-xf', $archive, '-C', "$Destination\python", '--strip-components', '1', 'tools/*')
    $gems = @($files | Where-Object Path -Like '*.gem').Path
    foreach ($name in 'RUBYOPT', 'RUBYLIB', 'GEM_HOME', 'GEM_PATH') { Remove-Item "Env:$name" -ErrorAction Ignore }
    $env:ProgramData = $downloads # where RubyInstaller writes a file for the whole PC
    Invoke-Tool "$Destination\ruby\bin\ruby.exe" (@("$Destination\ruby\bin\gem", 'install', '--local', '--ignore-dependencies', '--no-document') + $gems)

    Write-Host 'Installing MSYS2 and its packages'
    Invoke-Tool "$system\tar.exe" @('-xf', @($files | Where-Object Path -Like '*msys2-base*')[0].Path, '-C', $Destination)
    $env:MSYSTEM = 'UCRT64'
    $env:CHERE_INVOKING = '1'
    $bash = "$Destination\msys64\usr\bin\bash.exe"
    Invoke-Tool $bash @('-lc', 'true') # its first start sets up the directory
    # No repositories and no signatures: the list's hashes say what these files are.
    Set-Content "$downloads\pacman.conf" "[options]`nArchitecture = auto`nSigLevel = Never`nLocalFileSigLevel = Never" -Encoding ascii
    Push-Location $downloads
    $packages = @($files | Where-Object Path -Like '*.pkg.tar.zst' | ForEach-Object { "./$(Split-Path $_.Path -Leaf)" }) -join ' '
    try { Invoke-Tool $bash @('-lc', "pacman --config pacman.conf -U --noconfirm --noprogressbar --needed $packages") } finally { Pop-Location }
} finally { Restore-Environment }

Set-Content $stamp $wanted
Remove-Item $started
& "$Destination\msys64\ucrt64\bin\gcc.exe" --version | Select-Object -First 1
& "$Destination\msys64\ucrt64\bin\glslc.exe" --version | Select-Object -First 1
& "$Destination\ruby\bin\ruby.exe" --version
& "$Destination\node\node.exe" --version
& "$Destination\python\python.exe" --version
Write-Host "Ready: $Destination"
