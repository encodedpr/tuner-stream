$ErrorActionPreference = 'Stop'
$script = Join-Path (Split-Path $PSScriptRoot -Parent) 'Setup-WindowsTV.ps1'
$temp = Join-Path ([IO.Path]::GetTempPath()) ('tv setup tests ' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $temp | Out-Null
function Assert-True($condition, $message) { if (-not $condition) { throw $message } }
function Assert-Fails([scriptblock]$body, [string]$pattern) {
    try { & $body; throw 'Expected failure did not occur' }
    catch { if ($_.Exception.Message -notmatch $pattern) { throw } }
}
Assert-True (Test-Path -LiteralPath $script) 'Windows setup script is missing'
$plan = & $script -Action Plan -StateDirectory $temp -UsbVendorId 1234 -UsbProductId abcd
Assert-True ($plan.VmName -eq 'TunerStream') 'Expected a dedicated VM default'
Assert-True ($plan.Network.BindAddress -eq '127.0.0.1') 'Management and RTSP must default to loopback'
Assert-True ($plan.Network.SshPort -ne $plan.Network.RtspPort) 'Forwarded ports must differ'
Assert-True ($plan.ProducerIndependent -eq $true) 'Producer must remain independent'
Assert-True ($plan.Dependencies.Debian.Sha256 -match '^[a-f0-9]{64}$') 'Debian input must be pinned'
$custom = & $script -Action Plan -MemoryMiB 4096 -CpuCount 2 -DiskMiB 24576 -GuestRtspPort 15554 -GuestPrefix '/srv/tv-app' -GuestStateDirectory '/srv/tv-state' -VmHostname 'receiver.local' -GuestLocale es_ES -GuestCountry ES -GuestTimeZone UTC
Assert-True ($custom.Resources.MemoryMiB -eq 4096 -and $custom.Resources.CpuCount -eq 2 -and $custom.Resources.DiskMiB -eq 24576) 'VM resource settings must be configurable'
Assert-True ($custom.Guest.RtspPort -eq 15554 -and $custom.Guest.Prefix -eq '/srv/tv-app' -and $custom.Guest.StateDirectory -eq '/srv/tv-state') 'Guest service settings must be configurable'
Assert-True ($custom.Guest.Locale -eq 'es_ES' -and $custom.Guest.Country -eq 'ES' -and $custom.Guest.Hostname -eq 'receiver.local') 'Guest regional settings must be configurable'
Assert-True (-not (Test-Path -LiteralPath (Join-Path $temp 'state.json'))) 'Plan must not create installation state'
Assert-Fails { & $script -Action Plan -UsbVendorId '20;whoami' } 'vendor|four|hex|validate'
Assert-Fails { & $script -Action Plan -SshPort 8554 -RtspPort 8554 } 'different|distinct|same'
$playlist = Join-Path $temp 'antenna channels.m3u'
[IO.File]::WriteAllText($playlist, "#EXTM3U`n#EXTINF:-1,Test`nrtsp://127.0.0.1:8554/?freq=491`n")
$connect = & $script -Action Connect -PlaylistPath $playlist -PlayerPath 'C:\Program Files\VideoLAN\VLC\vlc.exe' -NoLaunch -StateDirectory $temp
Assert-True ($connect.Playlist -eq $playlist) 'A path containing spaces must stay intact'
Assert-True ($connect.Arguments -contains '--rtsp-tcp') 'Client must use RTSP/TCP through NAT'
Assert-True ($connect.Arguments[-1] -eq $playlist) 'Playlist must be a single argument'
Assert-True (-not (Test-Path -LiteralPath (Join-Path $temp 'state.json'))) 'Connect must not provision a VM'
Assert-True (-not (Test-Path -LiteralPath (Join-Path $temp 'logs'))) 'Plan and Connect-NoLaunch must not create logs'
# Exercise the actual native argument boundary with Windows PowerShell, including spaces,
# an embedded quote, a trailing backslash, and an explicitly empty argument.
. $script -Action Plan -StateDirectory $temp | Out-Null
# Execute the real Setup branch with a minimal guest whose nonroot systemctl has no bus.
$setupTokens=$null; $setupErrors=$null
$setupAst=[Management.Automation.Language.Parser]::ParseFile($script,[ref]$setupTokens,[ref]$setupErrors)
$setupClause=$setupAst.EndBlock.Statements | Where-Object {
    $_ -is [Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -eq '$Action -eq ''Setup'''
}
Assert-True ($null -ne $setupClause) 'Setup branch was not found'
$setupText=$setupClause.Clauses[0].Item2.Extent.Text
$setupBody=[scriptblock]::Create($setupText.Substring(1,$setupText.Length-2))
function Test-MinimalGuestSetup([string]$ServiceState,[bool]$Listening,[string]$Stage='guest-ready') {
    $StateDirectory=Join-Path $temp ('minimal guest '+[guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $StateDirectory | Out-Null
    $statePath=Join-Path $StateDirectory 'state.json'
    [pscustomobject]@{VmName='Test';VmUuid='synthetic-vm';Stage=$Stage;GuestUser='tvsetup';SshPort=2229;RtspPort=8555;GuestRtspPort=15554} |
        ConvertTo-Json | Set-Content -LiteralPath $statePath
    $script:vbox='synthetic-vbox'
    $commands=New-Object 'Collections.Generic.List[string]'
    function Protect-Directory { }
    function Get-VMInfo { }
    function Start-VM { }
    function Wait-Guest { }
    function Save-State { }
    function Get-GuestHome { return '/var/lib/tvsetup' }
    function Copy-ToGuest { }
    function Start-Sleep { }
    function Invoke-Guest($State,[string]$Command) {
        $commands.Add($Command)
        if ($Command -match ' devices$') { return '{"devices":[{"adapter":0,"frontend":0,"streamable":true}]}' }
        if ($Command -match 'systemctl is-active tv-stream.service') {
            if ($Command.StartsWith('sudo -n systemctl')) { $ServiceState }
            else { 'Failed to connect to system scope bus via local transport: No such file or directory' }
        }
        if ($Command -match '^ss |; ss ' -and $Listening) { 'LISTEN 0 10 0.0.0.0:15554 0.0.0.0:*' }
    }
    $result=& $setupBody
    Assert-True ($result.Stage -eq 'ready') 'Minimal guest setup must finish without a system D-Bus socket'
    $expected=if($Stage -eq 'ready'){1}else{2}
    Assert-True (@($commands | Where-Object {$_ -match '^sudo -n systemctl is-active tv-stream.service'}).Count -eq $expected) 'Both ownership and readiness must use privileged service queries'
    Assert-True (@($commands | Where-Object {$_ -match 'sport = :15554'}).Count -eq $expected) 'Service checks must use the saved guest RTSP port'
}
Test-MinimalGuestSetup 'active' $true
Test-MinimalGuestSetup 'active' $true 'ready'
Assert-Fails { Test-MinimalGuestSetup 'inactive' $true } 'occupied by another service'
Assert-Fails { Test-MinimalGuestSetup 'inactive' $false } 'not active'
Assert-Fails { Test-MinimalGuestSetup 'active' $false } 'not listening'
$managedStart=$setupAst.EndBlock.Statements | Where-Object { $_.Extent.Text.StartsWith('if (-not $script:vbox)') }
$managedBody=[scriptblock]::Create($setupAst.Extent.Text.Substring($managedStart.Extent.StartOffset))
function Test-ManagedRecovery([string]$Action,[object[]]$Probes) {
    $StateDirectory=Join-Path $temp ('recovery '+[guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $StateDirectory | Out-Null
    $statePath=Join-Path $StateDirectory 'state.json'
    $logPath=Join-Path $StateDirectory 'operation.log'
    $PlaylistPath=$playlist; $ScanTable=$playlist
    $state=[pscustomobject]@{VmName='Test';VmUuid='synthetic-vm';Stage='ready';GuestPrefix='/opt/tv-stream';GuestStateDirectory='/var/lib/tv-stream';GuestRtspPort=15554}
    $state | ConvertTo-Json | Set-Content -LiteralPath $statePath
    $calls=New-Object 'Collections.Generic.List[string]'
    $probe=[pscustomobject]@{index=-1;current=$null;restarts=0}
    function Start-VM { }
    function Get-VMInfo { @{VMState='running'} }
    function Wait-Guest { }
    function Start-Sleep { }
    function Get-GuestHome { '/var/lib/tvsetup' }
    function Copy-ToGuest { $calls.Add('copy') }
    function Read-GuestExport { }
    function Open-Playlist { $calls.Add('play'); [pscustomobject]@{Player='synthetic-player'} }
    function Invoke-Guest($State,[string]$Command) {
        $calls.Add($Command)
        if ($Command -match ' devices$') {
            $probe.index++
            $probe.current=$Probes[[Math]::Min($probe.index,$Probes.Count-1)]
            if ($probe.current.broken) { throw 'synthetic-private-command-output' }
            if ($probe.current.malformed) { return 'not-json' }
            return (@{devices=@($probe.current.devices)} | ConvertTo-Json -Depth 5)
        }
        if ($Command -match ' status ') { return (@{devices=@();service=@{state='failed'}} | ConvertTo-Json) }
        if ($Command -eq 'sudo -n systemctl --no-block restart tv-stream.service') {
            $probe.restarts++
            if ($probe.current.restartFails) { throw 'synthetic-private-command-output' }
            return
        }
        if ($Command -match 'systemctl is-active tv-stream.service') {
            $probe.current.service
            if ($probe.current.listening) { 'LISTEN 0 10 0.0.0.0:15554 0.0.0.0:*' }
        }
    }
    try { $result=& $managedBody }
    catch {
        Assert-True ($probe.index -lt 3 -and $probe.restarts -le 1 -and $calls -notcontains 'play' -and $calls -notcontains 'copy') 'Failed health checks must be bounded and prevent playback/scanning'
        $failureLog=Get-Content -LiteralPath $logPath -Raw
        Assert-True ($failureLog -match '\[ERROR\]' -and $failureLog -notmatch 'synthetic-private-command-output') 'Final failures must be logged without raw remote output'
        if ($probe.current.devices.Count -eq 0 -or $probe.current.broken) { Assert-True ($probe.restarts -eq 0) 'Do not restart for missing devices or a failed query' }
        throw
    }
    return [pscustomobject]@{result=$result;probes=$probe.index+1;restarts=$probe.restarts;calls=$calls;logPath=$logPath}
}
$healthy=@{devices=@(@{adapter=0;frontend=0;streamable=$true});service='active';listening=$true}
$missing=@{devices=@();service='failed';listening=$false}
$inactive=@{devices=$healthy.devices;service='failed';listening=$false}
$unbound=@{devices=$healthy.devices;service='active';listening=$false}
Assert-Fails { Test-ManagedRecovery 'Watch' @($missing) } 'No Linux DVB tuner.*last resort'
$recovered=Test-ManagedRecovery 'Watch' @($missing,$healthy)
Assert-True ($recovered.probes -eq 2 -and $recovered.restarts -eq 0 -and $recovered.calls -contains 'play') 'Transient missing devices should retry without restarting a service'
$recovered=Test-ManagedRecovery 'Start' @($inactive,$inactive,$healthy)
Assert-True ($recovered.probes -eq 3 -and $recovered.restarts -eq 1) 'An unhealthy producer should restart only once before the final retry'
$recovered=Test-ManagedRecovery 'Watch' @($unbound,$unbound,$healthy)
Assert-True ($recovered.restarts -eq 1) 'An active producer without its saved RTSP listener should recover once'
Assert-Fails { Test-ManagedRecovery 'Watch' @($inactive) } 'not active'
Assert-Fails { Test-ManagedRecovery 'Watch' @($unbound) } 'not listening'
Assert-Fails { Test-ManagedRecovery 'Watch' @(@{broken=$true}) } 'Could not query'
Assert-Fails { Test-ManagedRecovery 'Watch' @(@{malformed=$true}) } 'Could not query'
Assert-Fails { Test-ManagedRecovery 'Watch' @(@{devices=@(@{adapter=0;frontend=0;streamable=$false})}) } 'lack usable'
$recovered=Test-ManagedRecovery 'Start' @($inactive,@{devices=$healthy.devices;service='failed';listening=$false;restartFails=$true},$healthy)
Assert-True ($recovered.restarts -eq 1 -and (Get-Content -LiteralPath $recovered.logPath -Raw) -notmatch 'synthetic-private-command-output') 'Restart failure must still lead to a bounded final probe without logging private output'
$scan=Test-ManagedRecovery 'Scan' @(@{devices=@(@{adapter=0;frontend=0;streamable=$false});service='inactive';listening=$false})
Assert-True ($scan.restarts -eq 0 -and $scan.calls -contains 'copy') 'Scanning needs its selected frontend, not an active stream service or matching DVR triplet'
Assert-Fails { Test-ManagedRecovery 'Scan' @(@{devices=@(@{adapter=1;frontend=0;streamable=$true})}) } 'Selected DVB frontend'
$status=Test-ManagedRecovery 'Status' @($missing)
Assert-True ($status.probes -eq 0 -and $status.restarts -eq 0 -and ($status.result.Producer | ConvertFrom-Json).service.state -eq 'failed') 'Status must report unhealthy state without attempting recovery'
$log=Get-Content -LiteralPath $recovered.logPath -Raw
Assert-True ($log -match '\[DEBUG\]' -and $log -match '\[INFO\]' -and $log -match '\[WARN\]' -and $log -notmatch 'synthetic-private-command-output') 'Report logs must include levels without raw command output'
$logPath=Join-Path $temp 'log-levels.log'; $LogLevel='error'; $Action='Status'
$console=(& { Write-Log DEBUG 'hidden detail'; Write-Log WARN 'hidden warning'; Write-Log ERROR 'visible error' } 6>&1 | Out-String)
Assert-True ($console -notmatch 'hidden detail|hidden warning' -and $console -match 'visible error') 'Console log filtering must accept lowercase levels'
Assert-True ((Get-Content -LiteralPath $logPath -Raw) -match 'hidden detail') 'Report file must retain debug messages'
$LogLevel='INFO'; $Action='Plan'
$trapAst=$setupAst.Find({param($node) $node -is [Management.Automation.Language.TrapStatementAst]},$true)
$loggingFailureTest=[scriptblock]::Create("function Write-Log { throw 'synthetic-log-failure' }; trap " + $trapAst.Body.Extent.Text + "; throw 'synthetic-original-operation'")
Assert-Fails { & $loggingFailureTest } 'synthetic-original-operation'
$network=@{nic1='nat';nic2='none';'Forwarding(0)'='ssh,tcp,127.0.0.1,2229,,22';'Forwarding(1)'='rtsp,tcp,127.0.0.1,8555,,8554'}
Assert-LocalVmNetworking $network 2229 8555 8554
$network.nic2='bridged'
Assert-Fails { Assert-LocalVmNetworking $network 2229 8555 8554 } 'NAT|network'
$network.nic2='none'
$network['Forwarding(1)']='rtsp,tcp,0.0.0.0,8555,,8554'
Assert-Fails { Assert-LocalVmNetworking $network 2229 8555 8554 } 'loopback|forward'
$network['Forwarding(1)']='rtsp,tcp,127.0.0.1,8555,,9999'
Assert-Fails { Assert-LocalVmNetworking $network 2229 8555 8554 } 'forward|port'
$protected=Join-Path $temp 'protected state'
Protect-Directory $protected
Protect-Directory $protected
$protectedAcl=Get-Acl -LiteralPath $protected
Assert-True $protectedAcl.AreAccessRulesProtected 'Private state must disable inherited access'
Assert-True (@($protectedAcl.Access | Where-Object {$_.AccessControlType -eq 'Allow'}).Count -eq 2) 'Only the current user and SYSTEM should have private state access'
$echoScript=Join-Path $temp 'echo arguments.ps1'
$echoOutput=Join-Path $temp 'native output.json'
[IO.File]::WriteAllText($echoScript,'param([string]$Output,[string]$Value,[string]$Empty) [IO.File]::WriteAllText($Output,(@($Value,$Empty)|ConvertTo-Json -Compress))')
$sample='a space "quoted" and trailing\'
Start-Native (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe') @('-NoProfile','-File',$echoScript,$echoOutput,$sample,'') -Wait
$echo=Get-Content -LiteralPath $echoOutput -Raw | ConvertFrom-Json
Assert-True ($echo[0] -ceq $sample -and $echo[1] -ceq '') 'Native argv quoting changed the data'
$oldEncoding=[Console]::OutputEncoding
try {
    [Console]::OutputEncoding=[Text.Encoding]::GetEncoding(437)
    $unicode=[string][char]0x00e9+[char]0x65e5
    $captured=Invoke-Native (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe') @('-NoProfile','-Command','[Console]::Write([string][char]0x00e9+[char]0x65e5)')
    Assert-True (($captured -join '') -ceq $unicode) 'Native UTF-8 channel names were corrupted'
    Assert-True ([Console]::OutputEncoding.CodePage -eq 437) 'Original console encoding was not restored'
} finally { [Console]::OutputEncoding=$oldEncoding }
$tokens=$null; $errors=$null
[Management.Automation.Language.Parser]::ParseFile($script,[ref]$tokens,[ref]$errors) | Out-Null
Assert-True ($errors.Count -eq 0) 'PowerShell parse errors'
Write-Output 'PASS: Windows plans, input validation, isolated playback and parsing'
Write-Output "Test artifacts retained at $temp"
