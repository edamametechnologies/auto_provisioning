#Requires -Version 5.1
<#
.SYNOPSIS
    EDAMAME Security app + EDAMAME Helper -- Windows silent install for MDM.

.DESCRIPTION
    Downloads the all-in-one installer edamame-windows-<version>-setup.exe (a
    WiX Burn bundle that installs the EDAMAME Helper MSI and provisions the
    EDAMAME Security MSIX machine-wide) from the edamame_security GitHub
    release, verifies its SHA-256 against the digest GitHub publishes for the
    asset (or -Sha256) and its Authenticode signature (O=EDAMAME TECHNOLOGIES
    SAS), and runs it with /quiet /norestart /log.

    This script installs the app only. Hub enrollment, the LLM provider,
    protection and locks can be set by a Group Policy or registry values and a
    secrets file (EDAMAME >= 2.0.2, docs/app-configuration.md). Npcap (packet
    capture) is not installed by the bundle; see docs/distribution.md.

    Idempotent: when the bundle's registry marker already shows the requested
    version the script exits 0 without downloading.

.PARAMETER Action       install (default) | uninstall   (EDAMAME_ACTION)
.PARAMETER Version      latest (default) or e.g. 2.0.1  (EDAMAME_VERSION)
.PARAMETER Sha256       expected SHA-256 of setup.exe   (EDAMAME_SHA256)
.PARAMETER GitHubToken  optional GitHub API token       (EDAMAME_GITHUB_TOKEN)

