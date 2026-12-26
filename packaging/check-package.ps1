<#
  Checks the portable package the way someone who just downloaded it uses it:
  in a folder whose name has spaces, an accent, a character of another script
  and those that cmd.exe reads in its own way, with only Windows' own programs on PATH and settings for
  another Ruby around. It needs no graphics card. Exits with 1 if any check
  fails.

  .\check-package.ps1 -Zip FILE [-Scratch DIR] [-BuiltIn DIR,...] [-VulkanLoader FILE]

  -BuiltIn       directories whose names must not be in any file, such as those
                 where the package was built
  -VulkanLoader  a vulkan-1.dll for a machine without a graphics driver, put
                 into the unpacked copy only
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Zip,
    [string]$Scratch = $env:TEMP,
    [string[]]$BuiltIn = @(),
    [string]$VulkanLoader
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$system = Join-Path $env:SystemRoot 'System32'
$script:failures = 0

function Assert-That([string]$What, [bool]$Holds, [string]$Detail = '') {
    if ($Holds) { Write-Host "ok    $What" } else { $script:failures++; Write-Host "FAIL  $What  $Detail" }
}

# Runs a program and returns its exit code and everything it printed.
function Invoke-Captured([string]$Program, [string[]]$Arguments) {
    $before = $ErrorActionPreference
    $ErrorActionPreference = 'Continue' # what a program writes to stderr is no error of this script
    try { $text = (& $Program @Arguments 2>&1 | ForEach-Object { "$_" }) -join "`n" } finally { $ErrorActionPreference = $before }
    [pscustomobject]@{ Code = $LASTEXITCODE; Text = $text }
}

$folder = Join-Path ([IO.Path]::GetFullPath($Scratch)) ('Citri test {0} & {1} 100% x^y' -f [char]0xF1, [char]0x8A9E)
$unpacked = Join-Path ([IO.Path]::GetFullPath($Scratch)) 'citri-test' # tar does not take every name
foreach ($old in $folder, $unpacked) { if (Test-Path -LiteralPath $old) { Remove-Item -LiteralPath $old -Recurse -Force } }
New-Item -ItemType Directory $unpacked | Out-Null
& "$system\tar.exe" -xf $Zip -C $unpacked
if ($LASTEXITCODE) { throw "cannot unpack $Zip" }
Move-Item -LiteralPath $unpacked $folder
$root = Join-Path $folder 'citri-museglimmer15-windows-x64'
Assert-That 'one folder, with a fixed name' (((Get-ChildItem -LiteralPath $folder).Name -join ',') -eq 'citri-museglimmer15-windows-x64')
$entries = if (Test-Path -LiteralPath $root) { (Get-ChildItem -LiteralPath $root).Name | Sort-Object } else { @() }
Assert-That 'its contents' (($entries -join ',') -eq 'check.cmd,citri.cmd,core,CREDITS.txt,engine,licenses,README.txt,ruby,start.cmd') ($entries -join ',')

# Names of the machine that built it. findstr reads binary files too.
$words = @($BuiltIn) + @($env:USERPROFILE) | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\'); $_.TrimEnd('\') -replace '\\', '/' } | Sort-Object -Unique
Push-Location -LiteralPath $folder
try {
    foreach ($word in $words) {
        $found = @(& "$system\findstr.exe" /S /M /I /L "/C:$word" '*' 2>$null)
        Assert-That "no file names $word" ($found.Count -eq 0) (($found | Select-Object -First 3) -join ', ')
    }
} finally { Pop-Location }

# licenses\README.txt says which text is for which part.
$index = if (Test-Path -LiteralPath "$root\licenses\README.txt") { Get-Content -LiteralPath "$root\licenses\README.txt" -Raw } else { '' }
$named = @([regex]::Matches($index, '[\w.+-]+\.txt') | ForEach-Object { $_.Value } | Where-Object { $_ -notin 'CREDITS.txt' } | Sort-Object -Unique)
$texts = @(Get-ChildItem -LiteralPath "$root\licenses" | Where-Object { $_.Name -ne 'README.txt' -and $_.Length -gt 200 } | ForEach-Object { $_.Name } | Sort-Object)
Assert-That 'the licenses that licenses\README.txt names, and no others' ($named.Count -gt 20 -and -not (Compare-Object $named $texts)) (@(Compare-Object $named $texts | ForEach-Object { "$($_.SideIndicator)$($_.InputObject)" }) -join ', ')

