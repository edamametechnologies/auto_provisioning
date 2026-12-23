#Requires -Version 5.1
<#
.SYNOPSIS
    EDAMAME with NinjaOne -- Windows (see docs/mdm/ninjaone.md).

.DESCRIPTION
    For the NinjaOne Automation Library: language PowerShell, Run as System.
    Reads the settings from NinjaOne custom fields, downloads the installer
    script of this repository at the commit pinned below, checks its SHA-256
    and runs it. The Hub PIN and the LLM key come from Secure custom fields,
    which NinjaOne serves only to scripts it runs from the Automation
    Library; they are never written to the output or to a command line.

    Custom fields:
      edamameuser         Hub account, user@domain
      edamamepin          Hub PIN                        [Secure]
      edamamedeviceid     device id suffix
      edamamellmprovider  portal | claude | openai | ollama | none
      edamamellmkey       Portal or provider API key     [Secure]
      edamamellmmodel     model name
      edamamellmbaseurl   Ollama URL or API base URL
      edamameagenticmode  analyze | auto | disabled
      edamameversion      latest or an exact version, e.g. 2.3.6 (must exist)

    Posture: every field is passed to the installer. App: the PIN and the key
    go to the secrets file the app's managed configuration reads; the other
    settings come from the policy registry key (docs/app-configuration.md).

    What a field without a value does. A field that cannot be read stops the
    script with exit code 9.
      Field               Posture                             App
      edamameuser,        both empty: the enrollment stays;   the PIN stays (the
      edamamepin          one empty: exit code 2              user is not read)
      edamamedeviceid     stays                               not read
      edamamellmprovider  provider, key, model and base URL   nothing (only none
                          stay, their fields are not used     has an effect)
      edamamellmkey       stays while the provider is the     the key stays
                          same; a new provider needs one
      edamamellmmodel,    with a provider set: stay while     not read
      edamamellmbaseurl   the provider is the same
      edamameagenticmode  with a provider set: analyze, on    not read
                          every run; without: stays
      edamameversion      the latest version is installed     the same
    To remove the LLM and its key: provider none (Posture: the mode becomes
    disabled). To remove the PIN and the key: uninstall. Nothing else does.

.PARAMETER Product  posture (default) | app        (first preset parameter)
.PARAMETER Action   install (default) | uninstall  (second preset parameter)

