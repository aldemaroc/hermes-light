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
# prompt, so the work is dispatched into the interactive session through
# explorer.exe and reports back with a result file. If that dispatch never
# answers, the script falls back to installing here and says so in the log.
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
    [string]$ContractPath = '',
    # Internal: set on the de-elevated child that does the per-user work.
    [switch]$Child,
    [string]$ResultPath = ''
)

$ErrorActionPreference = 'Stop'
$script:Failures = @()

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

function Get-PowerShellExe {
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

# ------------------------------------------------------------------------ git

function Install-Git {
    $exe = Join-Path $PayloadDir $AssetName
    if (-not (Test-Path -LiteralPath $exe)) {
        Warn "Git payload missing: $exe"
        return 1
    }
    if ($Sha256 -and (Get-Sha256 $exe) -ne $Sha256.ToLowerInvariant()) {
        Warn "Git payload hash mismatch for $AssetName"
        return 1
    }
    Say "installing Git for Windows $Version"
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

    $candidates = @()
    if ($env:ProgramFiles) { $candidates += (Join-Path $env:ProgramFiles 'Git\cmd\git.exe') }
    if (${env:ProgramFiles(x86)}) { $candidates += (Join-Path ${env:ProgramFiles(x86)} 'Git\cmd\git.exe') }
    $git = $candidates | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
    if (-not $git) {
        $cmd = Get-Command git.exe -ErrorAction SilentlyContinue
        if ($cmd) { $git = $cmd.Source }
    }
    if (-not $git) {
        Warn 'git.exe not found after a successful installer exit'
        return 1
    }
    $reported = (& $git --version) 2>&1
    Say "git detected: $reported ($git)"
    $root = Split-Path (Split-Path $git -Parent) -Parent
    $bash = Join-Path $root 'bin\bash.exe'
    if (Test-Path -LiteralPath $bash) {
        Say "bash detected: $bash"
    } else {
        Warn "bash.exe not found under $root; the device shell will stay unavailable"
    }
    return 0
}

# ------------------------------------------------------------------ cua-driver

function Resolve-CuaBinary {
    $candidates = @()
    if ($env:LOCALAPPDATA) { $candidates += (Join-Path $env:LOCALAPPDATA 'Programs\Cua\cua-driver\bin\cua-driver.exe') }
    if ($env:USERPROFILE) { $candidates += (Join-Path $env:USERPROFILE '.cua-driver\packages\current\cua-driver.exe') }
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    $cmd = Get-Command cua-driver.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

function Test-CuaContract([string]$Binary) {
    if (-not $Binary -or -not (Test-Path -LiteralPath $Binary)) {
        Warn 'cua-driver binary not found after install'
        return $false
    }
    $raw = & $Binary manifest 2>&1
    if ($LASTEXITCODE -ne 0) {
        Warn "cua-driver manifest exited $LASTEXITCODE"
        return $false
    }
    try {
        $manifest = ($raw -join "`n") | ConvertFrom-Json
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

function Invoke-CuaChild([string]$ChildMode) {
    # De-elevated worker. Installs the driver for the logged-on user and writes
    # a JSON result the elevated parent can read.
    $script = $null
    if ($ChildMode -eq 'embedded') {
        $script = Join-Path $PayloadDir 'cua-install.ps1'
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
        # The vendored install.ps1 is patched at build time to copy its assets
        # from here instead of downloading them.
        $env:CUA_DRIVER_LOCAL_ASSETS = $PayloadDir
        Say "installing cua-driver $Version from the embedded payload"
    } else {
        $script = Join-Path $env:TEMP 'cua-install-latest.ps1'
        Say 'downloading the current cua-driver installer'
        try {
            Invoke-WebRequest -Uri 'https://cua.ai/driver/install.ps1' -OutFile $script -UseBasicParsing
        } catch {
            Warn "could not download the cua-driver installer: $($_.Exception.Message)"
            return 1
        }
        Say 'installing the latest cua-driver from the network'
    }

    $release = if ($ChildMode -eq 'embedded') { $Version } else { 'latest' }
    $argumentLine = "-Release `"$release`" -NoConnect -NoTest -NoAutoStart"
    $exit = Invoke-PowerShellFile -Script $script -ArgumentLine $argumentLine -LogFile $LogPath
    Say "cua-driver installer exit code $exit"

    $binary = Resolve-CuaBinary
    $result = @{ exitCode = $exit; binary = $binary; mode = $ChildMode } | ConvertTo-Json -Compress
    try { Set-Content -LiteralPath $ResultPath -Value $result -Encoding utf8 } catch { }
    Say "cua-driver result: $result"
    return $exit
}

function Install-Cua {
    if ($Child) {
        return (Invoke-CuaChild -ChildMode $Mode)
    }

    $result = if ($ResultPath) { $ResultPath } else { Join-Path $env:TEMP 'HermesLight-cua-result.json' }
    Remove-Item -LiteralPath $result -ErrorAction SilentlyContinue

    $childArgs = @(
        '-Component', 'cua', '-Child',
        '-PayloadDir', "`"$PayloadDir`"",
        '-LogPath', "`"$LogPath`"",
        '-ResultPath', "`"$result`"",
        '-Mode', $Mode,
        '-Version', "`"$Version`"",
        '-Sha256', "`"$Sha256`"",
        '-AssetName', "`"$AssetName`"",
        '-ContractPath', "`"$ContractPath`""
    ) -join ' '

    Say 'dispatching the per-user cua-driver install into the interactive session'
    $dispatched = $false
    try {
        Start-Process -FilePath (Join-Path $env:WINDIR 'explorer.exe') `
            -ArgumentList "`"$(Get-PowerShellExe)`" $childArgs"
        $dispatched = $true
    } catch {
        Warn "could not dispatch the de-elevated install: $($_.Exception.Message)"
    }

    $installed = $Mode
    if ($dispatched) {
        # explorer.exe drops the child to the shell's integrity level and does
        # not hand back a handle, so progress is a result file the child writes.
        $deadline = (Get-Date).AddSeconds(300)
        $waited = 0
        while ((Get-Date) -lt $deadline -and -not (Test-Path -LiteralPath $result)) {
            Start-Sleep -Seconds 3
            $waited += 3
            if ($waited % 30 -eq 0) { Say "waiting for the per-user install (${waited}s)" }
        }
    }

    if (-not $dispatched -or -not (Test-Path -LiteralPath $result)) {
        Warn 'the de-elevated install did not report back; installing under this account instead'
        $exit = Invoke-CuaChild -ChildMode $Mode
        $installed = $Mode
    } else {
        $payload = Get-Content -LiteralPath $result -Raw | ConvertFrom-Json
        $exit = [int]$payload.exitCode
        Say "de-elevated install finished with exit code $exit"
    }

    $binary = Resolve-CuaBinary
    if ($exit -eq 0 -and (Test-CuaContract -Binary $binary)) {
        Say 'cua-driver installed and verified'
        return 0
    }

    if ($Mode -eq 'latest') {
        Warn 'the latest cua-driver did not verify; falling back to the version bundled in this Setup'
        $exit = Invoke-CuaChild -ChildMode 'embedded'
        $binary = Resolve-CuaBinary
        if ($exit -eq 0 -and (Test-CuaContract -Binary $binary)) {
            Say 'cua-driver installed from the bundled payload and verified'
            return 0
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
