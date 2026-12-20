# install-components.ps1 — installs the optional prerequisites the Hermes Light
# Setup.exe offers: Git for Windows and cua-driver.
#
# Runs elevated from HermesLight-Setup.nsi. Git installs here, because the
# machine-wide Program Files install needs this token and the silent switches
# keep it to one UAC prompt for the whole Setup.
#
# cua-driver is per-user by design: it lives in %LOCALAPPDATA%\Programs\Cua and
# upgrades through junctions under %USERPROFILE%\.cua-driver. Installing it from
# the elevated token would put it under whichever account answered the UAC
# prompt, so the work is dispatched into the interactive session: explorer.exe
# launches a .vbs wrapper (it only accepts a bare path, never an executable plus
# arguments), the wrapper starts the child hidden, and the child reports back
# through files the parent polls. If that dispatch never starts, the script
# falls back to installing under the signed-in user's profile from here and says
# so in the log.
#
# Every failure is a logged warning, never an abort: the app is already
# installed by the time this runs, and a missing component is surfaced inside
# the app.

param(
    [Parameter(Mandatory = $true)][ValidateSet('git', 'cua')][string]$Component,
    [Parameter(Mandatory = $true)][string]$PayloadDir,
    [Parameter(Mandatory = $true)][string]$LogPath,
    [string]$Version = '',
    [string]$Sha256 = '',
    [string]$AssetName = '',
    [ValidateSet('embedded', 'latest')][string]$Mode = 'embedded',
    # '1' reinstalls even when the same version is already on the machine, which
    # is how an administrator pins a component up or down on purpose.
    [string]$Force = '0',
    [string]$ContractPath = '',
    # Internal: set on the de-elevated child that does the per-user work.
    [switch]$Child,
    [string]$ResultPath = ''
)

$ErrorActionPreference = 'Stop'
$script:Failures = @()
$script:ForceInstall = ($Force -eq '1')

function Say([string]$Message) {
    $line = '[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $Message
    Write-Host $line
    try { Add-Content -LiteralPath $LogPath -Value $line -Encoding utf8 } catch { }
}

function Warn([string]$Message) {
    $script:Failures += $Message
    Say "WARNING: $Message"
}

function Get-Sha256([string]$Path) {
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function ConvertTo-VersionParts([string]$Text) {
    # "git version 2.56.1.windows.2" and "2.56.1.2" are the same build, and
    # "0.76.7" is simply three parts. Take the first token that starts with a
    # digit, keep its numeric segments only, and compare numbers from there.
    if (-not $Text) { return $null }
    $token = ([regex]::Match($Text, '\d[\w.\-]*')).Value
    if (-not $token) { return $null }
    $parts = @($token.Split('.') | Where-Object { $_ -match '^\d+$' } | ForEach-Object { [int]$_ })
    if ($parts.Count -eq 0) { return $null }
    return , $parts
}

function Compare-VersionParts($Left, $Right) {
    # 1 when Left is newer, -1 when older, 0 when the same build. Missing
    # segments count as zero, so 0.76 and 0.76.0 are the same version.
    if ($null -eq $Left -or $null -eq $Right) { return $null }
    $count = [Math]::Max($Left.Count, $Right.Count)
    for ($i = 0; $i -lt $count; $i++) {
        $l = if ($i -lt $Left.Count) { $Left[$i] } else { 0 }
        $r = if ($i -lt $Right.Count) { $Right[$i] } else { 0 }
        if ($l -gt $r) { return 1 }
        if ($l -lt $r) { return -1 }
    }
    return 0
}

function Get-PowerShellExe {
    # The Setup is a 32-bit NSIS stub, so this script runs under WOW64 and
    # System32 resolves to SysWOW64: a child started here is 32-bit too. The
    # vendor installer picks its release by PROCESSOR_ARCHITECTURE, which then
    # reads "x86" and it aborts with "unsupported Windows architecture: x86"
    # even though the machine is AMD64. Sysnative is the only 64-bit view of
    # System32 a 32-bit process has, so children run native from here.
    if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
        $native = Join-Path $env:SystemRoot 'Sysnative\WindowsPowerShell\v1.0\powershell.exe'
        if (Test-Path -LiteralPath $native) { return $native }
    }
    Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
}