.NOTES
    Exit codes: those of the installer scripts (0 ok, 1 unexpected error,
    2 invalid parameters, 3 unsupported platform, 4 download failed,
    5 integrity check failed, 6 install failed, 7 configuration failed,
    8 service not started, 10 %ProgramData%\EDAMAME, or a file the scripts use
    in it, cannot be used: the output says why, docs/security.md what to do)
    and 9: a custom field could not be read, or edamameversion does not
    exist; nothing was downloaded or changed. 3010 (installed, restart
    required) becomes 0 with a line in the output: NinjaOne counts every exit
    code other than 0 as a failure.
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'NinjaOne shows the output of the script')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'internal helpers')]
[CmdletBinding()]
param(
    [string]$Product = 'posture',
    [string]$Action = 'install'
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# The installers this script runs. When they change: publish the new commit,
# then update the commit and the hashes together (tests/ninjaone_test.sh
# checks them).
$InstallerCommit = '3d0a18f14420258d75a63e6ce10478e13a366afb'
$InstallerBase   = "https://raw.githubusercontent.com/edamametechnologies/auto_provisioning/$InstallerCommit"
$Installers      = @{
    posture = @{
        Path   = 'scripts/windows/Install-EdamamePosture.ps1'
        Sha256 = '62a7afb23d3c2223c04f344cdc1198ea47643e6d6fe9319c80f54ace404c4dd3'
    }
    app     = @{
        Path   = 'scripts/windows/Install-EdamameApp.ps1'
        Sha256 = '1580211818420fdceb6571995b6081c2f40dd679a0c360326939596f779ed6cb'
    }
}
# What NinjaOne answers for a field it does not find.
$NoSuchField = 'Unable to find the specified field'
$SecretsDir = if ($env:ProgramData) { Join-Path $env:ProgramData 'EDAMAME\Managed' } else { '' }
$SecretsFile = if ($SecretsDir) { Join-Path $SecretsDir 'secrets.json' } else { '' }
$script:AppInstalled = $false
$script:Notes = @()
$script:AdministratorSids = $null

function Write-NinjaLog([string]$Message) {
    Write-Host ('{0} [edamame-ninjaone] {1}' -f (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'), $Message)
}
function Exit-WithCode([int]$Code, [string]$Message) {
    Write-NinjaLog "ERROR: $Message"
    exit $Code
}

function Test-Elevated {
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Read-NinjaField([string]$Name, [switch]$Secure) {
    # The value, or '' when the field has none. A field that cannot be read
    # stops the script: read as "no value", it would install another version
    # than the one the organization chose. The value itself never reaches the
    # output.
    $value = $null
    $failure = $null
    try {
        if ($Secure) { $value = Get-NinjaProperty -Name $Name -Type 'Secure' -ErrorAction Stop }
        else { $value = Get-NinjaProperty -Name $Name -ErrorAction Stop }
    } catch { $failure = [string]$_.Exception.Message }
    if ($value -is [System.Management.Automation.ErrorRecord]) { $failure = [string]$value.Exception.Message }
    $value = ([string]$value).TrimEnd("`r", "`n")
    $state = if ($value) { 'set' } else { 'not set' }
    if ("$failure $value".Contains($NoSuchField)) {
        # The version has to be readable: renamed, or without the Automations
        # permission, it must not become "the latest version".
        if ($Name -eq 'edamameversion') { Exit-WithCode 9 "custom field ${Name}: NinjaOne finds no such field for this script. Create it with the value latest or an exact version, or restore its name and its Automations permission; nothing was changed" }
        $value = ''
        $state = 'not set (no such field, or automations may not read it)'
    } elseif ($null -ne $failure) {
        Exit-WithCode 9 "custom field ${Name}: could not be read; nothing was changed"
    }
    if ($value -match '[\s\p{Cc}]') { Exit-WithCode 2 "custom field ${Name}: the value holds spaces or control characters" }
    if ($Name -eq 'edamameversion' -and -not $value) { $state = "$state, installing the latest version" }
    Write-NinjaLog "${Name}: $state"
    return $value
}

function Export-Setting([string]$Variable, [string]$Value) {
    # The environment of this process and of the installer it starts.
    if ($Value) { [Environment]::SetEnvironmentVariable($Variable, $Value) }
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

function Get-ServiceCommand([string]$Name) {
    # The command line of a registered service, or ''. Only administrators
    # can register one.
    $key = Get-ItemProperty -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Services\$Name" -ErrorAction SilentlyContinue
    if ($key -and $key.PSObject.Properties['ImagePath']) { return [string]$key.ImagePath }
    return ''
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

function Get-FolderProblem {
    # Why the secrets folder, or the one above it, cannot be used, or ''.
    foreach ($dir in @((Split-Path -Parent $SecretsDir), $SecretsDir)) {
        $problem = Get-PathProblem $dir -Folder -InUse:$script:AppInstalled
        if ($problem) { return $problem }
    }
    return ''
}

function Initialize-SecretsFolder {
    # %ProgramData%\EDAMAME, Managed and the secrets file, from the top. When
    # one cannot be used the script stops: an administrator has to look at it.
    $problem = Protect-Item (Split-Path -Parent $SecretsDir) -Folder -InUse:$script:AppInstalled
    if (-not $problem) { $problem = Protect-Item $SecretsDir -Folder -InUse:$script:AppInstalled }
    if (-not $problem) { $problem = Protect-Item $SecretsFile -InUse:$script:AppInstalled }
    foreach ($note in $script:Notes) { Write-NinjaLog $note }
    if ($problem) { Exit-WithCode 10 "No secret was written: $problem" }
}

function Remove-Leftover {
    # What a run that was killed left in the secrets directory: only files
    # with the name this script gives its temporary file.
    if (-not (Test-Path -LiteralPath $SecretsDir) -or (Get-FolderProblem)) { return }
    foreach ($item in @(Get-ChildItem -LiteralPath $SecretsDir -Force -ErrorAction SilentlyContinue)) {
        if (-not $item.PSIsContainer -and $item.Name -match '^\.secrets\.[0-9a-f]{32}$') {
            Remove-Item -LiteralPath $item.FullName -Force
            Write-NinjaLog 'Removed a temporary secrets file of an earlier run'
        }
    }
}

function Remove-SecretsFile([string]$Reason) {
    if (-not (Test-Path -LiteralPath $SecretsFile)) { return }
    $problem = Get-FolderProblem
    if ($problem) { Exit-WithCode 10 "$SecretsFile was not deleted: $problem" }
    try { Remove-Item -LiteralPath $SecretsFile -Force -ErrorAction Stop } catch { Exit-WithCode 7 "cannot delete $SecretsFile ($($_.Exception.GetType().Name))" }
    Write-NinjaLog "Removed ${SecretsFile}: $Reason"
}

function Read-SecretsFile {
    # The fields of the secrets file on the device, in their order. An error
    # text that quotes the file stays out of the output.
    $fields = [ordered]@{}
    if (-not (Test-Path -LiteralPath $SecretsFile)) { return $fields }
    $old = $null
    try {
        $text = [IO.File]::ReadAllText($SecretsFile).Trim()
        # A list of one object would come back as that object.
        if ($text.StartsWith('{')) { $old = ConvertFrom-Json -InputObject $text }
    } catch { $old = $null }
    if ($old -isnot [System.Management.Automation.PSCustomObject]) { Exit-WithCode 7 "$SecretsFile is not a JSON object, so its secrets cannot be kept. It was left as it is: correct or delete it, then run the script again" }
    foreach ($p in $old.PSObject.Properties) { $fields[$p.Name] = $p.Value }
    return $fields
}

function Update-SecretsFile([string]$HubPin, [string]$LlmKey, [bool]$RemoveKey) {
    # An empty value keeps the one on the device.
    if (-not $HubPin -and -not $LlmKey -and -not ($RemoveKey -and (Test-Path -LiteralPath $SecretsFile))) { return }
    Initialize-SecretsFolder
    $doc = Read-SecretsFile
    if ($HubPin) { $doc['hub_pin'] = $HubPin }
    if ($LlmKey) { $doc['llm_api_key'] = $LlmKey }
    if ($RemoveKey) { $doc.Remove('llm_api_key') }
    if (-not @($doc.Values | Where-Object { $null -ne $_ })) {
        Remove-SecretsFile 'it held no other secret'
        return
    }
    $new = Join-Path $SecretsDir ('.secrets.' + [guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllText($new, (ConvertTo-Json $doc), (New-Object System.Text.UTF8Encoding($false)))
        Set-RestrictedAcl $new
        Move-Item -LiteralPath $new -Destination $SecretsFile -Force
    } catch {
        Exit-WithCode 7 "cannot write $SecretsFile ($($_.Exception.GetType().Name))"
    } finally {
        Remove-Item -LiteralPath $new -Force -ErrorAction SilentlyContinue
    }
    Write-NinjaLog "Wrote $SecretsFile"
}

function Save-Installer([string]$Url, [string]$Path) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    foreach ($try in 1..3) {
        try {
            Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $Path
            return
        } catch {
            if ($try -eq 3) { throw }
            Start-Sleep -Seconds 5
        }
    }
}

function Invoke-Installer([string]$Path) {
    $powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    & $powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $Path | Out-Host
    return $LASTEXITCODE
}

function Invoke-Main([string]$What, [string]$Act) {
    # Returns the exit code of the script.
    # A preset parameter can come in as an empty text.
    $what = if ($What) { $What.ToLowerInvariant() } else { 'posture' }
    $act = if ($Act) { $Act.ToLowerInvariant() } else { 'install' }
    if ($what -notin @('posture', 'app')) { Exit-WithCode 2 'Product must be posture or app' }
    if ($act -notin @('install', 'uninstall')) { Exit-WithCode 2 'Action must be install or uninstall' }
    if (-not (Test-Elevated)) { Exit-WithCode 2 'run as System' }
    # The custom fields decide: a setting left in the environment of the
    # machine would reach the installer although the output says "not set".
    foreach ($n in 'USER', 'DOMAIN', 'PIN', 'PIN_FILE', 'DEVICE_ID', 'VERSION', 'LLM_PROVIDER', 'LLM_API_KEY', 'LLM_API_KEY_FILE', 'LLM_MODEL', 'LLM_BASE_URL', 'AGENTIC_MODE') {
        Remove-Item -LiteralPath "env:EDAMAME_$n" -ErrorAction SilentlyContinue
    }
    [Environment]::SetEnvironmentVariable('EDAMAME_ACTION', $act)
    if ($what -eq 'app') {
        # The app's helper reads the secrets file: a device that has it keeps
        # its file, whoever the owner is.
        $script:AppInstalled = [bool](Get-ServiceCommand 'edamame_helper')
        Remove-Leftover
    }

    if ($act -eq 'install') {
        if (-not (Get-Command -Name Get-NinjaProperty -ErrorAction SilentlyContinue)) { Exit-WithCode 2 'Get-NinjaProperty not found: run this script as a NinjaOne automation, on a device whose NinjaOne agent is up to date' }
        Export-Setting 'EDAMAME_VERSION' (Read-NinjaField 'edamameversion')
        $hubPin = Read-NinjaField 'edamamepin' -Secure
        $llmKey = Read-NinjaField 'edamamellmkey' -Secure
        $provider = Read-NinjaField 'edamamellmprovider'
        if ($what -eq 'app') {
            if ($provider -eq 'none') {
                Write-NinjaLog 'edamamellmprovider is none: the LLM key is removed from the device'
                $llmKey = ''
            }
            Update-SecretsFile -HubPin $hubPin -LlmKey $llmKey -RemoveKey ($provider -eq 'none')
        } else {
            Export-Setting 'EDAMAME_USER' (Read-NinjaField 'edamameuser')
            Export-Setting 'EDAMAME_PIN' $hubPin
            Export-Setting 'EDAMAME_DEVICE_ID' (Read-NinjaField 'edamamedeviceid')
            Export-Setting 'EDAMAME_LLM_PROVIDER' $provider
            Export-Setting 'EDAMAME_LLM_API_KEY' $llmKey
            Export-Setting 'EDAMAME_LLM_MODEL' (Read-NinjaField 'edamamellmmodel')
            Export-Setting 'EDAMAME_LLM_BASE_URL' (Read-NinjaField 'edamamellmbaseurl')
            $mode = Read-NinjaField 'edamameagenticmode'
            if ($provider -eq 'none') {
                # The installer refuses a mode other than disabled without a
                # provider; none has to work whatever the mode field inherits.
                if ($mode -in @('analyze', 'auto')) { Write-NinjaLog "edamamellmprovider is none: the mode is disabled, not $mode" }
                $mode = 'disabled'
                foreach ($n in 'EDAMAME_LLM_API_KEY', 'EDAMAME_LLM_MODEL', 'EDAMAME_LLM_BASE_URL') { Remove-Item -LiteralPath "env:$n" -ErrorAction SilentlyContinue }
            }
            Export-Setting 'EDAMAME_AGENTIC_MODE' $mode
        }
    }

    $installer = $Installers[$what]
    $url = "$InstallerBase/$($installer.Path)"
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('edamame-ninjaone-' + [guid]::NewGuid().ToString('N'))
    New-RestrictedFolder $tmp
    try {
        $file = Join-Path $tmp (Split-Path -Leaf $installer.Path)
        try { Save-Installer $url $file } catch { Exit-WithCode 4 "download failed: $url ($($_.Exception.Message))" }
        $got = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($got -ne $installer.Sha256) { Exit-WithCode 5 "SHA-256 mismatch for $($installer.Path) (got $got, expected $($installer.Sha256))" }
        Write-NinjaLog "Running $($installer.Path) ($act)"
        $code = Invoke-Installer $file
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    Write-NinjaLog "Installer exit code $code"
    if ($what -eq 'app' -and $act -eq 'uninstall' -and $code -in @(0, 3010)) { Remove-SecretsFile 'the app is removed' }
    if ($code -eq 3010) {
        Write-NinjaLog 'RESTART REQUIRED: the change is complete after the next restart of Windows'
        return 0
    }
    return $code
}

# Test hook: with EDAMAME_PROVISIONING_LIB=1 dot-sourcing loads the functions
# without running anything (tests/ninjaone_test.ps1).
if ($env:EDAMAME_PROVISIONING_LIB -eq '1') { return }

try { exit (Invoke-Main -What $Product -Act $Action) } catch { Exit-WithCode 1 "unexpected error: $($_.Exception.Message)" }
