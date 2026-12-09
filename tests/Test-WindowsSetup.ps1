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
# Exercise the actual native argument boundary with Windows PowerShell, including spaces,
# an embedded quote, a trailing backslash, and an explicitly empty argument.
. $script -Action Plan -StateDirectory $temp | Out-Null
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