function Invoke-PowerShellFile {
    param([string]$Script, [string]$ArgumentLine, [string]$LogFile)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = Get-PowerShellExe
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$Script`" $ArgumentLine"
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $process = [System.Diagnostics.Process]::Start($psi)
    $stdout = $process.StandardOutput.ReadToEnd()
    $stderr = $process.StandardError.ReadToEnd()
    $process.WaitForExit()
    if ($LogFile) {
        try { Add-Content -LiteralPath $LogFile -Value $stdout -Encoding utf8 } catch { }
        try { Add-Content -LiteralPath $LogFile -Value $stderr -Encoding utf8 } catch { }
    }
    return $process.ExitCode
}

function Invoke-CuaNative {
    # cua-driver prints an informational telemetry banner on STDERR on every
    # first-run/default invocation. Under $ErrorActionPreference='Stop', merging
    # that stream with 2>&1 turns the banner's ErrorRecord into a terminating
    # NativeCommandError, even though the exit code is 0 and stdout is valid JSON.
    # Launch via ProcessStartInfo so PowerShell never sees stderr as an error
    # stream, and keep stdout (the JSON) separate from stderr (the banner).
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string]$ArgumentLine = '',
        [int]$TimeoutMs = 120000
    )
    if (-not (Test-Path -LiteralPath $FilePath)) {
        return [pscustomobject]@{ ExitCode = -1; Output = ''; Error = "missing binary: $FilePath" }
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $ArgumentLine
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    try {
        $p = [System.Diagnostics.Process]::Start($psi)
    } catch {
        return [pscustomobject]@{ ExitCode = -1; Output = ''; Error = $_.Exception.Message }
    }
    # Drain stdout (manifest JSON, ~15KB) to EOF first; stderr is only the short
    # banner and fits its pipe buffer, so reading it after cannot deadlock. This
    # mirrors Invoke-PowerShellFile, which captures the vendor child the same way.
    $stdout = $p.StandardOutput.ReadToEnd()
    $stderr = $p.StandardError.ReadToEnd()
    if (-not $p.WaitForExit($TimeoutMs)) {
        try { $p.Kill() } catch { }
    }
    $code = $p.ExitCode
    try { $p.Dispose() } catch { }
    return [pscustomobject]@{ ExitCode = $code; Output = $stdout; Error = $stderr }
}

# ------------------------------------------------------------------------ git

function Get-InstalledGit {
    # What is actually on this machine, as the device shell will find it.
    $candidates = @()
    if ($env:ProgramFiles) { $candidates += (Join-Path $env:ProgramFiles 'Git\cmd\git.exe') }
    if (${env:ProgramFiles(x86)}) { $candidates += (Join-Path ${env:ProgramFiles(x86)} 'Git\cmd\git.exe') }
    $git = $candidates | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
    if (-not $git) {
        $cmd = Get-Command git.exe -ErrorAction SilentlyContinue
        if ($cmd) { $git = $cmd.Source }
    }
    if (-not $git) { return $null }
    $reported = (@(& $git --version) 2>&1) -join ' '
    $root = Split-Path (Split-Path $git -Parent) -Parent
    $bash = Join-Path $root 'bin\bash.exe'
    return [pscustomobject]@{
        Path = $git
        Reported = $reported
        Version = (ConvertTo-VersionParts $reported)
        Bash = (Test-Path -LiteralPath $bash)
        BashPath = $bash
    }
}

function Get-GitArchitecture {
    # The asset name encodes the architecture, so the machine picks the asset.
    if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { return 'arm64' }
    return 'x64'
}

function Get-LatestGitRelease {
    # Git for Windows publishes the installers as release assets with no
    # checksum sidecar: the hashes are a `Filename | SHA-256` table in the
    # release body. Read them from there, and treat a missing row as "no hash
    # published" rather than a failure, because Authenticode is the backstop.
    $headers = @{ 'User-Agent' = 'HermesLight-Setup'; 'Accept' = 'application/vnd.github+json' }
    $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/git-for-windows/git/releases/latest' -Headers $headers -UseBasicParsing -TimeoutSec 60
    $arch = Get-GitArchitecture
    $pattern = if ($arch -eq 'arm64') { '^Git-[\d.]+-arm64\.exe$' } else { '^Git-[\d.]+-64-bit\.exe$' }
    $asset = @($release.assets) | Where-Object { $_.name -match $pattern } | Select-Object -First 1
    if (-not $asset) {
        Warn "the current Git for Windows release ships no $arch installer"
        return $null
    }
    $sha = $null
    $row = [regex]::Match([string]$release.body, '(?m)^\s*' + [regex]::Escape([string]$asset.name) + '\s*\|\s*([0-9a-fA-F]{64})')
    if ($row.Success) { $sha = $row.Groups[1].Value.ToLowerInvariant() }
    return [pscustomobject]@{
        Tag = [string]$release.tag_name
        Version = (ConvertTo-VersionParts ([string]$release.tag_name))
        AssetName = [string]$asset.name
        Url = [string]$asset.browser_download_url
        Sha256 = $sha
    }
}

function Test-GitSignature([string]$Path) {
    # Pin the signer's subject, never a thumbprint: the certificate is
    # short-lived and timestamped, so the thumbprint changes every build.
    try {
        $sig = Get-AuthenticodeSignature -LiteralPath $Path
    } catch {
        Warn "could not read the signature of $Path`: $($_.Exception.Message)"
        return $false
    }
    if ($sig.Status -ne 'Valid') {
        Warn "the Git installer signature is $($sig.Status), not Valid"
        return $false
    }
    if ($sig.SignerCertificate.Subject -notmatch 'Johannes Schindelin') {
        Warn "the Git installer is signed by an unexpected publisher: $($sig.SignerCertificate.Subject)"
        return $false
    }
    Say 'Git installer signature verified'
    return $true
}

