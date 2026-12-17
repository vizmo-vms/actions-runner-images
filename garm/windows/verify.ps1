# Checks the image after provision.ps1 and a restart, with a fresh environment as a job would see it. Any missing tool
# fails the Packer build, so a broken image is never published.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine')
foreach ($name in 'RUSTUP_HOME', 'CARGO_HOME', 'VCPKG_INSTALLATION_ROOT', 'LIBCLANG_PATH') {
    Set-Item -Path "Env:$name" -Value ([Environment]::GetEnvironmentVariable($name, 'Machine'))
}

# Lets the command run to the end (so $LASTEXITCODE is set) and leaves stderr alone: under 5.1 with 'Stop', a
# redirected stderr line (rustup prints `info:` there) would throw.
function Assert-Tool([string]$Command, [string[]]$Arguments) {
    $output = & $Command @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Command $($Arguments -join ' ') exited with $LASTEXITCODE" }
    Write-Host "$Command`: $(@($output)[0])"
}

Assert-Tool pwsh @('-NoProfile', '-Command', '$PSVersionTable.PSVersion.ToString()')
Assert-Tool git @('--version')
Assert-Tool bash @('--version')
Assert-Tool python @('--version')
Assert-Tool dotnet @('--version')
Assert-Tool rustup @('--version')
Assert-Tool cargo @('--version')
Assert-Tool vcpkg @('version')
Assert-Tool perl @('-e', 'print $^V')
# The first perl on Path must be Strawberry's, not an MSYS one: OpenSSL's MSVC build needs a native Perl.
if ((Get-Command perl).Source -notlike 'C:\Strawberry\*') { throw "perl resolves to $((Get-Command perl).Source), not Strawberry Perl" }
# Python verifies TLS against the machine's Root store: a site under a root Windows fetches on demand must already pass.
Assert-Tool python @('-c', "import urllib.request; urllib.request.urlopen('https://huggingface.co', timeout=30); print('python tls: ok')")

$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$vs = & $vswhere -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if (-not $vs) { throw 'MSVC x64 tools are not installed' }
Write-Host "MSVC: $vs"
if (-not (Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10\bin\*\x64\rc.exe" -ErrorAction SilentlyContinue)) {
    throw 'the Windows SDK resource compiler (rc.exe) is missing'
}
if (-not (Test-Path "$env:LIBCLANG_PATH\libclang.dll")) { throw 'libclang.dll is not where LIBCLANG_PATH points' }
if (-not (Test-Path "$env:VCPKG_INSTALLATION_ROOT\installed\x64-windows\lib\avcodec.lib")) { throw 'the preinstalled FFmpeg is missing' }
foreach ($path in 'C:\actions-runner', 'C:\Users\runner', 'C:\Rust', 'C:\vcpkg') {
    if ((Get-MpPreference).ExclusionPath -notcontains $path) { throw "the Defender exclusion for $path is missing" }
}
$au = Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' -ErrorAction SilentlyContinue
if ($au.NoAutoUpdate -ne 1) { throw 'automatic Windows updates are not turned off' }
Write-Host 'verify: ok'
