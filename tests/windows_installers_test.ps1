#Requires -Version 5.1
# Unit tests for scripts/windows/Install-EdamamePosture.ps1 and
# Install-EdamameApp.ps1: the folders they use, the temporary folder, what is
# written and the exit codes. Each case runs a copy of the script in which the
# elevation check, the access lists, the owner of a path, the administrators,
# the registered service and the installed programs are stubs, so those parts
# of Windows are not covered here. Needs no network and no elevation; runs on
# any system with PowerShell.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'test output')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'shared with the script under test')]
param()

$ErrorActionPreference = 'Stop'
$script:Fails = 0
function Test-Case([string]$Label, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host "ok:   $Label" } else { $script:Fails++; Write-Host "FAIL: $Label $Detail" }
}

foreach ($n in @(Get-ChildItem env: | Where-Object { $_.Name -like 'EDAMAME_*' })) { Remove-Item "env:$($n.Name)" }
$Work = Join-Path ([IO.Path]::GetTempPath()) ('edamame-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $Work | Out-Null
$env:ProgramData = Join-Path $Work 'ProgramData'
$env:ProgramFiles = Join-Path $Work 'ProgramFiles'
$Base = Join-Path $env:ProgramData 'EDAMAME'
$Prov = Join-Path $Base 'Provisioning'
$Logs = Join-Path $Prov 'Logs'
$Config = Join-Path $Prov 'posture.json'
$Log = Join-Path $Logs 'provisioning.log'
$Program = Join-Path (Join-Path $env:ProgramFiles 'EDAMAME') 'Posture'
$Elsewhere = Join-Path $Work 'elsewhere'
$Pin = '246810'
$Key = 'edm_test_key_1234567890'
$User = 'S-1-5-21-1-2-3-1001'      # an account that is not an administrator
$Admin = 'S-1-5-21-1-2-3-1000'     # a direct member of Administrators

# ---- Stubs -----------------------------------------------------------------
$global:T = @{}
$global:Registered = ''            # the command line of the posture service
function global:Set-StubExchange([string]$Path) {
    # Another account puts a link in the place of the folder.
    if ($global:T.Exchange -ne $Path) { return }
    Move-Item -LiteralPath $Path -Destination (Join-Path $global:T.Elsewhere 'moved')
    New-Item -ItemType Directory -Path (Join-Path $global:T.Elsewhere 'target') | Out-Null
    New-Item -ItemType SymbolicLink -Path $Path -Target (Join-Path $global:T.Elsewhere 'target') | Out-Null
}
function global:Set-StubAcl([string]$Path) {
    if ($global:T.Owners[$Path] -eq 'FIXED') { throw 'not permitted' }
    if (-not (Test-Path -LiteralPath $Path)) { throw 'not there' }
    $global:T.Owners.Remove($Path)
    $global:T.Events += "acl $Path"
}
function global:Get-StubHold([IO.FileStream]$File, [string]$Path) {
    # Windows lets nobody move a folder while the script has a file open in
    # it: another account can only act once the file is closed.
    $hold = New-Object PSObject -Property @{ Name = $File.Name; File = $File; Path = $Path }
    $hold | Add-Member -MemberType ScriptMethod -Name Dispose -Value {
        $this.File.Dispose()
        if ($global:T.Vanish -eq $this.Path) { Move-Item -LiteralPath $this.Path -Destination (Join-Path $global:T.Elsewhere 'moved') }
        Set-StubExchange $this.Path
    }
    return $hold
}
function global:New-StubFolder([string]$Path) {
    if ($global:T.Plant -eq $Path) {
        # Another account was faster: the name is taken.
        New-Item -ItemType Directory -Path (Join-Path $global:T.Elsewhere 'target') | Out-Null
        New-Item -ItemType SymbolicLink -Path $Path -Target (Join-Path $global:T.Elsewhere 'target') | Out-Null
        throw 'already exists'
    }
    New-Item -ItemType Directory -Path $Path | Out-Null
    $global:T.Owners.Remove($Path)
    $global:T.Events += "new $Path"
    Set-StubExchange $Path
}
function global:Get-StubOwner([string]$Path) {
    if (-not $global:T.Owners.ContainsKey($Path) -or $global:T.Owners[$Path] -eq 'FIXED') { return 'S-1-5-32-544' }
    if ($global:T.Owners[$Path] -eq 'GONE') { Remove-Item -LiteralPath $Path -Recurse -Force; throw 'not there' }
    if ($global:T.Owners[$Path] -eq 'ERROR') { throw 'access denied' }
    if ($global:T.Owners[$Path] -eq 'TURNS') {
        # A folder of another account that is a link to a folder of the machine
        # each time the owner is read, but one time.
        $global:T.Turns++
        return $(if ($global:T.Turns -eq 5) { $global:T.User } else { 'S-1-5-32-544' })
    }
    if ($global:T.Owners[$Path] -eq 'SWAP') {
        # The same, exchanged once, between two looks.
        $global:T.Owners.Remove($Path)
        $global:T.Exchange = $Path
        Set-StubExchange $Path
        $global:T.Exchange = ''
        return 'S-1-5-32-544'
    }
    return $global:T.Owners[$Path]
}
function global:Invoke-StubPosture {
    $global:T.Events += "posture $($args -join ' ')"
    if (($args -join ' ') -like 'install-service --conf *') { $global:Registered = "`"C:\x\edamame_posture.exe`" service-run --conf `"$($args[2])`"" }
    if ($args[0] -eq 'uninstall-service') { $global:Registered = '' }
    if ($args -notcontains '--help') { "the program says $($args[0])" }
    $global:LASTEXITCODE = 0
}
function global:Invoke-WebRequest([switch]$UseBasicParsing, [string]$Uri, [string]$OutFile) {
    $global:T.Events += "download $(Split-Path -Parent $OutFile)"
    Set-Content -LiteralPath $OutFile -Value "$Uri $UseBasicParsing" -NoNewline
}
function global:Get-AuthenticodeSignature([string]$LiteralPath) {
    $cert = New-Object PSObject -Property @{ Subject = "CN=$(Split-Path -Leaf $LiteralPath), O=EDAMAME TECHNOLOGIES SAS, C=FR" }
    return (New-Object PSObject -Property @{ Status = 'Valid'; SignerCertificate = $cert })
}
function global:Start-Process([string]$FilePath, [string[]]$ArgumentList, [switch]$Wait, [switch]$PassThru) {
    $global:T.Events += "start $(Split-Path -Leaf $FilePath) $($ArgumentList -join ' ')$(if ($Wait -and $PassThru) { '' } else { ' (not waited for)' })"
    return (New-Object PSObject -Property @{ ExitCode = $global:T.SetupCode })
}
function global:Get-Service { return (New-Object PSObject -Property @{ Status = 'Running' }) }
function global:Stop-Service { }
function global:Get-ScheduledTask { }
function global:Unregister-ScheduledTask { }
function global:Get-CimInstance { }
function global:Get-Process { }
function global:Start-Sleep { }

function Get-TestCopy([string]$Name, [hashtable]$Functions) {
    # The script with the bodies of the named functions replaced, without its
    # elevation check, and with a stub in the place of edamame_posture.exe.
    # <real> in a stub is the function of the script, under the name Real-...
    $path = Join-Path $PSScriptRoot "../scripts/windows/$Name"
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
    $text = $ast.Extent.Text
    foreach ($f in $Functions.Keys) {
        $found = @($ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq $f }, $true))
        if ($found.Count -eq 1) { $text = $text.Replace($found[0].Extent.Text, $Functions[$f].Replace('<real>', $found[0].Extent.Text.Replace("function $f(", "function Real-$f("))) }
        else { Test-Case "${Name}: has the function $f" $false }
    }
    $check = @($ast.EndBlock.Statements | Where-Object { $_.Extent.Text -match '^\$principal = |^if \(-not \$principal\.IsInRole' })
    Test-Case "${Name}: checks that it is elevated" ($check.Count -eq 2)
    foreach ($c in $check) { $text = $text.Replace($c.Extent.Text, '') }
    $copy = Join-Path $Work $Name
    [IO.File]::WriteAllText($copy, $text.Replace('& $Exe ', '& Invoke-StubPosture '))
    return $copy
}
$Acl = @{
    'Set-RestrictedAcl'    = 'function Set-RestrictedAcl([string]$Path) { Set-StubAcl $Path }'
    'New-RestrictedFolder' = 'function New-RestrictedFolder([string]$Path) { New-StubFolder $Path }'
    'Get-OwnerSid'         = 'function Get-OwnerSid([string]$Path) { return (Get-StubOwner $Path) }'
    'Get-AdministratorSid' = 'function Get-AdministratorSid { return $global:T.Admin }'
    'Open-FolderHold'      = "<real>`nfunction Open-FolderHold([string]`$Path) { return (Get-StubHold (Real-Open-FolderHold `$Path) `$Path) }"
}
$Posture = Get-TestCopy 'Install-EdamamePosture.ps1' ($Acl + @{
        'Get-ServiceCommand' = 'function Get-ServiceCommand([string]$Name) { if ($Name -eq ''edamame_posture'') { return $global:Registered } return '''' }'
    })
$App = Get-TestCopy 'Install-EdamameApp.ps1' ($Acl + @{
        'Get-InstalledVersion'       = 'function Get-InstalledVersion { return $global:T.Installed }'
        'Get-BundleUninstallCommand' = 'function Get-BundleUninstallCommand { return $global:T.Bundle }'
    })

function Invoke-Case([string]$Script, [hashtable]$Settings = @{}, [hashtable]$Owners = @{}, [int]$SetupCode = 0, [string]$Installed = '', [string]$Exchange = '', [string]$Plant = '', [string]$Vanish = '') {
    # Runs the copy; sets $Code, $Output, $Events, $Acls and $Owned (the
    # owners after the run, without those that are the machine's).
    $global:T = @{ Events = @(); Owners = $Owners.Clone(); Admin = $Admin; SetupCode = $SetupCode; Installed = $Installed; Bundle = $Bundle; Exchange = $Exchange; Plant = $Plant; Vanish = $Vanish; Turns = 0; User = $User; Elsewhere = $Elsewhere }
    $global:LASTEXITCODE = -1
    $lines = @()
    try { $lines = @(& $Script @Settings 6>&1 | ForEach-Object { [string]$_ }); $script:Code = $global:LASTEXITCODE }
    catch { $lines += "unhandled: $($_.Exception.Message)"; $script:Code = -1 }
    $script:Output = $lines -join "`n"
    $script:Events = @($global:T.Events)
    $script:Acls = @($Events | Where-Object { $_ -match '^(acl|new) ' })
    $script:Owned = $global:T.Owners
}
function Get-State {
    # Every file and folder below ProgramData and the target of the links.
    $lines = @()
    foreach ($root in $env:ProgramData, $Elsewhere) {
        foreach ($i in @(Get-ChildItem -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue | Sort-Object FullName)) {
            $lines += $i.FullName + $(if ($i.PSIsContainer) { '/' } else { ' ' + [IO.File]::ReadAllText($i.FullName) })
        }
    }
    return $lines -join "`n"
}
function Clear-Device {
    # A device without EDAMAME. .NET deletes a link, never what it leads to,
    # and does not mind one that leads nowhere.
    $global:Registered = ''
    foreach ($p in $env:ProgramData, $Elsewhere, $env:ProgramFiles) {
        if (Test-Path -LiteralPath $p) { [IO.Directory]::Delete($p, $true) }
        New-Item -ItemType Directory -Path $p | Out-Null
    }
}
function Set-Link([string]$Path, [string]$Type = 'SymbolicLink') {
    # Moves what is there elsewhere and leaves a link to it.
    $real = Join-Path $Elsewhere 'real'
    Move-Item -LiteralPath $Path -Destination $real
    New-Item -ItemType $Type -Path $Path -Target $real | Out-Null
}
function Test-NoSecret([string]$Label) {
    $said = $Output + $(if (Test-Path -LiteralPath $Log) { [IO.File]::ReadAllText($Log) })
    Test-Case "${Label}: no secret in the output or the log" (-not ($said.Contains($Pin) -or $said.Contains($Key)))
}
function Test-Refusal([string]$Label, [hashtable]$Settings, [hashtable]$Owners, [string]$Why, [string]$At) {
    # A posture run that has to stop with 10: nothing written, downloaded or
    # started, no access changed from the place of the problem down, and the
    # next run stops too.
    $before = Get-State
    foreach ($run in 1, 2) {
        Invoke-Case $Posture $Settings $Owners
        $touched = @($Acls | Where-Object { $_.Substring(4) -eq $At -or $_.Substring(4).StartsWith($At + [IO.Path]::DirectorySeparatorChar) })
        Test-Case "$Label -> 10 (run $run)" ($Code -eq 10 -and $Output.Contains($Why)) "$Code $Output"
        Test-Case "${Label}: nothing written, downloaded or started (run $run)" ((Get-State) -ceq $before -and @($Events | Where-Object { $_ -notmatch '^(acl|new) ' }).Count -eq 0 -and $touched.Count -eq 0) ($Events -join '|')
        $Owners = $Owned
    }
}
function Test-NoLog([string]$Label, [string]$Script, [hashtable]$Settings, [hashtable]$Owners = @{}, [string]$Why = '') {
    # A run that goes on without a log file: the installation is the same.
    $before = Get-State
    Invoke-Case $Script $Settings $Owners
    Test-Case "$Label -> 0, without a log file" ($Code -eq 0 -and $Output.Contains('WARNING: no log file is written') -and $Output.Contains($Why) -and @($Events | Where-Object { $_ -like 'download *' }).Count -eq 1 -and @($Events | Where-Object { $_ -match '/log' }).Count -eq 0) "$Code $Output $($Events -join '|')"
    if ($Script -eq $App) { Test-Case "${Label}: nothing written there" ((Get-State) -ceq $before) }
}
try {
    # An error is a failure of the group it is in; the other groups still run.
    trap { Test-Case "line $($_.InvocationInfo.ScriptLineNumber) ends without an error" $false $_.Exception.Message; continue }
    $sum = @{}
    foreach ($u in 'edamame_posture_cli/releases/download/v2.3.6/edamame_posture-2.3.6-x86_64-pc-windows-msvc.exe', 'edamame_security/releases/download/v2.3.6/edamame-windows-2.3.6-setup.exe') {
        $f = Join-Path $Work 'sum'
        Set-Content -LiteralPath $f -Value "https://github.com/edamametechnologies/$u True" -NoNewline
        $sum[$u.Split('/')[0]] = (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash
    }
    $hub = @{ User = 'fleet@example.com'; Pin = $Pin; LlmProvider = 'portal'; LlmApiKey = $Key; Version = '2.3.6'; Sha256 = $sum['edamame_posture_cli'] }
    $same = @{ Version = '2.3.6'; Sha256 = $sum['edamame_posture_cli'] }
    $setup = @{ Version = '2.3.6'; Sha256 = $sum['edamame_security'] }
    $Bundle = Join-Path $Work 'bundle.exe'
    Set-Content -LiteralPath $Bundle -Value 'x'
    $chain = "acl $Base|acl $Prov|acl $Logs"
    $State = Join-Path $Prov 'installed.json'
    $Conf = Join-Path $Prov 'edamame_posture.conf'
    $StateDir = Join-Path $Prov 'state'
    $kept = $Config, $State, $Conf, $StateDir

    # ---- A device without the folders --------------------------------------
    foreach ($case in @('posture', $Posture, $hub), @('app', $App, $setup)) {
        $name = $case[0]
        Clear-Device
        Invoke-Case $case[1] $case[2]
        Test-Case "${name}: first install -> 0" ($Code -eq 0) "$Code $Output"
        $download = @($Events | Where-Object { $_ -like 'download *' })
        $tmp = if ($download) { $download[0].Substring(9) } else { 'none' }
        Test-Case "${name}: the folders and the temporary folder are created with their access, from the top" (($Events -join '|').StartsWith("new $Base|new $Prov|new $Logs|") -and ($Events -join '|').Contains("|new $tmp|download $tmp|")) ($Events -join '|')
        Test-Case "${name}: no folder is created first and restricted later" (@($Acls | Where-Object { $_ -in "acl $Base", "acl $Prov", "acl $Logs", "acl $StateDir", "acl $tmp" }).Count -eq 0) ($Acls -join '|')
        Test-Case "${name}: the temporary folder is removed" (-not (Test-Path -LiteralPath $tmp))
        Test-Case "${name}: a log is written" ((Test-Path -LiteralPath $Log) -and [IO.File]::ReadAllText($Log).Contains("edamame-$name"))
        Test-Case "${name}: nothing to report about the folders" ($Output -notmatch 'WARNING|belong')
        Test-NoSecret $name
    }
    Test-Case 'app: the installer writes its log in the folder' ($Events -contains "start edamame-windows-2.3.6-setup.exe /quiet /norestart /log `"$(Join-Path $Logs 'edamame-bundle-2.3.6.log')`"") ($Events -join '|')
    Invoke-Case $App $setup @{} 3010
    Test-Case 'app: restart required -> 3010' ($Code -eq 3010) $Output
    Clear-Device
    Invoke-Case $Posture $hub
    foreach ($f in $State, $Config, $Conf) { Test-Case "posture: $(Split-Path -Leaf $f) gets its owner and access" ($Events -contains "acl $f") ($Events -join '|') }
    Test-Case 'posture: what the program says is in the log' ([IO.File]::ReadAllText($Log).Contains('the program says install-service') -and -not $Output.Contains('the program says'))

    # An empty folder is replaced, not kept: another program can have it open.
    foreach ($d in $Base, $Prov, $Logs) {
        Clear-Device
        New-Item -ItemType Directory -Path $d | Out-Null
        foreach ($case in @($Posture, $hub), @($App, $setup)) {
            Invoke-Case $case[0] $case[1] @{ $d = $Admin }
            Test-Case "$(Split-Path -Leaf $case[0]): an empty $(Split-Path -Leaf $d) is replaced" ($Code -eq 0 -and $Events -contains "new $d" -and $Events -notcontains "acl $d") ($Events -join '|')
            Clear-Device
            New-Item -ItemType Directory -Path $d | Out-Null
        }
    }

    # The folder is exchanged for a link right after it was created, or, one
    # that was there, right after its access was set and the file in it closed.
    foreach ($exists in $false, $true) {
        foreach ($d in $Base, $Prov) {
            foreach ($case in @('posture', $Posture, $hub, 10), @('app', $App, $setup, 0)) {
                Clear-Device
                if ($exists) {
                    New-Item -ItemType Directory -Path $Logs | Out-Null
                    Set-Content -LiteralPath $Log -Value 'earlier line'
                }
                Invoke-Case $case[1] $case[2] -Exchange $d
                $target = Join-Path $Elsewhere 'target'
                Test-Case "$($case[0]): $(Split-Path -Leaf $d) exchanged for a link (it existed: $exists) -> $($case[3])" ($Code -eq $case[3] -and $Output.Contains("$d is a link")) "$Code $Output"
                Test-Case "$($case[0]): $(Split-Path -Leaf $d) exchanged (it existed: $exists): nothing written at the other place" ((Test-Path -LiteralPath $target) -and @(Get-ChildItem -LiteralPath $target -Force).Count -eq 0)
            }
        }
    }

    # Another account takes the name between the look and the creation.
    foreach ($d in $Base, $Prov, $Logs) {
        foreach ($case in @('posture', $Posture, $hub, $(if ($d -eq $Logs) { 0 } else { 10 })), @('app', $App, $setup, 0)) {
            Clear-Device
            Invoke-Case $case[1] $case[2] -Plant $d
            Test-Case "$($case[0]): $(Split-Path -Leaf $d) is taken at the moment of its creation -> $($case[3])" ($Code -eq $case[3] -and $Output.Contains("the access to $d cannot be restricted")) "$Code $Output"
            Test-Case "$($case[0]): $(Split-Path -Leaf $d) is taken: nothing written at the other place" (@(Get-ChildItem -LiteralPath (Join-Path $Elsewhere 'target') -Force).Count -eq 0)
        }
    }
    # A folder that holds something and changes while it is looked at.
    foreach ($how in 'TURNS', 'SWAP') {
        foreach ($d in $Base, $Prov) {
            foreach ($case in @('posture', $Posture, $hub, 10), @('app', $App, $setup, 0)) {
                Clear-Device
                New-Item -ItemType Directory -Path $Logs | Out-Null
                Set-Content -LiteralPath $Log -Value 'earlier line'
                Invoke-Case $case[1] $case[2] @{ $d = $how }
                $touched = @($Acls | Where-Object { $_.Substring(4) -eq $d -or $_.Substring(4).StartsWith($d + [IO.Path]::DirectorySeparatorChar) })
                Test-Case "$($case[0]): $(Split-Path -Leaf $d) changes during the check ($how) -> $($case[3])" ($Code -eq $case[3] -and $touched.Count -eq 0 -and $Output.Contains($(if ($how -eq 'SWAP') { "$d is a link" } else { "$d belongs to an account" }))) "$Code $Output $($Acls -join '|')"
            }
        }
    }

    # A folder that is gone right after its access was set and the file closed.
    foreach ($d in $Base, $Prov) {
        foreach ($case in @('posture', $Posture, $hub, 10), @('app', $App, $setup, 0)) {
            Clear-Device
            New-Item -ItemType Directory -Path $Logs | Out-Null
            Set-Content -LiteralPath $Log -Value 'earlier line'
            Invoke-Case $case[1] $case[2] -Vanish $d
            Test-Case "$($case[0]): $(Split-Path -Leaf $d) is gone after the check -> $($case[3])" ($Code -eq $case[3] -and $Output.Contains("$d cannot be created") -and -not (Test-Path -LiteralPath $d)) "$Code $Output"
        }
    }

    # ---- The function that creates a folder ---------------------------------
    # The real one; only the call that sets the access on Windows is replaced.
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../scripts/windows/Install-EdamamePosture.ps1'), [ref]$null, [ref]$null)
    $real = @{}
    foreach ($f in 'New-RestrictedFolder', 'Open-FolderHold', 'Get-PathProblem', 'Protect-Item') {
        $real[$f] = $ast.Find({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq $f }, $true).Extent.Text
    }
    $text = $real['New-RestrictedFolder']
    $calls = '[IO.FileSystemAclExtensions]::Create((New-Object IO.DirectoryInfo($new)), $acl)', '[IO.Directory]::CreateDirectory($new, $acl)'
    Test-Case 'the folder is created with its access under another name' ($text.Contains($calls[0]) -and $text.Contains($calls[1]))
    function Get-RestrictedAcl { return '' }
    $text = $text.Replace($calls[0], '[IO.Directory]::CreateDirectory($new) | Out-Null').Replace($calls[1], '[IO.Directory]::CreateDirectory($new)')
    . ([scriptblock]::Create($text))
    Clear-Device
    New-RestrictedFolder $Base
    Test-Case 'a new folder has its name, and nothing else is left' ((Test-Path -LiteralPath $Base -PathType Container) -and @(Get-ChildItem -LiteralPath $env:ProgramData -Force).Count -eq 1)
    foreach ($there in 'folder', 'link', 'file') {
        Clear-Device
        if ($there -eq 'folder') { New-Item -ItemType Directory -Path $Base | Out-Null; Set-Content -LiteralPath (Join-Path $Base 'f') -Value 'x' }
        elseif ($there -eq 'link') { New-Item -ItemType SymbolicLink -Path $Base -Target $Elsewhere | Out-Null }
        else { Set-Content -LiteralPath $Base -Value 'x' }
        $before = Get-State
        $said = ''
        try { New-RestrictedFolder $Base } catch { $said = $_.Exception.Message }
        Test-Case "a name that is taken ($there) is an error, and nothing changes" ($said -and (Get-State) -ceq $before -and @(Get-ChildItem -LiteralPath $env:ProgramData -Force).Count -eq 1) $said
    }
    # Another program has the new folder open: tried again, then an error.
    $move = '[IO.Directory]::Move($new, $Path)'
    Test-Case 'the new folder gets its name in one place' ($text.Contains($move) -and $text.IndexOf($move) -eq $text.LastIndexOf($move))
    . ([scriptblock]::Create($text.Replace($move, 'Move-TestFolder $new $Path')))
    function Move-TestFolder([string]$From, [string]$To) {
        $script:Tries++
        if ($script:Tries -le $script:Busy) { throw (New-Object IO.IOException('not now', $script:Reason)) }
        [IO.Directory]::Move($From, $To)
    }
    foreach ($case in @('in use, once', -2147024864, 1, 2), @('access denied, twice', -2147024891, 2, 3), @('in use, always', -2147024864, 9, 3), @('the name is taken', -2147024713, 9, 1)) {
        Clear-Device
        $script:Tries = 0
        $script:Reason = $case[1]
        $script:Busy = $case[2]
        $said = ''
        try { New-RestrictedFolder $Base } catch { $said = $_.Exception.Message }
        $left = @(Get-ChildItem -LiteralPath $env:ProgramData -Force | ForEach-Object { $_.Name }) -join ','
        Test-Case "the new folder cannot be renamed ($($case[0])): $($case[3]) tries" ($Tries -eq $case[3] -and $(if ($Busy -eq 9) { $said -eq 'not now' -and -not $left } else { -not $said -and $left -eq 'EDAMAME' })) "$Tries $said $left"
    }

    # ---- Only what was looked at gets another access ------------------------
    # The real functions, one after the other. At a given moment another
    # account puts something in the place of the folder: right after the look,
    # after the removal of an empty folder (or the attempt, when it holds
    # something), or while the folder is held.
    . ([scriptblock]::Create($text))
    . ([scriptblock]::Create($real['Get-PathProblem'].Replace('function Get-PathProblem(', 'function Get-RealPathProblem(')))
    . ([scriptblock]::Create($real['Open-FolderHold'].Replace('function Open-FolderHold(', 'function Open-RealFolderHold(')))
    $remove = '[IO.Directory]::Delete($Path)'
    Test-Case 'an empty folder is removed in one place' ($real['Protect-Item'].Contains($remove))
    . ([scriptblock]::Create($real['Protect-Item'].Replace($remove, 'Remove-TestFolder $Path')))
    function Invoke-Moment([string]$Name) {
        if ($script:Moments.ContainsKey($Name)) { $do = $script:Moments[$Name]; $script:Moments.Remove($Name); & $do }
    }
    function Get-PathProblem([string]$Path, [switch]$Folder, [switch]$InUse, [switch]$Present, [string]$Holds) {
        $found = Get-RealPathProblem $Path -Folder:$Folder -InUse:$InUse -Present:$Present -Holds $Holds
        Invoke-Moment 'look'
        return $found
    }
    function Open-FolderHold([string]$Path) {
        if ($script:NoHold) { throw 'no room' }
        $h = Open-RealFolderHold $Path
        Invoke-Moment 'hold'
        return $h
    }
    function Remove-TestFolder([string]$Path) { try { [IO.Directory]::Delete($Path) } finally { Invoke-Moment 'removal' } }
    function Get-AdministratorSid { return $Admin }
    function Get-OwnerSid([string]$Path) { return $(if (Test-Path -LiteralPath (Join-Path $Path 'theirs')) { $User } else { 'S-1-5-32-544' }) }
    function Set-RestrictedAcl([string]$Path) { $script:Changed += $(if ((Get-Item -LiteralPath $Path -Force).LinkType) { 'link' } elseif (Test-Path -LiteralPath (Join-Path $Path 'ours')) { 'ours' } else { 'another' }) }
    $other = Join-Path $Elsewhere 'target'
    $aside = Join-Path $Elsewhere 'aside'
    function Set-Taken([string]$What) {
        # What was there is moved aside.
        if (Get-Item -LiteralPath $Base -Force -ErrorAction SilentlyContinue) { [IO.Directory]::Move($Base, $aside) }
        if ($What -eq 'link') { New-Item -ItemType SymbolicLink -Path $Base -Target $other | Out-Null }
        elseif ($What -eq 'dead link') {
            # PowerShell 5.1 makes no link to something that is not there.
            $gone = Join-Path $Elsewhere 'gone'
            New-Item -ItemType Directory -Path $gone | Out-Null
            New-Item -ItemType SymbolicLink -Path $Base -Target $gone | Out-Null
            [IO.Directory]::Delete($gone)
        }
        elseif ($What -eq 'file') { Set-Content -LiteralPath $Base -Value 'x' }
        else { New-Item -ItemType Directory -Path $Base | Out-Null; if ($What -eq 'full folder') { Set-Content -LiteralPath (Join-Path $Base 'theirs') -Value 'x' } }
    }
    function Invoke-Protect([string]$There, [hashtable]$At = @{}, [switch]$InUse, [switch]$NoHold) {
        # Sets $Reply, $Changed (whose access was set) and $AtOther (what is at
        # the place a link leads to).
        Clear-Device
        New-Item -ItemType Directory -Path $other | Out-Null
        Set-Content -LiteralPath (Join-Path $other 'keep') -Value 'x'
        if ($There -ne 'nothing') { New-Item -ItemType Directory -Path $Base | Out-Null }
        if ($There -eq 'full') { Set-Content -LiteralPath (Join-Path $Base 'ours') -Value 'x' }
        $script:Notes = @()
        $script:Changed = @()
        $script:Moments = $At
        $script:NoHold = [bool]$NoHold
        $script:Reply = Protect-Item $Base -Folder -InUse:$InUse
        $script:AtOther = @(Get-ChildItem -LiteralPath $other -Force | ForEach-Object { $_.Name }) -join ','
        $script:Now = Get-Item -LiteralPath $Base -Force -ErrorAction SilentlyContinue
    }
    foreach ($use in $false, $true) {
        $which = if ($use) { ' (in use)' } else { '' }
        foreach ($what in 'link', 'dead link', 'folder', 'full folder', 'file') {
            Invoke-Protect 'nothing' @{ look = { Set-Taken $what } } -InUse:$use
            Test-Case "nothing there, then a $what${which}: refused, no access is changed" ($Reply.Contains("the access to $Base cannot be restricted") -and -not $Changed -and $AtOther -eq 'keep') "$Reply $Changed $AtOther"
            Invoke-Protect 'empty' @{ removal = { Set-Taken $what } } -InUse:$use
            Test-Case "an empty folder, a $what after its removal${which}: refused, no access is changed" ($Reply.Contains("the access to $Base cannot be restricted") -and -not $Changed -and $AtOther -eq 'keep') "$Reply $Changed $AtOther"
        }
        Invoke-Protect 'empty' @{ look = { Set-Taken 'link' } } -InUse:$use
        Test-Case "an empty folder, then a link${which}: the link is removed, the folder is new" (-not $Reply -and -not $Changed -and $AtOther -eq 'keep' -and -not $Now.LinkType) "$Reply $Changed $AtOther"
        Invoke-Protect 'full' @{ look = { Set-Taken 'link' } } -InUse:$use
        Test-Case "a folder, then a link${which}: refused, no access is changed" ((-not $Reply -or $Reply.Contains("$Base is a link")) -and [bool]$Reply -eq [bool]$Now.LinkType -and -not $Changed -and $AtOther -eq 'keep') "$Reply $Changed $AtOther"
        Invoke-Protect 'full' @{ removal = { Set-Taken 'link' } } -InUse:$use
        Test-Case "a folder that holds something, then a link${which}: refused, no access is changed" ($Reply.Contains("$Base is a link") -and -not $Changed -and $AtOther -eq 'keep') "$Reply $Changed $AtOther"
        # The file is made at the other place, then the path is the folder
        # again. Only Windows deletes the file wherever it is; elsewhere .NET
        # looks for it at its path.
        Invoke-Protect 'full' @{ removal = { Set-Taken 'link' }; hold = { [IO.Directory]::Delete($Base); [IO.Directory]::Move($aside, $Base) } } -InUse:$use
        Test-Case "a folder that is a link when it is held${which}: refused, no access is changed" ($Reply.Contains("$Base was exchanged") -and -not $Changed -and $(if ($env:OS -eq 'Windows_NT') { $AtOther -eq 'keep' } else { $AtOther -like '*keep' })) "$Reply $Changed $AtOther"
        Invoke-Protect 'full' @{ look = { Remove-Item -LiteralPath $Base -Recurse } } -InUse:$use
        Test-Case "a folder, then nothing${which}: a new one" (-not $Reply -and -not $Changed -and $Now) "$Reply $Changed"
        # Windows does not let anybody exchange a folder that is held.
        $script:Held = $false
        Invoke-Protect 'full' @{ hold = { try { Set-Taken 'link' } catch { $script:Held = $true } } } -InUse:$use
        Test-Case "a folder that is held, then a link${which}: refused, or not possible" ($AtOther -eq 'keep' -and $(if ($Held) { -not $Reply -and "$Changed" -eq 'ours' } else { $Reply.Contains("$Base is a link") -and -not $Changed })) "$Held $Reply $Changed $AtOther"
        Invoke-Protect 'full' @{} -InUse:$use
        Test-Case "a folder${which}: its access is set, and nothing is left in it" (-not $Reply -and "$Changed" -eq 'ours' -and (@(Get-ChildItem -LiteralPath $Base -Force | ForEach-Object { $_.Name }) -join ',') -eq 'ours') "$Reply $Changed"
        Invoke-Protect 'full' @{} -InUse:$use -NoHold
        Test-Case "a folder that cannot be held${which}: $(if ($use) { 'goes on' } else { 'refused' })" $(if ($use) { -not $Reply -and "$Changed" -eq 'ours' } else { $Reply.Contains('no room') -and -not $Changed }) "$Reply $Changed"
    }
    Invoke-Protect 'empty' @{ look = { Set-Taken 'full folder' } }
    Test-Case 'an empty folder, then one of another account that holds something: refused, no access is changed' ($Reply.Contains("$Base belongs to an account") -and -not $Changed) "$Reply $Changed"
    Clear-Device
    New-Item -ItemType Directory -Path $Base | Out-Null
    $h = Open-RealFolderHold $Base
    $said = ''
    try { [IO.File]::OpenRead($h.Name).Dispose() } catch { $said = $_.Exception.Message }
    Test-Case 'the file that holds a folder is there, and nobody else can open it' ([IO.File]::Exists($h.Name) -and $said) $said
    $h.Dispose()
    Test-Case 'it is gone when it is closed' (@(Get-ChildItem -LiteralPath $Base -Force).Count -eq 0)

    # ---- Folders that exist, with inherited access -------------------------
    foreach ($sid in 'S-1-5-32-544', 'S-1-5-18') {
        Clear-Device
        New-Item -ItemType Directory -Path $Logs | Out-Null
        Set-Content -LiteralPath $Log -Value 'earlier line'
        $o = @{ $Base = $sid; $Prov = $sid; $Logs = $sid; $Log = $sid }
        Invoke-Case $App $setup $o
        Test-Case "app: folders of $sid are restricted, the install goes on" ($Code -eq 0 -and ($Acls -join '|') -like "$chain|*") "$Code $Output"
        Invoke-Case $Posture $hub $o
        Test-Case "posture: folders of $sid are restricted, the install goes on" ($Code -eq 0 -and ($Acls -join '|') -like "$chain|*") "$Code $Output"
        Test-Case "posture: folders of ${sid}: nothing to report" ($Output -notmatch 'WARNING|belong')
        $doc = Get-Content -Raw -LiteralPath $Config | ConvertFrom-Json
        Test-Case "posture: folders of ${sid}: configuration" ($doc.user -ceq 'fleet' -and $doc.domain -ceq 'example.com' -and $doc.pin -ceq $Pin -and $doc.llm_api_key -ceq $Key)
        Test-Case "posture: folders of ${sid}: the earlier log is kept" ([IO.File]::ReadAllText($Log).StartsWith('earlier line'))
        $before = [IO.File]::ReadAllText($Config)
        Invoke-Case $Posture $same $o
        Test-Case "posture: folders of ${sid}: an update keeps the settings" ($Code -eq 0 -and [IO.File]::ReadAllText($Config) -ceq $before -and @($Events | Where-Object { $_ -like 'download *' }).Count -eq 0) "$Code $Output"
        Test-Case "posture: folders of ${sid}: an update restricts them again, and the files" (($Acls -join '|') -like "acl $Base|acl $Prov|acl $Config|acl $State|acl $Conf|acl $StateDir|acl $Logs|*") ($Acls -join '|')
    }

    # ---- An update never stops because of who made or left something -------
    # Each case is a device that was set up and gets the same version again.
    foreach ($case in @('an administrator', $Admin), @('an account unknown here', $User), @('an unreadable account', 'ERROR')) {
        foreach ($set in @(@($Base), @($Prov), @($Logs), @($Log), @($Config), @($State), @($Conf), @($StateDir)) + , @($Base, $Prov, $Logs, $Log, $Config, $State, $Conf, $StateDir)) {
            $label = "$(if ($set.Count -gt 1) { 'everything' } else { Split-Path -Leaf $set[0] }) of $($case[0])"
            Clear-Device
            Invoke-Case $Posture $hub
            $before = [IO.File]::ReadAllText($Config)
            $o = @{}
            foreach ($p in $set) { $o[$p] = $case[1] }
            Invoke-Case $Posture $same $o
            Test-Case "posture update: $label -> 0, settings kept" ($Code -eq 0 -and [IO.File]::ReadAllText($Config) -ceq $before -and $Output -notmatch 'WARNING') "$Code $Output"
            Test-Case "posture update: ${label}: taken over, one line each" ($Owned.Count -eq 0 -and [regex]::Matches($Output, 'now belongs to Administrators').Count -eq $set.Count -and [regex]::Matches([IO.File]::ReadAllText($Log), 'now belongs to Administrators').Count -eq $set.Count) "$($Owned.Keys) $Output"
            Test-NoSecret "posture update: $label"
        }
    }
    foreach ($p in $Base, $Prov, $Logs, $Log) {
        Clear-Device
        New-Item -ItemType Directory -Path $Logs | Out-Null
        Set-Content -LiteralPath $Log -Value 'earlier line'
        Invoke-Case $App $setup @{ $p = $Admin }
        Test-Case "app: $(Split-Path -Leaf $p) of an administrator is taken over, one line, the log goes on" ($Code -eq 0 -and $Owned.Count -eq 0 -and $Output -notmatch 'WARNING' -and [regex]::Matches([IO.File]::ReadAllText($Log), 'now belongs to Administrators').Count -eq 1 -and [IO.File]::ReadAllText($Log).StartsWith('earlier line')) "$Code $Output"
    }
    # Set up by the release before the Windows service: the launcher tells.
    Clear-Device
    Invoke-Case $Posture $hub
    $global:Registered = ''
    Set-Content -LiteralPath (Join-Path $Program 'Start-EdamamePosture.ps1') -Value '# launcher'
    Invoke-Case $Posture $same @{ $Base = $User; $Config = $User }
    Test-Case 'posture update: a device with the scheduled task -> 0' ($Code -eq 0 -and $Owned.Count -eq 0) "$Code $Output"
    # Set up with install-service and a configuration of its own: EDAMAME is
    # taken over, a prepared Provisioning is not.
    Clear-Device
    New-Item -ItemType Directory -Path (Join-Path $Base 'Posture') | Out-Null
    $global:Registered = 'C:\x\edamame_posture.exe service-run --conf C:\ProgramData\EDAMAME\Posture\edamame_posture.conf'
    Invoke-Case $Posture $hub @{ $Base = $User }
    Test-Case 'posture on a device set up with install-service -> 0' ($Code -eq 0 -and $Owned.Count -eq 0) "$Code $Output"
    Clear-Device
    New-Item -ItemType Directory -Path $Prov | Out-Null
    Set-Content -LiteralPath $Config -Value '{ "user": "x" }'
    $global:Registered = 'C:\x\edamame_posture.exe service-run --conf C:\ProgramData\EDAMAME\Posture\edamame_posture.conf'
    Test-Refusal 'posture on a device set up with install-service, Provisioning of a user' $hub @{ $Prov = $User } "$Prov belongs to an account" $Prov
    Test-Refusal 'posture on a device set up with install-service, posture.json of a user' $hub @{ $Config = $User } "$Config belongs to an account" $Config

    # Whatever else lies in the folders is not looked at and not touched.
    foreach ($case in @('posture', $Posture, $same), @('app', $App, $setup)) {
        Clear-Device
        Invoke-Case $Posture $hub
        $other = @((Join-Path $Prov 'posture.json.bak'), (Join-Path $Prov 'desktop.ini'), (Join-Path $Logs 'support.zip'), (Join-Path $Logs 'note.txt'), (Join-Path $Base 'note.txt'))
        $o = @{}
        foreach ($f in $other) { Set-Content -LiteralPath $f -Value 'x'; $o[$f] = $User }
        $link = Join-Path $Logs 'shortcut'
        New-Item -ItemType SymbolicLink -Path $link -Target $Elsewhere | Out-Null
        Invoke-Case $case[1] $case[2] $o
        Test-Case "$($case[0]): copies, a ZIP and a link that others left there -> 0" ($Code -eq 0 -and $Output -notmatch 'WARNING|belong') "$Code $Output"
        Test-Case "$($case[0]): they are left as they are" ($Owned.Count -eq $other.Count -and @($other | Where-Object { (Test-Path -LiteralPath $_) -and [IO.File]::ReadAllText($_).Trim() -eq 'x' }).Count -eq $other.Count -and (Test-Path -LiteralPath $link) -and @($Acls | Where-Object { $_.Substring(4) -in ($other + $link) }).Count -eq 0)
    }

    # Something that goes away while the script looks at it.
    foreach ($f in $Conf, $StateDir, $State, $Log) {
        Clear-Device
        New-Item -ItemType Directory -Path $Logs, $StateDir | Out-Null
        foreach ($g in $Conf, $State, $Log) { Set-Content -LiteralPath $g -Value '{ "version": "2.3.5" }' }
        Invoke-Case $Posture $hub @{ $f = 'GONE' }
        Test-Case "posture: $(Split-Path -Leaf $f) goes away during the check -> 0" ($Code -eq 0 -and $Output -notmatch 'WARNING|not a log file') "$Code $Output"
    }
    Clear-Device
    New-Item -ItemType Directory -Path $Logs | Out-Null
    $f = Join-Path $Logs 'edamame-bundle-2.3.5.log'
    Set-Content -LiteralPath $f -Value 'x'
    Invoke-Case $App $setup @{ $f = 'GONE' }
    Test-Case 'app: a log goes away during the check -> 0' ($Code -eq 0 -and $Output -notmatch 'WARNING|not a log file') "$Code $Output"

    # ---- What an administrator has to look at first ------------------------
    # A device that was not set up, with something prepared by an account that
    # is not an administrator.
    foreach ($p in @($Base, $Prov) + $kept) {
        Clear-Device
        New-Item -ItemType Directory -Path $Logs, $StateDir | Out-Null
        foreach ($f in $Config, $State, $Conf) { Set-Content -LiteralPath $f -Value '{ "user": "x" }' }
        $leaf = Split-Path -Leaf $p
        Test-Refusal "posture: $leaf of a user" $hub @{ $p = $User } "$p belongs to an account that is not an administrator of this device (owner: $User)" $p
        $first = $Output.IndexOf("icacls `"$p`" /setowner `"*S-1-5-32-544`" /T")
        Test-Case "posture: $leaf of a user: the advice is to give it to Administrators, then to delete it" ($first -gt 0 -and $Output.IndexOf('delete it') -gt $first) $Output
        Test-Refusal "posture: the owner of $leaf cannot be read" $hub @{ $p = 'ERROR' } '(owner: not readable)' $p
        Test-Refusal "posture: the access to $leaf cannot be set" $hub @{ $p = 'FIXED' } "the access to $p cannot be restricted" $p
        Invoke-Case $Posture $hub @{ $p = $Admin }
        Test-Case "posture: $leaf of an administrator is taken over -> 0" ($Code -eq 0 -and $Owned.Count -eq 0 -and $Output.Contains("$p now belongs to Administrators (owner before: $Admin)")) "$Code $Output"
    }
    Clear-Device
    New-Item -ItemType Directory -Path $Base | Out-Null
    Test-Refusal 'posture: an empty EDAMAME of a user' $hub @{ $Base = $User } "$Base belongs to an account" $Base

    # Links are refused on every device.
    foreach ($known in $false, $true) {
        foreach ($p in @($Base, $Prov) + $kept) {
            foreach ($type in @('SymbolicLink') + $(if ($p -in $Config, $State, $Conf) { 'HardLink' })) {
                Clear-Device
                Invoke-Case $Posture $hub
                if (-not $known) { $global:Registered = '' }
                Set-Link $p $type
                Test-Refusal "posture: $(Split-Path -Leaf $p) is a link ($type, set up: $known)" $hub @{} "$p is a link" $p
            }
        }
        foreach ($p in $Base, $Prov) {
            Clear-Device
            if ($known) { $global:Registered = "x --conf $Conf" }
            if ($p -eq $Prov) { New-Item -ItemType Directory -Path $Base | Out-Null }
            Set-Content -LiteralPath $p -Value 'x'
            Test-Refusal "posture: $(Split-Path -Leaf $p) is a file (set up: $known)" $hub @{} "$p is not a folder" $p
        }
    }

    # ---- A log never stops an installation ---------------------------------
    foreach ($case in @('posture', $Posture, $hub), @('app', $App, $setup)) {
        $name = $case[0]
        foreach ($why in $User, 'ERROR', 'FIXED', 'link', 'file') {
            Clear-Device
            New-Item -ItemType Directory -Path $Logs | Out-Null
            Set-Content -LiteralPath $Log -Value 'x'
            $o = @{}
            if ($why -eq 'link') { Set-Link $Logs }
            elseif ($why -eq 'file') { Remove-Item -LiteralPath $Logs -Recurse; Set-Content -LiteralPath $Logs -Value 'x' }
            else { $o[$Logs] = $why }
            Test-NoLog "${name}: Logs cannot be used ($why)" $case[1] $case[2] $o $Logs
            Test-Case "${name}: Logs cannot be used ($why): nothing written there" (@(Get-ChildItem -LiteralPath $Elsewhere -Recurse -File).Count -le 1 -and ($why -eq 'file' -or [IO.File]::ReadAllText($Log).Trim() -eq 'x'))
        }
        # A log file that is a link, or another account's, is started again.
        foreach ($why in $User, 'SymbolicLink', 'HardLink') {
            $files = @($Log) + $(if ($name -eq 'app') { (Join-Path $Logs 'edamame-bundle-2.3.6.log'), (Join-Path $Logs 'edamame-bundle-2.3.6_000_Helper.log') } else { Join-Path $Logs 'launcher.log' })
            foreach ($f in $files) {
                Clear-Device
                New-Item -ItemType Directory -Path $Logs | Out-Null
                foreach ($g in $files) { Set-Content -LiteralPath $g -Value 'planted' }
                $o = @{}
                if ($why -eq $User) { $o[$f] = $User } else { Set-Link $f $why }
                Invoke-Case $case[1] $case[2] $o
                $leaf = Split-Path -Leaf $f
                Test-Case "${name}: $leaf ($why) is started again -> 0" ($Code -eq 0 -and $Output.Contains("$f was not a log file of this device and was deleted") -and -not ((Test-Path -LiteralPath $f) -and [IO.File]::ReadAllText($f).Contains('planted'))) "$Code $Output"
                Test-Case "${name}: $leaf ($why): the other files and the target are as they were" ([IO.File]::ReadAllText($Log).Contains("edamame-$name") -and @($files | Where-Object { $_ -ne $f -and -not [IO.File]::ReadAllText($_).StartsWith('planted') }).Count -eq 0 -and
                    @(Get-ChildItem -LiteralPath $Elsewhere | Where-Object { [IO.File]::ReadAllText($_.FullName).Trim() -ne 'planted' }).Count -eq 0)
            }
        }
    }
    # Without a log file the output of the programs is in the output.
    Clear-Device
    New-Item -ItemType Directory -Path $Logs | Out-Null
    Invoke-Case $Posture $hub @{ $Logs = $User }
    Test-Case 'posture: without a log file the output shows what the program says' ($Code -eq 0 -and $Output.Contains('the program says install-service')) "$Code $Output"

    # The app has nothing but its log there: it never stops because of it.
    foreach ($why in $User, 'ERROR', 'FIXED', 'link', 'file') {
        foreach ($d in $Base, $Prov) {
            Clear-Device
            New-Item -ItemType Directory -Path $Logs | Out-Null
            Set-Content -LiteralPath $Log -Value 'x'
            $o = @{}
            if ($why -eq 'link') { Set-Link $d }
            elseif ($why -eq 'file') { Remove-Item -LiteralPath $d -Recurse; Set-Content -LiteralPath $d -Value 'x' }
            else { $o[$d] = $why }
            Test-NoLog "app: $(Split-Path -Leaf $d) cannot be used ($why)" $App $setup $o $d
            $before = Get-State
            Invoke-Case $App @{ Action = 'uninstall' } $o
            Test-Case "app uninstall: $(Split-Path -Leaf $d) cannot be used ($why) -> 0, without a log file" ($Code -eq 0 -and $Events -contains 'start bundle.exe /uninstall /quiet /norestart' -and $Output.Contains('no log file is written') -and (Get-State) -ceq $before) "$Code $Output $($Events -join '|')"
        }
    }
    foreach ($p in $kept) {
        Clear-Device
        Invoke-Case $Posture $hub
        Invoke-Case $App $setup @{ $p = $User }
        Test-Case "app: $(Split-Path -Leaf $p) of a user is not its business -> 0, with a log" ($Code -eq 0 -and $Output -notmatch 'WARNING' -and $Owned.Count -eq 1) "$Code $Output"
    }

    # ---- A provider without its key ----------------------------------------
    Clear-Device
    Invoke-Case $Posture $hub
    $before = [IO.File]::ReadAllText($Config)
    Invoke-Case $Posture ($same + @{ LlmProvider = 'openai' })
    Test-Case 'posture: a new provider without a key -> 2, configuration as it was' ($Code -eq 2 -and [IO.File]::ReadAllText($Config) -ceq $before) "$Code $Output"

    # ---- Uninstall ---------------------------------------------------------
    foreach ($p in $Base, $Prov, $Config) {
        $leaf = Split-Path -Leaf $p
        Clear-Device
        Invoke-Case $Posture $hub
        Set-Link $p
        $before = Get-State
        Invoke-Case $Posture @{ Action = 'uninstall' }
        Test-Case "posture uninstall, $leaf is a link -> 10, the program and the service are gone" ($Code -eq 10 -and $Output.Contains("$p is a link") -and -not (Test-Path -LiteralPath $Program) -and $Events -contains 'posture uninstall-service') "$Code $Output"
        Test-Case "posture uninstall, $leaf is a link: nothing deleted or written there" ((Get-State) -ceq $before)
        Clear-Device
        Invoke-Case $Posture $hub
        Invoke-Case $Posture @{ Action = 'uninstall' } @{ $p = $User }
        Test-Case "posture uninstall, $leaf of another account -> 0, the settings are deleted" ($Code -eq 0 -and -not (Test-Path -LiteralPath $Program) -and @($kept | Where-Object { Test-Path -LiteralPath $_ }).Count -eq 0) "$Code $Output"
    }
    Clear-Device
    Invoke-Case $Posture $hub
    Invoke-Case $Posture @{ Action = 'uninstall' }
    Test-Case 'posture uninstall -> 0' ($Code -eq 0 -and -not (Test-Path -LiteralPath $Program)) "$Code $Output"
    Test-Case 'posture uninstall: only the log is left' ((@(Get-ChildItem -LiteralPath $Prov -Recurse -Force | ForEach-Object { $_.Name }) -join ',') -eq 'Logs,provisioning.log')
    Invoke-Case $App @{ Action = 'uninstall' }
    Test-Case 'app uninstall -> 0, with its log' ($Code -eq 0 -and $Events -contains "start bundle.exe /uninstall /quiet /norestart /log `"$(Join-Path $Logs 'edamame-bundle-uninstall.log')`"") "$Code $($Events -join '|')"

    # ---- The three Windows scripts share the folder functions --------------
    $texts = @{}
    foreach ($f in 'windows/Install-EdamamePosture.ps1', 'windows/Install-EdamameApp.ps1', 'ninjaone/Invoke-EdamameNinjaOne.ps1') {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot "../scripts/$f"), [ref]$null, [ref]$null)
        foreach ($d in $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) { $texts[$d.Name] = @($texts[$d.Name] | Where-Object { $_ }) + $d.Extent.Text }
    }
    foreach ($f in 'Get-RestrictedAcl', 'Set-RestrictedAcl', 'New-RestrictedFolder', 'Open-FolderHold', 'Get-OwnerSid', 'Get-AdministratorSid', 'Get-PathProblem', 'Protect-Item') {
        Test-Case "$f is the same in the three scripts" ($texts[$f].Count -eq 3 -and @($texts[$f] | Select-Object -Unique).Count -eq 1)
    }
    foreach ($f in 'Get-ServiceCommand', 'Initialize-Log') { Test-Case "$f is the same in its two scripts" ($texts[$f].Count -eq 2 -and $texts[$f][0] -ceq $texts[$f][1]) }
} finally {
    Remove-Item -LiteralPath $Work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
if ($script:Fails) { Write-Host "$($script:Fails) FAILURE(S)"; exit 1 }
Write-Host 'ALL PASSED'
exit 0