# Neither a loader of the machine that built it, which would run instead of the
# graphics driver's, nor RubyInstaller's start-up file, which looks for MSYS2.
$beside = @(Get-ChildItem -LiteralPath "$root\ruby\bin" -ErrorAction Ignore | ForEach-Object { $_.Name } | Sort-Object)
Assert-That 'only Ruby is beside ruby.exe' (($beside -join ',') -match '^ruby\.exe,ruby_builtin_dlls,x64-ucrt-ruby\d+\.dll$') ($beside -join ',')
Assert-That 'Ruby does not look for MSYS2' (-not (Test-Path "$root\ruby\lib\ruby\*\rubygems\defaults\operating_system.rb"))
$readme = if (Test-Path -LiteralPath "$root\README.txt") { Get-Content -LiteralPath "$root\README.txt" -Raw } else { '' }
Assert-That 'README.txt gives the version and the commit' ($readme -match 'v0\.3\.6-windows\.\d+' -and $readme -match '\b[0-9a-f]{40}\b')

if ($VulkanLoader) { Copy-Item $VulkanLoader "$root\ruby\bin\vulkan-1.dll" }
$models = Join-Path $folder 'models'
$settings = @{ PATH = "$system;$env:SystemRoot"; RUBYOPT = '-rno-such-library'; RUBYLIB = 'C:\none'; GEM_HOME = 'C:\none'; GEM_PATH = 'C:\none'; HF_HOME = $models; HF_HUB_CACHE = $null; CITRI_CORE_LIB = $null }
$before = @{}
foreach ($name in $settings.Keys) { $before[$name] = [Environment]::GetEnvironmentVariable($name); [Environment]::SetEnvironmentVariable($name, $settings[$name]) }
try {
    $help = Invoke-Captured "$root\citri.cmd" @('--help')
    Assert-That 'citri.cmd --help lists the engine''s options' ($help.Code -eq 0 -and $help.Text -match '--context-size') "exit $($help.Code): $($help.Text)"
    $other = Invoke-Captured "$root\citri.cmd" @('--gpu', '99', '--listen', '18099')
    Assert-That 'a card that is not there is refused' ($other.Code -eq 1 -and $other.Text -match 'needs a Radeon RX 7900 XTX') "exit $($other.Code): $($other.Text)"
    Assert-That 'and nothing is downloaded for it' (-not (Test-Path -LiteralPath $models))
    $key = (& "$system\cmd.exe" /c 'pause < NUL') -join ''
    # As a double-click does it, but with nobody to press a key.
    Set-Content -LiteralPath "$folder\try.cmd" '@"%~dp0citri-museglimmer15-windows-x64\start.cmd" --gpu 99 < NUL' -Encoding ascii
    $started = Invoke-Captured "$folder\try.cmd" @()
    Assert-That 'start.cmd keeps its window open after an error' ($started.Text -match 'needs a Radeon RX 7900 XTX' -and $started.Text.Contains($key.Trim())) $started.Text
    foreach ($way in @(), @('soak'), @('speed')) {
        $checks = Invoke-Captured "$root\check.cmd" ($way + '18098')
        Assert-That "check.cmd $way looks for a server" ($checks.Code -eq 1 -and $checks.Text -match '^no server at http://127\.0\.0\.1:18098: ') "exit $($checks.Code): $($checks.Text)"
    }
    # Without citri.cmd, which takes them away.
    foreach ($name in 'RUBYOPT', 'RUBYLIB', 'GEM_HOME', 'GEM_PATH') { [Environment]::SetEnvironmentVariable($name, $null) }
    $trust = 'roots = OpenSSL::X509::Certificate.load(File.binread(Citri::HFCache.certificates_file)); exit(Citri::HFCache.trusted.verify(roots.find { |one| one.not_after > Time.now }))'
    $trusts = Invoke-Captured "$root\ruby\bin\ruby.exe" @('-I', "$root\core\lib", '-r', 'citri/hf_cache', '-e', $trust)
    Assert-That 'it trusts the certificates that Ruby comes with' ($trusts.Code -eq 0) $trusts.Text
    $env:CITRI_CORE_LIB = "$root\core\lib"
    $page = Invoke-Captured "$root\ruby\bin\ruby.exe" @("$PSScriptRoot\serve-page.rb")
    Assert-That 'the server gives the chat page and answers /health' ($page.Code -eq 0) $page.Text
} finally {
    foreach ($name in $before.Keys) { [Environment]::SetEnvironmentVariable($name, $before[$name]) }
}
Remove-Item -LiteralPath $folder -Recurse -Force
if ($script:failures) { Write-Host "$script:failures checks failed"; exit 1 }
Write-Host 'The package is fine'