function Install-Git {
    # Reinstalling over a working copy costs ~40s and rewrites a machine-wide
    # installation for nothing. Only a missing or older copy is worth touching,
    # and a copy without bash.exe does not count as installed even at the same
    # version, because Git Bash is the only reason Hermes needs Git at all.
    # -Force skips that judgement, which is how an administrator pins a version.
    $local = Get-InstalledGit
    $remote = $null

    if ($Mode -eq 'latest') {
        Say 'resolving the current Git for Windows release'
        try {
            $remote = Get-LatestGitRelease
        } catch {
            Warn "could not query the Git for Windows releases: $($_.Exception.Message)"
        }
    }

    # Decide before downloading 75MB, not after.
    $target = if ($remote) { $remote.Version } else { ConvertTo-VersionParts $Version }
    $label = if ($remote) { "Git for Windows $($remote.Tag)" } else { "Git for Windows $Version" }
    if ($local -and $script:ForceInstall) {
        Say "force install requested; reinstalling over $($local.Reported)"
    } elseif ($local -and $null -ne $target) {
        $cmp = Compare-VersionParts $local.Version $target
        if ($null -ne $cmp -and $cmp -ge 0 -and $local.Bash) {
            Say "$($local.Reported) is already installed at $($local.Path) and not older than $label; skipping"
            return 0
        }
        if ($null -ne $cmp -and $cmp -ge 0 -and -not $local.Bash) {
            Say "$($local.Reported) is installed at $($local.Path) without bash.exe; reinstalling"
        } else {
            Say "$($local.Reported) is older than $target; upgrading"
        }
    }

    $exe = $null
    if ($remote) {
        $exe = Join-Path $env:TEMP $remote.AssetName
        $ProgressPreference = 'SilentlyContinue'
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }
        Say "downloading $($remote.Url)"
        try {
            Invoke-WebRequest -Uri $remote.Url -OutFile $exe -UseBasicParsing -TimeoutSec 1800
        } catch {
            Warn "could not download the Git installer: $($_.Exception.Message)"
            $exe = $null
        }
        if ($exe) {
            if ($remote.Sha256) {
                if ((Get-Sha256 $exe) -ne $remote.Sha256) {
                    Warn 'the downloaded Git installer does not match the published SHA-256'
                    $exe = $null
                }
            } else {
                Warn 'the release publishes no SHA-256 for this asset; relying on the signature'
            }
        }
        if ($exe -and -not (Test-GitSignature $exe)) { $exe = $null }
        if (-not $exe) { Warn 'falling back to the Git for Windows bundled in this Setup' }
    }

    if (-not $exe) {
        # Embedded payload, and the fallback for a download that did not verify.
        $exe = Join-Path $PayloadDir $AssetName
        if (-not (Test-Path -LiteralPath $exe)) {
            Warn "Git payload missing: $exe"
            return 1
        }
        if ($Sha256 -and (Get-Sha256 $exe) -ne $Sha256.ToLowerInvariant()) {
            Warn "Git payload hash mismatch for $AssetName"
            return 1
        }
    }

    Say "installing $label"
    $installerArgs = @(
        '/VERYSILENT', '/NORESTART', '/NOCANCEL', '/SP-',
        '/CLOSEAPPLICATIONS', '/RESTARTAPPLICATIONS',
        '/o:PathOption=Cmd'
    )
    $process = Start-Process -FilePath $exe -ArgumentList $installerArgs -Wait -PassThru
    Say "Git installer exit code $($process.ExitCode)"
    # 0 = success, 3010 = success but a reboot is pending.
    if ($process.ExitCode -ne 0 -and $process.ExitCode -ne 3010) {
        Warn "Git installer failed with exit code $($process.ExitCode)"
        return 1
    }

    $installed = Get-InstalledGit
    if (-not $installed) {
        Warn 'git.exe not found after a successful installer exit'
        return 1
    }
    Say "git detected: $($installed.Reported) ($($installed.Path))"
    if ($installed.Bash) {
        Say "bash detected: $($installed.BashPath)"
    } else {
        Warn "bash.exe not found under $($installed.Path); the device shell will stay unavailable"
    }
    return 0
}

