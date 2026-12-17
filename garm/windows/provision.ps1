# Installs what Windows jobs expect into the image GARM's `windows` scale set boots. Packer runs it as an
# administrator on a stock Windows Server 2025 VM, then generalises and captures the VM (windows.pkr.hcl).
#
# GARM's Azure provider does not run `pre_install_scripts` on Windows, so unlike the Linux pools nothing is installed
# at boot: everything a job needs is baked in here. GARM itself downloads, registers and starts the runner, as the
# local administrator `runner`, when the VM boots.
#
# Windows PowerShell 5.1 runs this, so it must not use PowerShell 7 syntax.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Set-StrictMode -Version Latest

# 7.7 ships no MSI; 7.6 is the LTS line.
$PowerShellVersion = '7.6.11'
$GitVersion = '2.56.1.2'
$GitTag = 'v2.56.1.windows.2'
$PythonVersion = '3.14.11'
$StrawberryPerlVersion = '5.42.3.1'
$StrawberryPerlTag = 'SP_54231_64bit'
# GitHub's digest of the release's MSI (the MSI carries no Authenticode signature to check instead).
$StrawberryPerlSha256 = 'B0ADBD4F1B3FC0A91B96CDFF647CABCB6D3DD4BF05D9EE6F4F4FB76913AC57CD'
$DotnetChannel = '10.0'
$VcpkgTag = '2026.10.16'
# The FFmpeg ports engage-terminal's Windows job installs. Building them into the image turns that job's 30-minute
# `vcpkg install` into a no-op; a job that asks for other ports still builds them itself.
$VcpkgPreinstall = @('ffmpeg[core,avcodec,avformat,swscale]:x64-windows')

$Downloads = 'C:\image-build'
New-Item -ItemType Directory -Force $Downloads | Out-Null

function Write-Phase([string]$Message) { Write-Host "provision: $([int]((Get-Date) - $script:Started).TotalSeconds)s $Message" }
$script:Started = Get-Date

function Invoke-Download([string]$Url, [string]$Name) {
    $path = Join-Path $Downloads $Name
    for ($attempt = 1; ; $attempt++) {
        try { Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $path; return $path }
        catch { if ($attempt -ge 5) { throw }; Start-Sleep -Seconds (5 * $attempt) }
    }
}

# Refuses an installer that is not Authenticode-signed by the expected publisher.
function Get-SignedInstaller([string]$Url, [string]$Name, [string]$Publisher) {
    $path = Invoke-Download $Url $Name
    $signature = Get-AuthenticodeSignature $path
    $signer = if ($signature.SignerCertificate) { $signature.SignerCertificate.GetNameInfo('SimpleName', $false) } else { '(unsigned)' }
    if ($signature.Status -ne 'Valid' -or $signer -cne $Publisher) {
        throw "${Name}: signature $($signature.Status), signed by $signer, expected $Publisher"
    }
    return $path
}

function Invoke-Installer([string]$Path, [string[]]$Arguments) {
    $process = Start-Process -FilePath $Path -ArgumentList $Arguments -Wait -PassThru
    # 3010: installed, restart required. Packer restarts the VM after this script.
    if ($process.ExitCode -ne 0 -and $process.ExitCode -ne 3010) { throw "$Path exited with $($process.ExitCode)" }
}

function Add-MachinePath([string]$Directory) {
    $current = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    if (($current -split ';') -notcontains $Directory) {
        [Environment]::SetEnvironmentVariable('Path', "$Directory;$current", 'Machine')
    }
    $env:Path = "$Directory;$env:Path"
}

function Set-MachineVariable([string]$Name, [string]$Value) {
    [Environment]::SetEnvironmentVariable($Name, $Value, 'Machine')
    Set-Item -Path "Env:$Name" -Value $Value
}

Write-Phase 'start'

