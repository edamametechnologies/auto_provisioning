#Requires -Version 5.1
# Unit tests for scripts/ninjaone/Invoke-EdamameNinjaOne.ps1 with a stub
# Get-NinjaProperty and a stub installer: field reading, what the installer
# receives, the secrets file, exit codes. Needs no network and no elevation;
# runs on any system with PowerShell (the access lists, the owner of a path,
# the administrators, the app's service and the start of powershell.exe are
# stubs, so they are not covered here).
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'test output')]
param()

$ErrorActionPreference = 'Stop'
$script:Fails = 0
function Test-Case([string]$Label, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host "ok:   $Label" } else { $script:Fails++; Write-Host "FAIL: $Label $Detail" }
}

foreach ($n in @(Get-ChildItem env: | Where-Object { $_.Name -like 'EDAMAME_*' })) { Remove-Item "env:$($n.Name)" }
$env:EDAMAME_PROVISIONING_LIB = '1'
. (Join-Path $PSScriptRoot '../scripts/ninjaone/Invoke-EdamameNinjaOne.ps1')
Remove-Item env:EDAMAME_PROVISIONING_LIB

$Work = Join-Path ([IO.Path]::GetTempPath()) ('edamame-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $Work | Out-Null
$SecretsDir = Join-Path (Join-Path $Work 'EDAMAME') 'Managed'
$SecretsFile = Join-Path $SecretsDir 'secrets.json'
$Secrets = $SecretsFile
$Stub = Join-Path $Work 'installer.ps1'
Set-Content -LiteralPath $Stub -Value '# stub'
$StubSha = (Get-FileHash -LiteralPath $Stub -Algorithm SHA256).Hash.ToLowerInvariant()
$Pin = '246810'
$Key = 'edm_test_key_1234567890'

function Exit-WithCode([int]$Code, [string]$Message) { throw "EXIT $Code $Message" }
function Test-Elevated { return $script:Elevated }
function Set-RestrictedAcl([string]$Path) {
    if ($script:Owners[$Path] -eq 'FIXED') { throw 'not permitted' }
    $script:Owners.Remove($Path)
    $script:Acls += $Path
}
function New-RestrictedFolder([string]$Path) {
    New-Item -ItemType Directory -Path $Path | Out-Null
    $script:Owners.Remove($Path)
    $script:Made += $Path
    if ($script:Exchange -eq $Path) {
        # Another account puts a link in the place of the folder.
        Move-Item -LiteralPath $Path -Destination "$Work/moved"
        New-Item -ItemType Directory -Path "$Work/target" | Out-Null
        New-Item -ItemType SymbolicLink -Path $Path -Target "$Work/target" | Out-Null
    }
}
function Get-OwnerSid([string]$Path) { if ($script:Owners.ContainsKey($Path) -and $script:Owners[$Path] -ne 'FIXED') { return $script:Owners[$Path] } return 'S-1-5-32-544' }
function Get-AdministratorSid { return $Admin }
function Get-ServiceCommand([string]$Name) { if ($Name -eq 'edamame_helper') { return $script:Helper } return '' }
function Get-NinjaProperty {
    [CmdletBinding()]
    param([string[]]$Name, [string]$Type)
    $script:Reads += "$($Name[0]):$Type"
    if ($script:Broken -contains $Name[0]) {
        if ($script:BrokenAsObject) { return (New-Object System.Management.Automation.ErrorRecord((New-Object System.Exception("agent $Key not reachable")), 'x', 'NotSpecified', $null)) }
        throw "agent $Key not reachable"
    }
    if (-not $script:Fields.ContainsKey($Name[0])) { Write-Error 'Unable to find the specified field.'; return }
    return $script:Fields[$Name[0]]
}
$SaveInstaller = ${function:Save-Installer}
function Save-Installer([string]$Url, [string]$Path) {
    $script:Url = $Url
    if ($script:FetchFails) { throw 'no network' }
    $script:FetchedIntoRestricted = $script:Made -contains (Split-Path -Parent $Path)
    Copy-Item -LiteralPath $Stub -Destination $Path
}
function Invoke-Installer([string]$Path) {
    $script:Installer = $Path
    $script:Received = @{}
    foreach ($e in @(Get-ChildItem env: | Where-Object { $_.Name -like 'EDAMAME_*' })) { $script:Received[$e.Name] = $e.Value }
    return $script:StubCode
}

function Invoke-Case([hashtable]$Fields, [string]$What = 'posture', [string]$Act = 'install', [int]$StubCode = 0, [hashtable]$Environment = @{}) {
    # Runs Invoke-Main; sets $script:Code and $script:Output.
    foreach ($n in @(Get-ChildItem env: | Where-Object { $_.Name -like 'EDAMAME_*' })) { Remove-Item "env:$($n.Name)" }
    foreach ($n in $Environment.Keys) { [Environment]::SetEnvironmentVariable($n, $Environment[$n]) }
    $script:Fields = $Fields
    if (-not $Fields.ContainsKey('edamameversion')) { $Fields['edamameversion'] = $null }
    if ($Fields['edamameversion'] -eq 'MISSING') { $Fields.Remove('edamameversion') }
    $script:Url = $null
    $script:StubCode = $StubCode
    $script:Reads = @()
    $script:Installer = $null
    $script:Received = $null
    $script:Acls = @()
    $script:Made = @()
    $script:Notes = @()
    $script:FetchedIntoRestricted = $false
    $script:Code = $null
    $lines = @()
    try {
        foreach ($o in @(Invoke-Main -What $What -Act $Act 6>&1)) {
            if ($o -is [int] -and $null -eq $script:Code) { $script:Code = $o }
            elseif ($o -is [System.Management.Automation.InformationRecord]) { $lines += [string]$o }
            else { throw "unexpected output object: $o" }  # the script exits with this output
        }
    } catch {
        $lines += $_.Exception.Message
        if ($_.Exception.Message -match '^EXIT (\d+) ') { $script:Code = [int]$Matches[1] } else { $script:Code = -1 }
    }
    $script:Output = $lines -join "`n"
}
function Test-NoSecret([string]$Label) {
    Test-Case "${Label}: no secret in the output" (-not ($script:Output.Contains($Pin) -or $script:Output.Contains($Key)))
}

$script:Elevated = $true
$script:FetchFails = $false
$script:Broken = @()
$script:BrokenAsObject = $false
$script:Owners = @{}
$script:Helper = ''
$script:Exchange = ''
$User = 'S-1-5-21-1-2-3-1001'      # an account that is not an administrator
$Admin = 'S-1-5-21-1-2-3-1000'     # a direct member of Administrators
$Pinned = @{ posture = $Installers.posture.Sha256; app = $Installers.app.Sha256 }
$Installers.posture.Sha256 = $StubSha
$Installers.app.Sha256 = $StubSha

try {
    $all = @{
        edamameuser = 'fleet@example.com'; edamamepin = $Pin; edamamedeviceid = 'web-01'; edamamellmprovider = 'portal'
        edamamellmkey = $Key; edamamellmmodel = 'some-model'; edamamellmbaseurl = 'https://llm.example.com/v1'
        edamameagenticmode = 'auto'; edamameversion = '2.4.0'
    }
    $names = @{
        EDAMAME_USER = 'edamameuser'; EDAMAME_PIN = 'edamamepin'; EDAMAME_DEVICE_ID = 'edamamedeviceid'
        EDAMAME_LLM_PROVIDER = 'edamamellmprovider'; EDAMAME_LLM_API_KEY = 'edamamellmkey'; EDAMAME_LLM_MODEL = 'edamamellmmodel'
        EDAMAME_LLM_BASE_URL = 'edamamellmbaseurl'; EDAMAME_AGENTIC_MODE = 'edamameagenticmode'; EDAMAME_VERSION = 'edamameversion'
    }

    Invoke-Case $all
    Test-Case 'posture -> 0' ($Code -eq 0) $Output
    foreach ($n in $names.Keys) { Test-Case "posture: $n" ($Received[$n] -eq $all[$names[$n]]) }
    Test-Case 'posture: action' ($Received['EDAMAME_ACTION'] -eq 'install')
    Test-Case 'posture: installer and commit' ($Url -match "/$InstallerCommit/scripts/windows/Install-EdamamePosture\.ps1$") $Url
    Test-Case 'posture: secrets are read as Secure' (($Reads -contains 'edamamepin:Secure') -and ($Reads -contains 'edamamellmkey:Secure'))
    Test-Case 'posture: no app secrets file' (-not (Test-Path -LiteralPath $Secrets))
    Test-Case 'posture: the downloaded script is removed' (-not (Test-Path -LiteralPath $Installer))
    Test-Case 'posture: the installer is downloaded into a restricted folder' $FetchedIntoRestricted
    Test-NoSecret 'posture'

    Invoke-Case @{ edamameversion = '2.4.0'; edamameuser = $null; edamamellmmodel = '' }
    Test-Case 'missing fields -> 0' ($Code -eq 0) $Output
    Test-Case 'missing fields: nothing else is passed' ((@($Received.Keys | Sort-Object) -join ',') -eq 'EDAMAME_ACTION,EDAMAME_VERSION') (@($Received.Keys) -join ',')
    Test-Case 'missing fields: reported' ($Output -match 'edamamellmkey: not set')

    Invoke-Case @{ edamamepin = 'Unable to find the specified field.' }
    Test-Case 'an error text is not a value' ($Code -eq 0 -and -not $Received.ContainsKey('EDAMAME_PIN')) $Output

    foreach ($mode in 'analyze', 'auto', 'disabled', '') {
        Invoke-Case @{ edamamellmprovider = 'none'; edamamellmkey = $Key; edamamellmmodel = 'm'; edamamellmbaseurl = 'https://llm.example.com'; edamameagenticmode = $mode }
        Test-Case "provider none, mode '$mode': disabled, without the key" ($Code -eq 0 -and (@($Received.Keys | Sort-Object) -join ',') -eq 'EDAMAME_ACTION,EDAMAME_AGENTIC_MODE,EDAMAME_LLM_PROVIDER' -and
            $Received['EDAMAME_AGENTIC_MODE'] -eq 'disabled') $Output
        Test-Case "provider none, mode '$mode': the log says so when it matters" (($Output -match "the mode is disabled, not $mode(\n|$)") -eq ($mode -in 'analyze', 'auto')) $Output
    }

    Invoke-Case @{}
    Test-Case 'no version -> 0, none is passed' ($Code -eq 0 -and -not $Received.ContainsKey('EDAMAME_VERSION')) $Output
    Test-Case 'no version: reported' ($Output -match 'edamameversion: not set, installing the latest version')
    foreach ($w in 'posture', 'app') {
        Invoke-Case @{ edamameversion = 'MISSING' } $w
        Test-Case "${w}: the version field is not there -> 9" ($Code -eq 9 -and $null -eq $Url) $Output
    }
    foreach ($asObject in $false, $true) {
        $BrokenAsObject = $asObject
        foreach ($w in 'posture', 'app') {
            foreach ($f in $(if ($w -eq 'app') { 'edamameversion', 'edamamepin', 'edamamellmkey', 'edamamellmprovider' } else { $all.Keys })) {
                $Broken = @($f)
                Invoke-Case @{ edamameversion = '2.3.5'; edamamepin = $Pin } $w
                Test-Case "${w}: $f cannot be read (object: $asObject) -> 9, nothing done" ($Code -eq 9 -and $Output -match "custom field ${f}: could not be read" -and
                    $null -eq $Url -and -not (Test-Path -LiteralPath $SecretsDir) -and -not ($Output.Contains($Key) -or $Output.Contains($Pin))) $Output
            }
        }
    }
    $Broken = @()

    foreach ($f in 'edamamepin', 'edamamellmkey') {
        Invoke-Case @{ $f = "$Key with a space" }
        Test-Case "$f with spaces -> 2" ($Code -eq 2) $Output
        Test-Case "$f with spaces: the installer did not run" ($null -eq $Installer)
        Test-NoSecret "$f with spaces"
    }

    Invoke-Case $all 'app'
    Test-Case 'app -> 0' ($Code -eq 0) $Output
    $doc = Get-Content -Raw -LiteralPath $Secrets | ConvertFrom-Json
    Test-Case 'app: secrets file' ($doc.hub_pin -ceq $Pin -and $doc.llm_api_key -ceq $Key -and @($doc.PSObject.Properties).Count -eq 2)
    Test-Case 'app: new folders are created with their access, the one above first' (($Made -join '|') -like "$(Split-Path -Parent $SecretsDir)|$SecretsDir|*" -and $Acls.Count -eq 1 -and $Acls[0] -match '\.secrets\.[0-9a-f]{32}$') "$($Made -join '|') $($Acls -join '|')"
    Test-Case 'app: no temporary file left' (@(Get-ChildItem -Force -LiteralPath $SecretsDir).Count -eq 1)
    Test-Case 'app: only the version is passed' ((@($Received.Keys | Sort-Object) -join ',') -eq 'EDAMAME_ACTION,EDAMAME_VERSION') (@($Received.Keys) -join ',')
    Test-Case 'app: installer' ($Url -match '/Install-EdamameApp\.ps1$') $Url
    Test-NoSecret 'app'

    # A field without a value keeps the secret that is on the device.
    $both = ConvertTo-Json ([ordered]@{ hub_pin = $Pin; llm_api_key = $Key })
    Set-Content -LiteralPath $Secrets -Value $both
    Invoke-Case @{ edamamepin = ''; edamamellmkey = 'new_key' } 'app'
    $doc = Get-Content -Raw -LiteralPath $Secrets | ConvertFrom-Json
    Test-Case 'app: no PIN in the field: it is kept, the key replaced' ($Code -eq 0 -and $doc.hub_pin -ceq $Pin -and $doc.llm_api_key -ceq 'new_key') $Output
    Test-NoSecret 'app: no PIN in the field'
    Set-Content -LiteralPath $Secrets -Value $both
    Invoke-Case @{ edamamepin = '111111' } 'app'
    $doc = Get-Content -Raw -LiteralPath $Secrets | ConvertFrom-Json
    Test-Case 'app: no key in the field: it is kept, the PIN replaced' ($Code -eq 0 -and $doc.hub_pin -ceq '111111' -and $doc.llm_api_key -ceq $Key) $Output
    Test-NoSecret 'app: no key in the field'
    Set-Content -LiteralPath $Secrets -Value $both
    $before = [IO.File]::ReadAllText($Secrets)
    Invoke-Case @{} 'app'
    Test-Case 'app without secrets: the file is left as it was' ($Code -eq 0 -and [IO.File]::ReadAllText($Secrets) -ceq $before)

    # A file written by hand, with the reserved field.
    [IO.File]::WriteAllText($Secrets, "{`n  `"hub_pin`": `"$Pin`",`n  `"hub_enrollment_token`": null`n}", (New-Object System.Text.UTF8Encoding($true)))
    $odd = 'a"b\c' + "'d<e"
    Invoke-Case @{ edamamellmkey = $odd } 'app'
    $doc = Get-Content -Raw -LiteralPath $Secrets | ConvertFrom-Json
    Test-Case 'app: a file written by hand is completed, the key escaped' ($Code -eq 0 -and $doc.hub_pin -ceq $Pin -and $doc.llm_api_key -ceq $odd -and @($doc.PSObject.Properties).Count -eq 3 -and $null -eq $doc.hub_enrollment_token) $Output
    Test-Case 'app: written without a byte order mark' ([IO.File]::ReadAllBytes($Secrets)[0] -eq 0x7B)

    # Provider none takes the key out, and the file with it when it held
    # nothing else.
    Set-Content -LiteralPath $Secrets -Value $both
    Invoke-Case @{ edamamellmprovider = 'none'; edamamellmkey = $Key } 'app'
    $doc = Get-Content -Raw -LiteralPath $Secrets | ConvertFrom-Json
    Test-Case 'app: provider none removes the key only' ($Code -eq 0 -and $doc.hub_pin -ceq $Pin -and @($doc.PSObject.Properties).Count -eq 1) $Output
    Set-Content -LiteralPath $Secrets -Value (ConvertTo-Json @{ llm_api_key = $Key })
    Invoke-Case @{ edamamellmprovider = 'none' } 'app'
    Test-Case 'app: provider none removes a file without another secret' ($Code -eq 0 -and @(Get-ChildItem -Force -LiteralPath $SecretsDir).Count -eq 0) $Output

    # A file that cannot be deleted is an error, not "removed".
    function Remove-Item {
        [CmdletBinding()]
        param([string[]]$LiteralPath, [switch]$Force, [switch]$Recurse)
        if ($LiteralPath[0] -eq $SecretsFile) { Write-Error "in use $Key" } else { Microsoft.PowerShell.Management\Remove-Item @PSBoundParameters }
    }
    foreach ($act in 'install', 'uninstall') {
        Set-Content -LiteralPath $Secrets -Value (ConvertTo-Json @{ llm_api_key = $Key })
        Invoke-Case @{ edamamellmprovider = 'none' } 'app' $act
        Test-Case "app ${act}: a secrets file that cannot be deleted -> 7, reported" ($Code -eq 7 -and $Output.Contains("cannot delete $SecretsFile") -and $Output -notmatch 'Removed ' -and (Test-Path -LiteralPath $Secrets)) $Output
        Test-NoSecret "app ${act}: that file"
    }
    Microsoft.PowerShell.Management\Remove-Item function:Remove-Item

    # A file that cannot be parsed stays as it is, and is not quoted.
    foreach ($bad in "{`"hub_pin`": `"$Pin`"", "[`"$Pin`"]", "[{`"hub_pin`": `"$Pin`"}]", "`"$Pin`"", '') {
        [IO.File]::WriteAllText($Secrets, $bad)
        Invoke-Case @{ edamamepin = '111111'; edamamellmkey = $Key } 'app'
        Test-Case "app: a file that is not a JSON object ($($bad.Length) characters) -> 7, left as it is" ($Code -eq 7 -and [IO.File]::ReadAllText($Secrets) -ceq $bad -and $null -eq $Url -and
            @(Get-ChildItem -Force -LiteralPath $SecretsDir).Count -eq 1) $Output
        Test-NoSecret 'app: that file'
    }

    # A write that fails leaves no second copy.
    Set-Content -LiteralPath $Secrets -Value $both
    $before = [IO.File]::ReadAllText($Secrets)
    function Move-Item { throw "disk full $Key" }
    Invoke-Case @{ edamamepin = '111111' } 'app'
    Remove-Item function:Move-Item
    Test-Case 'app: a write that fails -> 7, file as it was, no second copy' ($Code -eq 7 -and [IO.File]::ReadAllText($Secrets) -ceq $before -and @(Get-ChildItem -Force -LiteralPath $SecretsDir).Count -eq 1) $Output
    Test-NoSecret 'app: a write that fails'

    # Only a folder of the machine receives, or gives up, a secret; the one
    # above counts too, and neither may be a link.
    $parent = Split-Path -Parent $SecretsDir
    $left = Join-Path $SecretsDir ('.secrets.' + ('0a' * 16))
    foreach ($d in $parent, $SecretsDir) {
        $leaf = Split-Path -Leaf $d
        foreach ($why in $User, 'ERROR') {
            $Owners = @{ $d = $why }
            Set-Content -LiteralPath $left -Value 'x'
            Invoke-Case @{ edamamepin = '111111' } 'app'
            Test-Case "app: $leaf of a user ($why) -> 10, nothing written" ($Code -eq 10 -and $Output.Contains("$d belongs to an account that is not an administrator") -and $null -eq $Url -and ($Acls -notcontains $d) -and
                [IO.File]::ReadAllText($Secrets) -ceq $before -and (Test-Path -LiteralPath $left)) $Output
            $first = $Output.IndexOf("icacls `"$d`" /setowner `"*S-1-5-32-544`" /T")
            Test-Case "app: $leaf of a user ($why): the advice is to give it to Administrators, then to delete it" ($first -gt 0 -and $Output.IndexOf('delete it') -gt $first) $Output
            Invoke-Case @{} 'app' 'uninstall'
            Test-Case "app uninstall: $leaf of a user ($why) -> 10, nothing deleted there" ($Code -eq 10 -and $null -ne $Installer -and [IO.File]::ReadAllText($Secrets) -ceq $before -and (Test-Path -LiteralPath $left)) $Output
            # The app is on the device: its helper already reads the file.
            $Helper = 'C:\x\edamame_helper.exe'
            Invoke-Case @{ edamamepin = '111111' } 'app'
            $doc = Get-Content -Raw -LiteralPath $Secrets | ConvertFrom-Json
            Test-Case "app update: $leaf of a user ($why) -> 0, taken over, reported" ($Code -eq 0 -and $doc.hub_pin -ceq '111111' -and $doc.llm_api_key -ceq $Key -and $Owners.Count -eq 0 -and $Output.Contains("$d now belongs to Administrators")) $Output
            $Helper = ''
            Set-Content -LiteralPath $Secrets -Value $both
        }
        $Owners = @{ $d = 'FIXED' }
        Invoke-Case @{ edamamepin = '111111' } 'app'
        Test-Case "app: the access to $leaf cannot be set -> 10, nothing written" ($Code -eq 10 -and $Output.Contains("the access to $d cannot be restricted") -and $null -eq $Url -and [IO.File]::ReadAllText($Secrets) -ceq $before) $Output
        $Owners = @{ $d = $Admin }
        Invoke-Case @{ edamamepin = $Pin } 'app'
        Test-Case "app: $leaf of an administrator -> 0, taken over, reported" ($Code -eq 0 -and $Owners.Count -eq 0 -and $Output.Contains("$d now belongs to Administrators (owner before: $Admin)")) $Output
        $Owners = @{ $d = 'S-1-5-18' }
        Invoke-Case @{ edamamepin = $Pin } 'app'
        Test-Case "app: $leaf of SYSTEM -> 0, both folders and the file restricted, nothing to report" ($Code -eq 0 -and ($Acls -join '|') -like "$parent|$SecretsDir|$SecretsFile|*" -and $Output -notmatch 'belong') $Output
        Set-Content -LiteralPath $Secrets -Value $both
    }
    foreach ($why in $User, 'FIXED') {
        $Owners = @{ $Secrets = $why }
        Invoke-Case @{ edamamepin = '111111' } 'app'
        Test-Case "app: secrets.json of a user, or its access cannot be set ($why) -> 10, left as it was" ($Code -eq 10 -and $Output.Contains($Secrets) -and $null -eq $Url -and [IO.File]::ReadAllText($Secrets) -ceq $before) $Output
    }
    $Helper = 'C:\x\edamame_helper.exe'
    foreach ($o in $User, $Admin) {
        $Owners = @{ $Secrets = $o }
        Invoke-Case @{ edamamellmkey = 'new_key' } 'app'
        $doc = Get-Content -Raw -LiteralPath $Secrets | ConvertFrom-Json
        Test-Case "app update: secrets.json of $o -> 0, completed" ($Code -eq 0 -and $doc.hub_pin -ceq $Pin -and $doc.llm_api_key -ceq 'new_key' -and $Owners.Count -eq 0 -and $Output.Contains("$Secrets now belongs to Administrators")) $Output
        Set-Content -LiteralPath $Secrets -Value $both
    }
    # The app is removed, and with it the service: the file still goes.
    $Owners = @{ $parent = $User; $SecretsDir = $User; $Secrets = $User }
    Invoke-Case @{} 'app' 'uninstall'
    Test-Case 'app uninstall: folders of another account on a device with the app -> 0, file deleted' ($Code -eq 0 -and -not (Test-Path -LiteralPath $Secrets)) $Output
    $Helper = ''
    $Owners = @{}
    Set-Content -LiteralPath $Secrets -Value $both
    # A copy an administrator left there is not looked at.
    $copy = Join-Path $SecretsDir 'secrets.json.bak'
    Set-Content -LiteralPath $copy -Value 'x'
    $Owners = @{ $copy = $User }
    Invoke-Case @{ edamamepin = $Pin } 'app'
    Test-Case 'app: a copy of the file that another account left there -> 0, not touched' ($Code -eq 0 -and $Owners.Count -eq 1 -and $Acls -notcontains $copy) $Output
    Remove-Item -LiteralPath $copy
    $Owners = @{}
    $real = Join-Path $Work 'elsewhere'
    foreach ($Helper in '', 'C:\x\edamame_helper.exe') {
        foreach ($d in $parent, $SecretsDir, $Secrets) {
            foreach ($type in @('SymbolicLink') + $(if ($d -eq $Secrets) { 'HardLink' })) {
                $label = "$(Split-Path -Leaf $d) is a link ($type, helper: '$Helper')"
                Set-Content -LiteralPath $Secrets -Value $both
                Move-Item -LiteralPath $d -Destination $real
                New-Item -ItemType $type -Path $d -Target $real | Out-Null
                Invoke-Case @{ edamamepin = '111111' } 'app'
                Test-Case "app: $label -> 10, nothing written" ($Code -eq 10 -and $Output.Contains("$d is a link") -and $null -eq $Url -and ($Acls -notcontains $d) -and [IO.File]::ReadAllText($Secrets) -ceq $before) $Output
                if ($d -ne $Secrets) {
                    Invoke-Case @{} 'app' 'uninstall'
                    Test-Case "app uninstall: $label -> 10, nothing deleted there" ($Code -eq 10 -and [IO.File]::ReadAllText($Secrets) -ceq $before) $Output
                }
                (Get-Item -LiteralPath $d -Force).Delete()
                Move-Item -LiteralPath $real -Destination $d
            }
        }
    }
    $Helper = ''
    # An empty folder is replaced: another program can have it open.
    foreach ($d in $parent, $SecretsDir) {
        Remove-Item -LiteralPath $parent -Recurse -Force
        New-Item -ItemType Directory -Path $d | Out-Null
        Invoke-Case @{ edamamepin = $Pin } 'app'
        Test-Case "app: an empty $(Split-Path -Leaf $d) is replaced" ($Code -eq 0 -and $Made -contains $d -and $Acls -notcontains $d) "$($Made -join '|') $($Acls -join '|')"
    }
    # A folder exchanged for a link right after it was created.
    foreach ($d in $parent, $SecretsDir) {
        Remove-Item -LiteralPath $parent -Recurse -Force
        $Exchange = $d
        Invoke-Case @{ edamamepin = $Pin } 'app'
        $Exchange = ''
        Test-Case "app: $(Split-Path -Leaf $d) exchanged for a link -> 10, nothing written at the other place" ($Code -eq 10 -and $Output.Contains("$d is a link") -and (Test-Path -LiteralPath "$Work/target") -and @(Get-ChildItem -LiteralPath "$Work/target" -Force).Count -eq 0) $Output
        (Get-Item -LiteralPath $d -Force).Delete()
        Remove-Item -LiteralPath "$Work/moved", "$Work/target" -Recurse
        New-Item -ItemType Directory -Force -Path $SecretsDir | Out-Null
    }
    Set-Content -LiteralPath $Secrets -Value $both
    Move-Item -LiteralPath $SecretsDir -Destination $real
    Set-Content -LiteralPath $SecretsDir -Value 'x'
    Invoke-Case @{ edamamepin = '111111' } 'app'
    Test-Case 'app: a file in the place of the folder -> 10' ($Code -eq 10 -and $Output.Contains("$SecretsDir is not a folder") -and $null -eq $Url) $Output
    Remove-Item -LiteralPath $SecretsDir -Force
    Move-Item -LiteralPath $real -Destination $SecretsDir

    # What a killed run left goes at the next start, and nothing else does.
    foreach ($act in 'install', 'uninstall') {
        $left = Join-Path $SecretsDir ('.secrets.' + ('0a' * 16))
        $keep = @((Join-Path $SecretsDir '.secrets.other'), (Join-Path $SecretsDir ('x.secrets.' + ('0a' * 16))), (Join-Path $Work ('.secrets.' + ('0a' * 16))))
        foreach ($f in @($left) + $keep) { Set-Content -LiteralPath $f -Value 'x' }
        Invoke-Case @{} 'app' $act
        Test-Case "app ${act}: a leftover is removed, nothing else" ($Code -eq 0 -and -not (Test-Path -LiteralPath $left) -and @($keep | Where-Object { Test-Path -LiteralPath $_ }).Count -eq 3) $Output
        Remove-Item -LiteralPath $keep -Force
    }
    Set-Content -LiteralPath $Secrets -Value $both

    Invoke-Case @{} 'app' 'install' 3010
    Test-Case 'app: 3010 -> 0' ($Code -eq 0) $Output
    Test-Case 'app: the restart is reported' ($Output -match 'RESTART REQUIRED')

    Invoke-Case $all 'app' 'uninstall' 6
    Test-Case 'app uninstall that fails -> 6, secrets file kept' ($Code -eq 6 -and (Test-Path -LiteralPath $Secrets))
    Invoke-Case $all 'App' 'Uninstall' 3010
    Test-Case 'app uninstall -> 0' ($Code -eq 0) $Output
    Test-Case 'app uninstall: action' ($Received['EDAMAME_ACTION'] -eq 'uninstall')
    Test-Case 'app uninstall removes the secrets file' (-not (Test-Path -LiteralPath $Secrets))
    Test-Case 'uninstall reads no custom field' ($Reads.Count -eq 0)

    Invoke-Case @{} 'posture' 'install' 8
    Test-Case "the installer's exit code is returned" ($Code -eq 8)
    Invoke-Case @{} '' ''
    Test-Case 'empty parameters: posture, install' ($Code -eq 0 -and $Url -match 'Install-EdamamePosture' -and $Received['EDAMAME_ACTION'] -eq 'install') $Output
    $inherited = @{}
    foreach ($n in @($names.Keys) + 'EDAMAME_DOMAIN', 'EDAMAME_PIN_FILE', 'EDAMAME_LLM_API_KEY_FILE') { $inherited[$n] = 'x' }
    Invoke-Case @{} 'posture' 'install' 0 $inherited
    Test-Case 'settings in the environment of the machine are not passed' ($Code -eq 0 -and (@($Received.Keys) -join ',') -eq 'EDAMAME_ACTION') (@($Received.Keys) -join ',')
    Invoke-Case @{} 'agent'
    Test-Case 'unknown product -> 2' ($Code -eq 2)
    Invoke-Case @{} 'posture' 'remove'
    Test-Case 'unknown action -> 2' ($Code -eq 2)
    $Elevated = $false
    Invoke-Case @{}
    Test-Case 'not elevated -> 2' ($Code -eq 2)
    $Elevated = $true
    $FetchFails = $true
    Invoke-Case @{}
    Test-Case 'download failure -> 4' ($Code -eq 4 -and $null -eq $Installer) $Output
    $FetchFails = $false
    function Start-Sleep([int]$Seconds) { $script:Pauses += $Seconds }
    function Invoke-WebRequest([switch]$UseBasicParsing, [string]$Uri, [string]$OutFile) {
        $script:Tries++
        if ($script:Tries -le $script:Failures -or -not $UseBasicParsing) { throw "try $script:Tries" }
        Set-Content -LiteralPath $OutFile -Value $Uri
    }
    foreach ($case in @(0, 1, 0), @(2, 3, 2), @(3, 3, 2)) {
        $Failures = $case[0]
        $Tries = 0
        $Pauses = @()
        $file = Join-Path $Work "download$Failures"
        $failure = ''
        try { & $SaveInstaller 'https://example.com/x' $file } catch { $failure = $_.Exception.Message }
        Test-Case "download that fails $Failures time(s): $($case[1]) tries" ($Tries -eq $case[1] -and $Pauses.Count -eq $case[2] -and (Test-Path -LiteralPath $file) -eq ($Failures -lt 3) -and
            $failure -eq $(if ($Failures -lt 3) { '' } else { 'try 3' })) "$Tries tries, $failure"
    }
    Remove-Item function:Start-Sleep, function:Invoke-WebRequest
    $Installers.posture.Sha256 = '0' * 64
    Invoke-Case @{}
    Test-Case 'hash mismatch -> 5' ($Code -eq 5 -and $null -eq $Installer) $Output

    # The files in this tree and the pin: tests/ninjaone_test.sh compares the
    # hashes; here only that both are set.
    foreach ($k in $Pinned.Keys) { Test-Case "pinned hash: $k" ($Pinned[$k] -match '^[0-9a-f]{64}$') }
} finally {
    Remove-Item -LiteralPath $Work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
if ($Fails) { Write-Host "$Fails FAILURE(S)"; exit 1 }
Write-Host 'ALL PASSED'
exit 0