# ------------------------------------------------------------------ cua-driver

function Get-MessagingDir {
    # Somewhere both sides of the elevation boundary can write. The elevated
    # process' %TEMP% is not it when UAC was answered by another administrator
    # account, and that mismatch is what made a healthy install look hung.
    if ($env:PUBLIC -and (Test-Path -LiteralPath $env:PUBLIC)) { return $env:PUBLIC }
    if ($env:ProgramData -and (Test-Path -LiteralPath $env:ProgramData)) { return $env:ProgramData }
    return $env:TEMP
}

function Get-InteractiveSession {
    # Which account owns the shell, and where its profile lives. Falls back to
    # this process' own identity when the owner cannot be read.
    $fallback = @{
        User = [string]$env:USERNAME
        ProfilePath = [string]$env:USERPROFILE
        LocalAppData = [string]$env:LOCALAPPDATA
    }
    try {
        $explorer = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='explorer.exe'" -ErrorAction Stop) |
            Select-Object -First 1
        if (-not $explorer) { return $fallback }
        $owner = Invoke-CimMethod -InputObject $explorer -MethodName GetOwner -ErrorAction Stop
        if ($owner.ReturnValue -ne 0 -or -not $owner.User) { return $fallback }
        $sid = Invoke-CimMethod -InputObject $explorer -MethodName GetOwnerSid -ErrorAction Stop
        if ($sid.ReturnValue -ne 0 -or -not $sid.Sid) { return $fallback }
        $key = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$($sid.Sid)"
        if (-not (Test-Path -LiteralPath $key)) { return $fallback }
        $path = [string](Get-ItemProperty -LiteralPath $key -ErrorAction Stop).ProfileImagePath
        if (-not $path -or -not (Test-Path -LiteralPath $path)) { return $fallback }
        $label = if ($owner.Domain) { '{0}\{1}' -f $owner.Domain, $owner.User } else { [string]$owner.User }
        return @{
            User = $label
            ProfilePath = $path
            LocalAppData = (Join-Path $path 'AppData\Local')
        }
    } catch {
        Say "could not read the signed-in user ($($_.Exception.Message)); assuming $($fallback.User)"
        return $fallback
    }
}

function Get-WrapperShellExe {
    # The wrapper is run by WScript through explorer, so its interpreter path is
    # resolved by a 64-bit process on x64 Windows. Embed the literal System32
    # path and never Sysnative: Sysnative exists only inside a 32-bit process, so
    # WScript fails with 80070002 ("cannot find the file specified").
    Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
}