# A runner VM lives for one job and is deleted after it. Real-time scanning of every compiler output file roughly
# doubles a Rust or C++ build, so the directories builds write to are excluded (the job workspace, the runner user's
# profile with its temp, cargo and dotnet tool directories, the toolchains). Windows Update would download and install
# in the middle of a job; the image is rebuilt monthly from the patched marketplace image instead.
$DefenderExclusions = @('C:\actions-runner', 'C:\Users\runner', 'C:\Rust', 'C:\vcpkg')
Add-MpPreference -ExclusionPath $DefenderExclusions
# Through policy: Windows' Update Medic service re-enables a disabled wuauserv at the next boot.
$WindowsUpdatePolicy = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
New-Item -Path $WindowsUpdatePolicy -Force | Out-Null
Set-ItemProperty -Path $WindowsUpdatePolicy -Name NoAutoUpdate -Value 1 -Type DWord
# Every root Microsoft trusts, in the machine's Root store. A fresh Windows image holds only a few and fetches the rest
# when Windows itself first builds a chain to one; Python, OpenSSL and other tools read the store as it is, so they
# refuse sites such as Hugging Face (Amazon Root CA 1) until Windows happens to have fetched that root.
$rootsSst = Join-Path $env:TEMP 'roots.sst'
& certutil.exe -generateSSTFromWU $rootsSst | Out-Null
if ($LASTEXITCODE -ne 0) { throw "certutil -generateSSTFromWU exited with $LASTEXITCODE" }
$imported = Get-ChildItem -Path $rootsSst | Import-Certificate -CertStoreLocation Cert:\LocalMachine\Root
Write-Host "trusted roots: $(@($imported).Count) imported"
Remove-Item $rootsSst
# Cargo target directories and vcpkg build trees go deeper than 260 characters.
Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' -Name LongPathsEnabled -Value 1 -Type DWord