.NOTES
    Exit codes: 0 ok, 3010 ok but a reboot is required (passed through from
    the installer), 1 unexpected error, 2 invalid parameters, 3 unsupported
    platform, 4 download failed, 5 integrity check failed, 6 installer failed
    (the installer's own code is in the log).
    Log: %ProgramData%\EDAMAME\Provisioning\Logs\ (provisioning.log and the
    Burn log edamame-bundle-<version>.log). When that folder cannot be used
    (docs/security.md) the script says so and goes on without a log file.
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Unattended MDM script')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'MDM agents capture the host stream')]
[CmdletBinding()]
param(
    [string]$Action,
    [string]$Version,
    [string]$Sha256,
    [string]$GitHubToken
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$Repo        = 'edamametechnologies/edamame_security'
$SignerMatch = 'O=EDAMAME TECHNOLOGIES SAS'
$LogDir      = Join-Path $env:ProgramData 'EDAMAME\Provisioning\Logs'
$LogFile     = Join-Path $LogDir 'provisioning.log'
$script:LogReady = $false
$script:Notes = @()
$script:AdministratorSids = $null
# Written by the bundle's MSIX step (windows_bundle/install_msix.ps1).
$MarkerKey   = 'HKLM:\SOFTWARE\EDAMAME'
$MarkerValue = 'EdamameMsixInstalledVersion'

function Write-ProvLog([string]$Message) {
    $line = '{0} [edamame-app] {1}' -f (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'), $Message
    Write-Host $line
    if (-not $script:LogReady) { return }   # the log folder is not checked yet, or not usable
    try { Add-Content -Path $LogFile -Value $line -Encoding UTF8 } catch { Write-Verbose 'log file not writable' }
}
function Exit-WithCode([int]$Code, [string]$Message) {
    Write-ProvLog "ERROR: $Message"
    exit $Code
}
function Get-Setting([string]$Explicit, [string]$EnvName, [string]$Default = '') {
    if ($Explicit) { return $Explicit }
    $v = [Environment]::GetEnvironmentVariable($EnvName)
    if ($v) { return $v }
    return $Default
}

function Get-RestrictedAcl([switch]$File) {
    # SYSTEM and BUILTIN\Administrators only, nothing inherited from the
    # parent, owner Administrators.
    $kind = if ($File) { 'FileSecurity' } else { 'DirectorySecurity' }
    $inherit = if ($File) { 'None' } else { 'ContainerInherit,ObjectInherit' }
    $acl = New-Object "System.Security.AccessControl.$kind"
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
        $id = New-Object System.Security.Principal.SecurityIdentifier($sid)
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($id, 'FullControl', $inherit, 'None', 'Allow')
        $acl.AddAccessRule($rule)
    }
    $acl.SetOwner((New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')))
    return $acl
}

function Set-RestrictedAcl([string]$Path) {
    Set-Acl -LiteralPath $Path -AclObject (Get-RestrictedAcl -File:(Test-Path -LiteralPath $Path -PathType Leaf))
}

function New-RestrictedFolder([string]$Path) {
    # The folder has its owner and its access from the moment it exists, and
    # gets its name last: that fails when anything else already has the name.
    # PowerShell 7 has the first call in another class.
    $acl = Get-RestrictedAcl
    $new = "$Path.$([guid]::NewGuid().ToString('N'))"
    if ($PSVersionTable.PSVersion.Major -ge 6) { [IO.FileSystemAclExtensions]::Create((New-Object IO.DirectoryInfo($new)), $acl) }
    else { [IO.Directory]::CreateDirectory($new, $acl) | Out-Null }
    foreach ($wait in 200, 500, 0) {
        try { [IO.Directory]::Move($new, $Path); return }
        catch {
            # Tried again when access is denied (5) or something is in use (32):
            # a virus scanner can have the new folder open for a moment.
            if (-not $wait -or ($_.Exception.GetBaseException().HResult -band 0xFFFF) -notin 5, 32) {
                try { [IO.Directory]::Delete($new) } catch { Write-Verbose 'the new folder is in use' }
                throw
            }
        }
        Start-Sleep -Milliseconds $wait
    }
}

function Open-FolderHold([string]$Path) {
    # An open, empty file in a folder. While it is open Windows lets nobody
    # rename or delete the folder or make it a link, so the path stays this
    # folder. Windows deletes the file when it is closed or the script ends.
    $file = Join-Path $Path ".hold.$([guid]::NewGuid().ToString('N'))"
    return New-Object IO.FileStream($file, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None, 1, [IO.FileOptions]::DeleteOnClose)
}

function Get-OwnerSid([string]$Path) {
    return (Get-Acl -LiteralPath $Path).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
}

function Get-AdministratorSid {
    # This account and the direct members of Administrators. Read only when a
    # path belongs to neither SYSTEM nor Administrators, and once: accounts of
    # a domain can take time. A member that cannot be read is left out.
    if ($null -eq $script:AdministratorSids) {
        $sids = @([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
        try {
            $name = (New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')).Translate([Security.Principal.NTAccount]).Value.Split('\')[-1]
            $group = [ADSI]"WinNT://$env:COMPUTERNAME/$name,group"
            foreach ($member in @($group.psbase.Invoke('Members'))) {
                try {
                    $bytes = [byte[]]$member.GetType().InvokeMember('objectSid', 'GetProperty', $null, $member, $null)
                    $sids += (New-Object System.Security.Principal.SecurityIdentifier($bytes, 0)).Value
                } catch { Write-Verbose 'a member of Administrators cannot be read' }
            }
        } catch { Write-Verbose 'the members of Administrators cannot be read' }
        $script:AdministratorSids = $sids
    }
    return $script:AdministratorSids
}

function Get-PathProblem([string]$Path, [switch]$Folder, [switch]$InUse, [switch]$Present, [string]$Holds) {
    # Why a file or folder cannot be used and what to do, or ''. One that is
    # not there is no problem, except with -Present. The owner of a path can
    # always change its access, so it has to be SYSTEM, Administrators or an
    # administrator. -InUse: the service on this device already works with this
    # path, and an update goes on whoever the owner is.
    # Something else can have the name of a folder from one call to the next: a
    # folder is looked at several times, so that one which changes is found.
    # -Holds: a file that has to be in the folder at each look.
    foreach ($look in 1..$(if ($Folder) { 20 } else { 1 })) {
        $held = -not $Holds -or [IO.File]::Exists($Holds)
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
        if (-not $item) { return $(if ($Present) { "$Path cannot be created" } else { '' }) }
        $hardLink = $false
        try { $hardLink = -not $item.PSIsContainer -and $item.LinkType -eq 'HardLink' } catch { Write-Verbose 'gone, or not readable' }
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $hardLink) { return "$Path is a link. Check where it leads, delete the link, then run the script again" }
        if ($Folder -and -not $item.PSIsContainer) { return "$Path is not a folder. Check what it is, delete it, then run the script again" }
        if (-not $held) { return "$Path was exchanged while the script looked at it. Check what it is, then run the script again" }
        if ($InUse) { continue }
        $owner = 'not readable'
        try { $owner = Get-OwnerSid $Path } catch { if (-not $Present -and -not (Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue)) { return '' } }
        if ($owner -in @('S-1-5-18', 'S-1-5-32-544') -or $owner -in @(Get-AdministratorSid)) { continue }
        return "$Path belongs to an account that is not an administrator of this device (owner: $owner). If an administrator of your organization created it, run icacls `"$Path`" /setowner `"*S-1-5-32-544`" /T, then run the script again. Otherwise check what it holds and delete it, with the settings in it"
    }
    return ''
}

function Protect-Item([string]$Path, [switch]$Folder, [switch]$InUse) {
    # Gives a file or folder the restricted access and the owner
    # Administrators; a missing folder is created with both. Returns '' or why
    # the path cannot be used.
    $there = [bool](Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue)
    $problem = Get-PathProblem $Path -Folder:$Folder -InUse:$InUse
    if ($problem) { return $problem }
    if ($Folder -and $there) {
        # An empty folder is replaced: another program can still have it open.
        # This never deletes a folder that holds something.
        try { [IO.Directory]::Delete($Path); $there = $false } catch [IO.DirectoryNotFoundException] { $there = $false } catch { Write-Verbose 'not empty, or in use' }
    }
    $hold = $null
    try {
        # A folder that is not there, or not any more, is always created: when
        # something has taken the name since then, that is an error.
        if ($Folder -and -not $there) { New-RestrictedFolder $Path }
        elseif ($Folder -or (Test-Path -LiteralPath $Path)) {
            if ($Folder) {
                # The access is set by path. The open file keeps the path on
                # the folder that is looked at here.
                try { $hold = Open-FolderHold $Path } catch { if (-not $InUse) { throw } }
                $problem = Get-PathProblem $Path -Folder -InUse:$InUse -Present -Holds $(if ($hold) { $hold.Name } else { '' })
                if ($problem) { return $problem }
            }
            $owner = 'not readable'
            try { $owner = Get-OwnerSid $Path } catch { Write-Verbose 'the owner cannot be read' }
            Set-RestrictedAcl $Path
            if ($owner -notin @('S-1-5-18', 'S-1-5-32-544')) { $script:Notes += "$Path now belongs to Administrators (owner before: $owner)" }
        }
    } catch {
        if ($Folder -or (Test-Path -LiteralPath $Path)) { return "the access to $Path cannot be restricted ($($_.Exception.Message))" }
    } finally { if ($hold) { $hold.Dispose() } }
    # Looked at once more: what is written next goes there.
    return (Get-PathProblem $Path -Folder:$Folder -Present:$Folder)
}

function Initialize-Log([string[]]$Names, [switch]$InUse) {
    # The log folder and the log files of this run. Returns '' or why no log
    # file is written: the script goes on without one. A log file that is a
    # link, or not the machine's, is deleted and started again.
    $problem = Protect-Item $LogDir -Folder -InUse:$InUse
    if ($problem) { return $problem }
    try {
        foreach ($file in @(Get-ChildItem -LiteralPath $LogDir -Force)) {
            if (-not @($Names | Where-Object { $file.Name -like $_ })) { continue }
            if (Protect-Item $file.FullName -InUse:$InUse) {
                $file.Delete()
                $script:Notes += "$($file.FullName) was not a log file of this device and was deleted"
            }
        }
    } catch { return "$LogDir cannot be used ($($_.Exception.Message))" }
    return ''
}

function Initialize-LogFolder {
    # %ProgramData%\EDAMAME, Provisioning and Logs, from the top. This script
    # keeps nothing but its log there. Returns '' or why no log file is
    # written: the script goes on without one.
    $provisioning = Split-Path -Parent $LogDir
    foreach ($dir in @((Split-Path -Parent $provisioning), $provisioning)) {
        $problem = Protect-Item $dir -Folder
        if ($problem) { return $problem }
    }
    return (Initialize-Log 'provisioning.log', 'edamame-bundle-*')
}

if (-not [Environment]::Is64BitOperatingSystem) { Exit-WithCode 3 'EDAMAME Security is published for 64-bit Windows only' }
if (-not [Environment]::Is64BitProcess) {
    $ps64 = Join-Path $env:WINDIR 'sysnative\WindowsPowerShell\v1.0\powershell.exe'
    & $ps64 -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath @PSBoundParameters
    exit $LASTEXITCODE
}
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { Exit-WithCode 2 'run as SYSTEM or an elevated administrator' }
$logProblem = Initialize-LogFolder
$script:LogReady = -not $logProblem
foreach ($note in $Notes) { Write-ProvLog $note }
if ($logProblem) { Write-ProvLog "WARNING: no log file is written: $logProblem" }

$act = (Get-Setting -Explicit $Action -EnvName 'EDAMAME_ACTION' -Default 'install').ToLowerInvariant()
$ver = Get-Setting -Explicit $Version -EnvName 'EDAMAME_VERSION' -Default 'latest'
$sha = (Get-Setting -Explicit $Sha256 -EnvName 'EDAMAME_SHA256').ToLowerInvariant()
$tok = Get-Setting -Explicit $GitHubToken -EnvName 'EDAMAME_GITHUB_TOKEN'
if ($act -notin @('install', 'uninstall')) { Exit-WithCode 2 'Action must be install or uninstall' }
if ($ver -ne 'latest' -and $ver -notmatch '^[0-9]+(\.[0-9]+)*$') { Exit-WithCode 2 "Version must be 'latest' or e.g. 2.0.1" }
if ($sha -and $sha -notmatch '^[0-9a-f]{64}$') { Exit-WithCode 2 'Sha256 must be 64 hex characters' }
if ($sha -and $ver -eq 'latest') { Exit-WithCode 2 'Sha256 needs an exact Version' }

function Get-InstalledVersion {
    $item = Get-ItemProperty -Path $MarkerKey -Name $MarkerValue -ErrorAction SilentlyContinue
    if ($item) { return [string]$item.$MarkerValue }
    return ''
}

function Test-SameVersion([string]$Installed, [string]$Wanted) {
    # The marker holds the 4-part MSIX version (2.0.1.0); releases are 3-part.
    if (-not $Installed -or -not $Wanted) { return $false }
    $a = @($Installed.Split('.') + @('0', '0', '0', '0'))[0..3] -join '.'
    $b = @($Wanted.Split('.') + @('0', '0', '0', '0'))[0..3] -join '.'
    return $a -eq $b
}

function Get-BundleUninstallCommand {
    $roots = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
    foreach ($r in $roots) {
        foreach ($k in (Get-ChildItem -Path $r -ErrorAction SilentlyContinue)) {
            $p = Get-ItemProperty -Path $k.PSPath -ErrorAction SilentlyContinue
            $dn = $p.PSObject.Properties['DisplayName']
            $bu = $p.PSObject.Properties['BundleCachePath']
            if ($dn -and $dn.Value -eq 'EDAMAME Security' -and $bu) { return [string]$bu.Value }
        }
    }
    return $null
}

try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    if ($act -eq 'uninstall') {
        $bundle = Get-BundleUninstallCommand
        if (-not $bundle -or -not (Test-Path -LiteralPath $bundle)) { Write-ProvLog 'EDAMAME Security bundle not found; nothing to uninstall'; exit 0 }
        $uninstall = @('/uninstall', '/quiet', '/norestart')
        if ($script:LogReady) { $uninstall += @('/log', "`"$(Join-Path $LogDir 'edamame-bundle-uninstall.log')`"") }
        Write-ProvLog "Uninstalling with $bundle /uninstall /quiet /norestart"
        $p = Start-Process -FilePath $bundle -ArgumentList $uninstall -Wait -PassThru
        Write-ProvLog "Uninstaller exit code $($p.ExitCode)"
        if ($p.ExitCode -in @(0, 3010, 1641)) { exit $(if ($p.ExitCode -eq 0) { 0 } else { 3010 }) }
        Exit-WithCode 6 "uninstaller exited with $($p.ExitCode)"
    }

    $installed = Get-InstalledVersion
    Write-ProvLog "Installed: $(if ($installed) { $installed } else { 'none' }); requested: $ver"
    if ($ver -ne 'latest' -and (Test-SameVersion $installed $ver) -and -not $sha) {
        Write-ProvLog "Already at $installed"
        exit 0
    }

    if ($sha) {
        $target = $ver
        $expected = $sha
    } else {
        $headers = @{ 'Accept' = 'application/vnd.github+json'; 'User-Agent' = 'edamame-auto-provisioning' }
        if ($tok) { $headers['Authorization'] = "Bearer $tok" }
        $path = if ($ver -eq 'latest') { 'latest' } else { "tags/v$ver" }
        try { $rel = Invoke-RestMethod -UseBasicParsing -Headers $headers -Uri "https://api.github.com/repos/$Repo/releases/$path" }
        catch { Exit-WithCode 4 "GitHub API request failed for $Repo release $path ($($_.Exception.Message)); set EDAMAME_GITHUB_TOKEN, or pin -Version with -Sha256" }
        $target = ([string]$rel.tag_name).TrimStart('v')
        $assetName = "edamame-windows-$target-setup.exe"
        $asset = @($rel.assets | Where-Object { $_.name -eq $assetName })
        if ($asset.Count -ne 1) { Exit-WithCode 4 "release v$target has no asset $assetName" }
        $d = $asset[0].PSObject.Properties['digest']
        if (-not $d -or -not ([string]$d.Value).StartsWith('sha256:')) { Exit-WithCode 5 "GitHub publishes no SHA-256 digest for $assetName; pass -Sha256" }
        $expected = ([string]$d.Value).Substring(7).ToLowerInvariant()
    }
    if (Test-SameVersion $installed $target) {
        Write-ProvLog "Already at $installed"
        exit 0
    }

    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('edamame-' + [guid]::NewGuid().ToString('N'))
    New-RestrictedFolder $tmp
    try {
        $url = "https://github.com/$Repo/releases/download/v$target/edamame-windows-$target-setup.exe"
        $file = Join-Path $tmp "edamame-windows-$target-setup.exe"
        Write-ProvLog "Downloading $url"
        try { Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $file } catch { Exit-WithCode 4 "download failed: $url ($($_.Exception.Message))" }
        $got = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($got -ne $expected) { Exit-WithCode 5 "SHA-256 mismatch (got $got, expected $expected)" }
        $sig = Get-AuthenticodeSignature -LiteralPath $file
        if ($sig.Status -ne 'Valid') { Exit-WithCode 5 "Authenticode status $($sig.Status)" }
        if ($sig.SignerCertificate.Subject -notmatch [regex]::Escape($SignerMatch)) { Exit-WithCode 5 "unexpected signer $($sig.SignerCertificate.Subject)" }
        Write-ProvLog "Verified SHA-256 $got and signer $SignerMatch"

        $install = @('/quiet', '/norestart')
        $log = 'no log file'
        if ($script:LogReady) {
            $log = Join-Path $LogDir "edamame-bundle-$target.log"
            $install += @('/log', "`"$log`"")
        }
        Write-ProvLog "Running installer /quiet /norestart ($log)"
        $p = Start-Process -FilePath $file -ArgumentList $install -Wait -PassThru
        $code = $p.ExitCode
        Write-ProvLog "Installer exit code $code"
        switch ($code) {
            0 { Write-ProvLog "Done: EDAMAME Security $(Get-InstalledVersion)"; exit 0 }
            { $_ -in @(3010, 1641) } { Write-ProvLog 'Installed; a reboot is required'; exit 3010 }
            default { Exit-WithCode 6 "installer exited with $code ($log)" }
        }
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
} catch {
    Exit-WithCode 1 "unexpected error: $($_.Exception.Message)"
}