function New-DispatchWrapper {
    # explorer.exe launches a bare path and nothing else: given an executable
    # plus arguments it opens a folder window and exits, which is exactly the
    # "nothing happens" the Setup used to show. So the child command line lives
    # in this wrapper. It is a .vbs, not a .cmd, because WSH can start the child
    # with no console window at all: a console would sit on screen for the whole
    # install and a user could close it mid-way.
    #
    # WSH reports failures as a modal dialog, which turns a broken hand-off into
    # something the user has to dismiss mid-install. Everything here therefore
    # checks before it runs and leaves the reason in <wrapper>.err for the
    # elevated parent to log, so the fallback path can take over quietly.
    param([string]$Path, [string]$ArgumentLine, [string]$Script, [hashtable]$Target)

    $shell = Get-WrapperShellExe
    $lines = @(
        "' Hermes Light: hands the cua-driver install to the signed-in user.",
        'Set sh = CreateObject("WScript.Shell")',
        'Set fso = CreateObject("Scripting.FileSystemObject")'
    )
    if ($Target -and $Target.ProfilePath -and ($Target.ProfilePath -ne $env:USERPROFILE)) {
        # UAC was answered by another administrator: aim the install at the
        # signed-in user's profile, not at the account holding this token.
        $lines += 'Set env = sh.Environment("Process")'
        $lines += ('env("USERPROFILE") = "{0}"' -f $Target.ProfilePath)
        if ($Target.LocalAppData) { $lines += ('env("LOCALAPPDATA") = "{0}"' -f $Target.LocalAppData) }
        $lines += ('env("APPDATA") = "{0}"' -f (Join-Path $Target.ProfilePath 'AppData\Roaming'))
    }
    # Fail into <wrapper>.err instead of a modal WSH dialog: the parent logs it
    # and installs from its own process, which is the designed fallback.
    $lines += 'If Not fso.FileExists("' + $shell + '") Then'
    $lines += '  fso.CreateTextFile(WScript.ScriptFullName & ".err", True).WriteLine "missing interpreter: ' + $shell + '"'
    $lines += '  WScript.Quit 2'
    $lines += 'End If'
    if ($Script) {
        $lines += 'If Not fso.FileExists("' + $Script + '") Then'
        $lines += '  fso.CreateTextFile(WScript.ScriptFullName & ".err", True).WriteLine "missing script: ' + $Script + '"'
        $lines += '  WScript.Quit 2'
        $lines += 'End If'
    }
    $command = '"{0}" {1}' -f $shell, $ArgumentLine
    $lines += ('command = "{0}"' -f $command.Replace('"', '""'))
    # 0 = hidden window, False = do not wait: the parent polls the result files.
    $lines += 'On Error Resume Next'
    $lines += 'sh.Run command, 0, False'
    $lines += 'If Err.Number <> 0 Then'
    $lines += '  fso.CreateTextFile(WScript.ScriptFullName & ".err", True).WriteLine "run failed: " & Err.Number & " " & Err.Description'
    $lines += '  WScript.Quit 3'
    $lines += 'End If'
    Set-Content -LiteralPath $Path -Value $lines -Encoding Default
}

function Resolve-CuaBinary {
    param([string]$ProfilePath)
    $locals = @()
    if ($ProfilePath) { $locals += (Join-Path $ProfilePath 'AppData\Local') }
    if ($env:LOCALAPPDATA) { $locals += $env:LOCALAPPDATA }
    $profiles = @()
    if ($ProfilePath) { $profiles += $ProfilePath }
    if ($env:USERPROFILE) { $profiles += $env:USERPROFILE }
    $candidates = @()
    foreach ($local in $locals) { $candidates += (Join-Path $local 'Programs\Cua\cua-driver\bin\cua-driver.exe') }
    foreach ($profile in $profiles) { $candidates += (Join-Path $profile '.cua-driver\packages\current\cua-driver.exe') }
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate)) { return $candidate }
    }
    $cmd = Get-Command cua-driver.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