Write-Phase 'PowerShell 7'
$msi = Get-SignedInstaller "https://github.com/PowerShell/PowerShell/releases/download/v$PowerShellVersion/PowerShell-$PowerShellVersion-win-x64.msi" 'pwsh.msi' 'Microsoft Corporation'
Invoke-Installer 'msiexec.exe' @('/i', "`"$msi`"", '/qn', '/norestart', 'ADD_PATH=1', 'USE_MU=0', 'ENABLE_MU=0', 'ENABLE_PSREMOTING=0')
Add-MachinePath 'C:\Program Files\PowerShell\7'

Write-Phase 'Git'
$git = Get-SignedInstaller "https://github.com/git-for-windows/git/releases/download/$GitTag/Git-$GitVersion-64-bit.exe" 'git.exe' 'Johannes Schindelin'
Invoke-Installer $git @('/VERYSILENT', '/NORESTART', '/NOCANCEL', '/SP-', '/SUPPRESSMSGBOXES', '/o:PathOption=Cmd')
Add-MachinePath 'C:\Program Files\Git\cmd'
# `shell: bash` steps, as on GitHub's hosted images. actions/cache also uses this GNU tar.
Add-MachinePath 'C:\Program Files\Git\bin'
& git config --system core.longpaths true

# A native Windows Perl, as on GitHub's hosted images: OpenSSL's build runs `perl Configure` (engage-terminal's SQLCipher
# builds OpenSSL from source), and OpenSSL does not support Git's MSYS Perl for MSVC builds. The MSI puts
# C:\Strawberry\perl\bin, perl\site\bin and c\bin on the machine Path.
Write-Phase 'Strawberry Perl'
$perl = Invoke-Download "https://github.com/StrawberryPerl/Perl-Dist-Strawberry/releases/download/$StrawberryPerlTag/strawberry-perl-$StrawberryPerlVersion-64bit.msi" 'strawberry-perl.msi'
if ((Get-FileHash -Algorithm SHA256 $perl).Hash -ne $StrawberryPerlSha256) { throw 'the Strawberry Perl MSI does not match its pinned SHA-256' }
Invoke-Installer 'msiexec.exe' @('/i', "`"$perl`"", '/qn', '/norestart')
$env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine')

Write-Phase 'Python'
$python = Get-SignedInstaller "https://www.python.org/ftp/python/$PythonVersion/python-$PythonVersion-amd64.exe" 'python.exe' 'Python Software Foundation'
Invoke-Installer $python @('/quiet', 'InstallAllUsers=1', 'PrependPath=1', 'Include_test=0', 'Include_launcher=1')
$pythonDir = "C:\Program Files\Python$($PythonVersion.Split('.')[0])$($PythonVersion.Split('.')[1])"
Add-MachinePath "$pythonDir\Scripts"
Add-MachinePath $pythonDir

Write-Phase 'Visual Studio Build Tools (MSVC, Windows SDK)'
$vs = Get-SignedInstaller 'https://aka.ms/vs/17/release/vs_buildtools.exe' 'vs_buildtools.exe' 'Microsoft Corporation'
Invoke-Installer $vs @(
    '--quiet', '--wait', '--norestart', '--nocache',
    '--add', 'Microsoft.VisualStudio.Workload.VCTools',
    '--add', 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64',
    '--add', 'Microsoft.VisualStudio.Component.Windows11SDK.26100',
    # Clang and libclang.dll: bindgen in -sys crates (ffmpeg-sys-next) needs libclang.
    '--add', 'Microsoft.VisualStudio.Component.VC.Llvm.Clang',
    '--includeRecommended'
)

$vsPath = & "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe" -products * -latest -property installationPath
Set-MachineVariable 'LIBCLANG_PATH' "$vsPath\VC\Tools\Llvm\x64\bin"

Write-Phase '.NET SDK'
$dotnetInstall = Get-SignedInstaller 'https://dot.net/v1/dotnet-install.ps1' 'dotnet-install.ps1' 'Microsoft Corporation'
& $dotnetInstall -Channel $DotnetChannel -InstallDir 'C:\Program Files\dotnet' -NoPath
Add-MachinePath 'C:\Program Files\dotnet'
Set-MachineVariable 'DOTNET_CLI_TELEMETRY_OPTOUT' '1'
Set-MachineVariable 'DOTNET_NOLOGO' '1'

Write-Phase 'Rust (rustup; jobs install the toolchain their rust-toolchain.toml pins)'
Set-MachineVariable 'RUSTUP_HOME' 'C:\Rust\.rustup'
Set-MachineVariable 'CARGO_HOME' 'C:\Rust\.cargo'
$rustupUrl = 'https://static.rust-lang.org/rustup/dist/x86_64-pc-windows-msvc/rustup-init.exe'
$rustup = Invoke-Download $rustupUrl 'rustup-init.exe'
# Read from a file: the server sends it as binary, which Windows PowerShell 5.1 returns as bytes, not text.
$expected = ((Get-Content -Raw (Invoke-Download "$rustupUrl.sha256" 'rustup-init.sha256')) -split '\s+')[0]
if ((Get-FileHash -Algorithm SHA256 $rustup).Hash -ne $expected) { throw 'rustup-init.exe does not match its published SHA-256' }
Invoke-Installer $rustup @('-y', '--no-modify-path', '--profile', 'minimal', '--default-toolchain', 'stable')
Add-MachinePath 'C:\Rust\.cargo\bin'

Write-Phase 'vcpkg'
& git clone --quiet --depth 1 --branch $VcpkgTag https://github.com/microsoft/vcpkg.git C:\vcpkg
if ($LASTEXITCODE) { throw "git clone vcpkg exited with $LASTEXITCODE" }
& C:\vcpkg\bootstrap-vcpkg.bat -disableMetrics
if ($LASTEXITCODE) { throw "bootstrap-vcpkg exited with $LASTEXITCODE" }
# The name GitHub's hosted images use, which workflows already read.
Set-MachineVariable 'VCPKG_INSTALLATION_ROOT' 'C:\vcpkg'
Add-MachinePath 'C:\vcpkg'
& C:\vcpkg\vcpkg.exe install @VcpkgPreinstall --triplet x64-windows --clean-after-build
if ($LASTEXITCODE) { throw "vcpkg install exited with $LASTEXITCODE" }
Remove-Item -Recurse -Force C:\vcpkg\downloads, C:\vcpkg\buildtrees, C:\vcpkg\packages -ErrorAction SilentlyContinue

Write-Phase 'clean up'
Remove-Item -Recurse -Force $Downloads
Write-Phase 'done'