function Get-CuaInstalled([string]$Binary) {
    # The driver that is actually resolvable, with the version its own manifest
    # reports. A binary that cannot answer `manifest` is either too old or a
    # half-finished install, and neither counts as installed.
    if (-not $Binary -or -not (Test-Path -LiteralPath $Binary)) { return $null }
    $r = Invoke-CuaNative -FilePath $Binary -ArgumentLine 'manifest'
    if ($r.ExitCode -ne 0) { return $null }
    try {
        $manifest = $r.Output | ConvertFrom-Json
    } catch {
        return $null
    }
    $reported = [string]$manifest.binary_version
    $version = ConvertTo-VersionParts $reported
    if ($null -eq $version) { return $null }
    return [pscustomobject]@{ Path = $Binary; Reported = $reported; Version = $version }
}

function Test-CuaContract([string]$Binary) {
    if (-not $Binary -or -not (Test-Path -LiteralPath $Binary)) {
        Warn 'cua-driver binary not found after install'
        return $false
    }
    $r = Invoke-CuaNative -FilePath $Binary -ArgumentLine 'manifest'
    if ($r.ExitCode -ne 0) {
        Warn "cua-driver manifest exited $($r.ExitCode)"
        return $false
    }
    try {
        $manifest = $r.Output | ConvertFrom-Json
    } catch {
        Warn "cua-driver manifest did not return JSON"
        return $false
    }
    $version = [string]$manifest.binary_version
    $versionMatch = [regex]::Match($version, '^v?(\d+)\.(\d+)\.(\d+)')
    if (-not $versionMatch.Success) {
        Warn "cua-driver manifest reports no semantic version ($version)"
        return $false
    }
    if (-not $manifest.mcp_invocation -or -not $manifest.mcp_invocation.args) {
        Warn 'cua-driver manifest carries no MCP launch command'
        return $false
    }
    if ($ContractPath -and (Test-Path -LiteralPath $ContractPath)) {
        $contract = Get-Content -LiteralPath $ContractPath -Raw | ConvertFrom-Json
        $have = @([int]$versionMatch.Groups[1].Value, [int]$versionMatch.Groups[2].Value, [int]$versionMatch.Groups[3].Value)
        $need = $contract.minVersion.Split('.') | ForEach-Object { [int]$_ }
        for ($i = 0; $i -lt 3; $i++) {
            if ($have[$i] -gt $need[$i]) { break }
            if ($have[$i] -lt $need[$i]) {
                Warn "cua-driver $version is older than the required $($contract.minVersion)"
                return $false
            }
        }
        $advertised = @{}
        foreach ($command in $manifest.subcommands) {
            if ($command.name) { $advertised[[string]$command.name] = @($command.args | ForEach-Object { [string]$_.name }) }
        }
        foreach ($command in $contract.args.PSObject.Properties) {
            foreach ($flag in $command.Value) {
                if ($advertised[$command.Name] -notcontains $flag) {
                    Warn "cua-driver $version manifest is missing $($command.Name) $flag"
                    return $false
                }
            }
        }
    }
    Say "cua-driver $version satisfies the Hermes contract"
    return $true
}

function Write-CuaResult([int]$ExitCode, [string]$Mode, [string]$Binary) {
    # The elevated parent polls this file. Every exit path has to produce it,
    # including the cheap failures: a child that returns without one leaves the
    # parent waiting out its whole 300s deadline on an install that already ended.
    if (-not $ResultPath) { return }
    $payload = @{ exitCode = $ExitCode; binary = $Binary; mode = $Mode } | ConvertTo-Json -Compress
    try {
        Set-Content -LiteralPath $ResultPath -Value $payload -Encoding utf8
    } catch {
        Say "could not write the result file: $($_.Exception.Message)"
    }
    Say "cua-driver result: $payload"
}

function Invoke-CuaChild([string]$ChildMode) {
    # De-elevated worker: a start marker the moment this runs (proof the
    # hand-off reached the interactive session) and a result when it ends,
    # whatever the end is.
    if ($ResultPath) {
        try {
            $stamp = '{0} pid={1} user={2} profile={3}' -f (Get-Date -Format 'HH:mm:ss'), $PID, $env:USERNAME, $env:USERPROFILE
            Set-Content -LiteralPath "$ResultPath.started" -Value $stamp -Encoding utf8
        } catch {
            Say "could not write the start marker: $($_.Exception.Message)"
        }
    }

    $exit = 1
    try {
        $exit = Invoke-CuaChildWork -ChildMode $ChildMode
    } catch {
        Say "the install failed: $($_.Exception.Message)"
        $exit = 1
    } finally {
        Write-CuaResult -ExitCode $exit -Mode $ChildMode -Binary (Resolve-CuaBinary)
    }
    return $exit
}

function Invoke-CuaChildWork([string]$ChildMode) {
    # This worker only resolves and runs the vendor installer. The skip / force /
    # contract decision lives in Install-Cua, which owns the profile context. Do
    # not add a second version guard here: two guards disagreed and made a
    # same-version broken-contract install impossible to force.
    $installer = $null
    if ($ChildMode -eq 'embedded') {
        $installer = Join-Path $PayloadDir 'cua-install.ps1'
        foreach ($required in @($AssetName, 'SHA256SUMS', "$AssetName.sigstore.json", 'cua-install.ps1', '_install-common.psm1')) {
            if (-not (Test-Path -LiteralPath (Join-Path $PayloadDir $required))) {
                Warn "cua-driver payload missing: $required"
                return 1
            }
        }
        if ($Sha256 -and (Get-Sha256 (Join-Path $PayloadDir $AssetName)) -ne $Sha256.ToLowerInvariant()) {
            Warn "cua-driver payload hash mismatch for $AssetName"
            return 1
        }
        # Belt and braces: the vendored install.ps1 also defaults its asset
        # directory to $PSScriptRoot, which is this payload directory, so the
        # install survives a hop that drops this process' environment.
        $env:CUA_DRIVER_LOCAL_ASSETS = $PayloadDir
        Say "installing cua-driver $Version from the embedded payload"
    } else {
        $installer = Join-Path $env:TEMP 'cua-install-latest.ps1'
        Say 'downloading the current cua-driver installer'
        try {
            Invoke-WebRequest -Uri 'https://cua.ai/driver/install.ps1' -OutFile $installer -UseBasicParsing
        } catch {
            Warn "could not download the cua-driver installer: $($_.Exception.Message)"
            return 1
        }
        Say 'installing the latest cua-driver from the network'
    }

    $release = if ($ChildMode -eq 'embedded') { $Version } else { 'latest' }
    $argumentLine = "-Release `"$release`" -NoConnect -NoTest -NoAutoStart"
    $exit = Invoke-PowerShellFile -Script $installer -ArgumentLine $argumentLine -LogFile $LogPath
    Say "cua-driver installer exit code $exit"
    return $exit
}

function Start-CuaDaemonBestEffort {
    # The vendor installer stops running drivers and, invoked with -NoAutoStart,
    # leaves the machine daemon down. The app's own MCP runtime does not need it,
    # but the CLI / device transport does, and `cua-driver status` stays red until
    # something starts it. The vendor re-registers the Highest autostart task, so
    # `kick` starts that exact wrapper in this session without a logoff.
    $exe = Resolve-CuaBinary
    if (-not $exe) { return }
    # Every call goes through Invoke-CuaNative: the telemetry banner on stderr
    # must not abort this under ErrorActionPreference=Stop.
    $status = Invoke-CuaNative -FilePath $exe -ArgumentLine 'status'
    if ($status.Output -match 'daemon is running') {
        Say 'cua-driver daemon already running'
        return
    }

    [void](Invoke-CuaNative -FilePath $exe -ArgumentLine 'autostart kick')
    Start-Sleep -Seconds 4
    $status = Invoke-CuaNative -FilePath $exe -ArgumentLine 'status'

    if ($status.Output -notmatch 'daemon is running') {
        # On a clean machine the Highest task does not exist: the vendor was run
        # with -NoAutoStart and only re-registers a task it already found. Create
        # it (this process is elevated), then kick again.
        [void](Invoke-CuaNative -FilePath $exe -ArgumentLine 'autostart enable')
        [void](Invoke-CuaNative -FilePath $exe -ArgumentLine 'autostart kick')
        Start-Sleep -Seconds 5
        $status = Invoke-CuaNative -FilePath $exe -ArgumentLine 'status'
    }

    if ($status.Output -match 'daemon is running') {
        Say 'cua-driver daemon started for this session'
    } else {
        Say "cua-driver daemon not up yet; a logon or 'cua-driver autostart kick' starts it"
    }
}

function Install-Cua {
    # The Setup is already elevated, and the vendor installer is a per-user,
    # xcopy-style install that lands in the signed-in profile. Running it directly
    # in this process is the path that actually works. The old
    # explorer -> VBS -> de-elevated child hand-off was silently dropped from a
    # High-IL process: explorer never launched the wrapper (no start marker, no
    # .err, just the 20s deadline), and the in-process fallback succeeded every
    # time. Being elevated also lets the vendor stop a wedged High-IL daemon,
    # which the de-elevated child could not. Do not reintroduce that dispatch.
    $session = Get-InteractiveSession
    Say ("signed-in user: {0} ({1})" -f $session.User, $session.ProfilePath)

    # Fast path: same or newer build already installed and its manifest satisfies
    # the contract. Force bypasses this so an administrator can pin up or down.
    if (-not $script:ForceInstall -and $Mode -eq 'embedded' -and $Version) {
        $present = Get-CuaInstalled (Resolve-CuaBinary -ProfilePath $session.ProfilePath)
        if ($present) {
            $cmp = Compare-VersionParts $present.Version (ConvertTo-VersionParts $Version)
            if ($null -ne $cmp -and $cmp -ge 0) {
                if (Test-CuaContract -Binary $present.Path) {
                    Say "cua-driver $($present.Reported) already installed and verified; nothing to do"
                    return 0
                }
                Say 'the installed cua-driver does not satisfy the contract; reinstalling'
            }
        }
    }

    # If UAC was answered by a different administrator, aim the per-user variables
    # at the signed-in profile so files, junctions and the user PATH land there.
    $switched = $false
    $saved = @{}
    if ($session.ProfilePath -and ($session.ProfilePath -ne $env:USERPROFILE) -and (Test-Path -LiteralPath $session.ProfilePath)) {
        foreach ($name in @('USERPROFILE', 'LOCALAPPDATA', 'APPDATA')) {
            $saved[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
        }
        $env:USERPROFILE = $session.ProfilePath
        $env:LOCALAPPDATA = $session.LocalAppData
        $env:APPDATA = (Join-Path $session.ProfilePath 'AppData\Roaming')
        $switched = $true
        Say "another administrator answered UAC; installing into $($session.ProfilePath)"
    }

    $exit = 1
    try {
        $exit = Invoke-CuaChildWork -ChildMode $Mode
    } catch {
        Say "the cua-driver install failed: $($_.Exception.Message)"
        $exit = 1
    } finally {
        if ($switched) {
            foreach ($name in $saved.Keys) {
                [Environment]::SetEnvironmentVariable($name, $saved[$name], 'Process')
            }
        }
    }

    $binary = Resolve-CuaBinary -ProfilePath $session.ProfilePath
    if ($exit -eq 0) {
        Start-CuaDaemonBestEffort
        if (Test-CuaContract -Binary $binary) {
            Say 'cua-driver installed and verified'
            return 0
        }
        Warn 'cua-driver installed but failed the contract check'
    }

    if ($Mode -eq 'latest') {
        Warn 'the latest cua-driver did not verify; falling back to the version bundled in this Setup'
        $exit = Invoke-CuaChildWork -ChildMode 'embedded'
        if ($exit -eq 0) {
            Start-CuaDaemonBestEffort
            $binary = Resolve-CuaBinary -ProfilePath $session.ProfilePath
            if (Test-CuaContract -Binary $binary) {
                Say 'cua-driver installed from the bundled payload and verified'
                return 0
            }
        }
    }

    Warn 'cua-driver could not be installed or verified; computer use will need a manual install'
    return 1
}

# --------------------------------------------------------------------- driver

Say "component=$Component mode=$Mode version=$Version payload=$PayloadDir"
$result = switch ($Component) {
    'git' { Install-Git }
    'cua' { Install-Cua }
}
if ($null -eq $result) { $result = 1 }
Say "component=$Component finished with $result"
exit $result
