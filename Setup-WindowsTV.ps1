#requires -Version 5.1
<# Windows-only setup/launcher. Linux producer sources remain independently usable. #>
[CmdletBinding()]
param(
    [ValidateSet('Plan','Setup','Start','Watch','Status','Scan','Connect')][string]$Action = 'Plan',
    [string]$StateDirectory = (Join-Path $env:LOCALAPPDATA 'TunerStream'),
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$')][string]$VmName = 'TunerStream',
    [string]$ExistingVm,
    [ValidatePattern('^$|^[0-9a-fA-F]{4}$')][string]$UsbVendorId = '',
    [ValidatePattern('^$|^[0-9a-fA-F]{4}$')][string]$UsbProductId = '',
    [ValidateRange(1024,65535)][int]$SshPort = 2229,
    [ValidateRange(1024,65535)][int]$RtspPort = 8555,
    [ValidateRange(1024,65535)][int]$GuestRtspPort = 8554,
    [ValidateRange(512,262144)][int]$MemoryMiB = 2048,
    [ValidateRange(1,64)][int]$CpuCount = 1,
    [ValidateRange(4096,2097152)][int]$DiskMiB = 12288,
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9.-]{0,252}$')][string]$VmHostname = 'tuner-stream.local',
    [ValidatePattern('^[a-z]{2}_[A-Z]{2}$')][string]$GuestLocale = 'en_US',
    [ValidatePattern('^$|^[A-Z]{2}$')][string]$GuestCountry = '',
    [ValidatePattern('^[A-Za-z0-9_+./-]+$')][string]$GuestTimeZone = 'UTC',
    [ValidatePattern('^/[^\r\n\x00]+$')][string]$GuestPrefix = '/opt/tv-stream',
    [ValidatePattern('^/[^\r\n\x00]+$')][string]$GuestStateDirectory = '/var/lib/tv-stream',
    [ValidatePattern('^/[^\r\n\x00]+$')][string]$GuestConfig = '/etc/tv-stream/producer.env',
    [ValidatePattern('^[a-z_][a-z0-9_-]{0,30}$')][string]$GuestUser = 'tvsetup',
    [string]$IdentityFile,
    [string]$IsoPath,
    [string]$ProducerBinary,
    [ValidatePattern('^$|^[0-9a-fA-F]{64}$')][string]$ProducerBinarySha256 = '',
    [string]$PlaylistPath,
    [string]$PlayerPath,
    [string]$ScanTable,
    [ValidateRange(0,63)][int]$Adapter = 0,
    [ValidateRange(0,63)][int]$Frontend = 0,
    [ValidatePattern('^$|^[A-Z]{2}$')][string]$Country = '',
    [string]$Lnb,
    [ValidateRange(0,255)][int]$Satellite = 0,
    [ValidateRange(60,7200)][int]$InstallTimeoutSeconds = 2400,
    [ValidateSet('DEBUG','INFO','WARN','ERROR')][string]$LogLevel = 'INFO',
    [string]$LogFile,
    [switch]$NoLaunch
)
$ErrorActionPreference = 'Stop'
if ($SshPort -eq $RtspPort) { throw 'SSH and RTSP ports must be different.' }
if ([bool]$UsbVendorId -ne [bool]$UsbProductId) { throw 'Supply both USB vendor and product IDs (four hex digits each).' }
$dependencies = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'dependencies.json') -Raw | ConvertFrom-Json
$StateDirectory = [IO.Path]::GetFullPath($StateDirectory)
$privateDir = Join-Path $StateDirectory 'private'
$statePath = Join-Path $StateDirectory 'state.json'
$cache = Join-Path $StateDirectory 'downloads'
$producerDir = Join-Path $PSScriptRoot 'producer'
$logPath = if ($LogFile) { [IO.Path]::GetFullPath($LogFile) } else { Join-Path $StateDirectory ('logs\setup-' + [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ') + '-' + [guid]::NewGuid().ToString('N') + '.log') }
function Write-Log([ValidateSet('DEBUG','INFO','WARN','ERROR')][string]$Level,[string]$Message) {
    if ($Action -eq 'Plan' -or ($Action -eq 'Connect' -and $NoLaunch)) { return }
    $Level=$Level.ToUpperInvariant()
    $line = [DateTime]::UtcNow.ToString('o') + ' [' + $Level + '] ' + $Message
    [IO.Directory]::CreateDirectory((Split-Path $logPath -Parent)) | Out-Null
    [IO.File]::AppendAllText($logPath,$line + "`n",[Text.UTF8Encoding]::new($false))
    $levels=@('DEBUG','INFO','WARN','ERROR')
    if ($levels.IndexOf($Level) -ge $levels.IndexOf($LogLevel.ToUpperInvariant())) { Write-Host $line }
}
trap {
    try {
        if (Get-Command Write-Log -CommandType Function -ErrorAction SilentlyContinue) {
            Write-Log ERROR ('Action ' + $Action + ' failed. Review the terminal error locally; raw command output is not included in this log.')
        }
    } catch { Write-Warning 'Could not write the report log; the original error follows.' }
    break
}
function Find-Executable([string]$Name, [string]$Fallback) {
    $cmd = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    if ($Fallback -and (Test-Path -LiteralPath $Fallback -PathType Leaf)) { return $Fallback }
    return $null
}
function Invoke-Native([string]$Exe, [string[]]$Arguments) {
    $previousEncoding=[Console]::OutputEncoding
    try {
        [Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
        $output = & $Exe @Arguments 2>&1
        $code = $LASTEXITCODE
    } finally { [Console]::OutputEncoding=$previousEncoding }
    if ($code -ne 0) {
        Write-Log DEBUG ('A native command exited with code ' + $code + '; command arguments and output omitted.')
        throw "$([IO.Path]::GetFileName($Exe)) failed (exit $code): $($output -join [Environment]::NewLine)"
    }
    return $output
}
function Quote-WindowsArgument([string]$Value) {
    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') { return $Value }
    return '"' + (($Value -replace '(\\*)"','$1$1\"') -replace '(\\+)$','$1$1') + '"'
}
function Start-Native([string]$Exe,[string[]]$Arguments,[switch]$Visible,[switch]$Wait) {
    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = $Exe
    $info.Arguments = ($Arguments | ForEach-Object { Quote-WindowsArgument $_ }) -join ' '
    $info.UseShellExecute = $false
    $info.CreateNoWindow = -not $Visible
    if (-not $Visible) { $info.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden }
    $process = [Diagnostics.Process]::Start($info)
    if ($Wait) { $process.WaitForExit(); if ($process.ExitCode -notin @(0,3010)) { throw "Installer exited $($process.ExitCode)" }; return }
    return $process
}
function Protect-Directory([string]$Path) {
    New-Item -ItemType Directory -Path $Path -Force | Out-Null
    # Set only the DACL; copying the complete descriptor can request audit privileges on reruns.
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true,$false)
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    foreach ($identity in @($sid, (New-Object Security.Principal.SecurityIdentifier 'S-1-5-18'))) {
        $rule = New-Object Security.AccessControl.FileSystemAccessRule($identity,'FullControl','ContainerInherit,ObjectInherit','None','Allow')
        $acl.AddAccessRule($rule)
    }
    $directory=New-Object IO.DirectoryInfo $Path
    if ($PSVersionTable.PSEdition -eq 'Core') {
        [IO.FileSystemAclExtensions]::SetAccessControl($directory,$acl)
    } else { $directory.SetAccessControl($acl) }
}
function Save-State($State) {
    $State=Complete-State $State
    $State | Add-Member -NotePropertyName UpdatedUtc -NotePropertyValue ([DateTime]::UtcNow.ToString('o')) -Force
    $json = $State | ConvertTo-Json -Depth 8
    $temp = $statePath + '.new'
    [IO.File]::WriteAllText($temp,$json,[Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $temp -Destination $statePath -Force
}
function Get-Download($Component) {
    New-Item -ItemType Directory -Path $cache -Force | Out-Null
    $target = Join-Path $cache $Component.FileName
    if (!(Test-Path -LiteralPath $target)) {
        $partial = $target + '.partial-' + [guid]::NewGuid().ToString('N')
        Write-Host "Downloading $($Component.FileName)"
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $Component.Url -OutFile $partial -UseBasicParsing
        if ((Get-FileHash -LiteralPath $partial -Algorithm SHA256).Hash -ne $Component.Sha256) { throw "Download checksum mismatch; retained $partial" }
        Move-Item -LiteralPath $partial -Destination $target
    }
    if ((Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash -ne $Component.Sha256) { throw "Cached checksum mismatch: $target" }
    return $target
}
function Get-Player {
    if ($PlayerPath) { return $PlayerPath }
    $installed = Find-Executable 'vlc.exe' (Join-Path $env:ProgramFiles 'VideoLAN\VLC\vlc.exe')
    if ($installed) { return $installed }
    $portable = Join-Path $StateDirectory ('player\vlc-' + $dependencies.Vlc.Version + '\vlc.exe')
    if (Test-Path -LiteralPath $portable) { return $portable }
    $zip = Get-Download $dependencies.Vlc
    $destination = Join-Path $StateDirectory 'player'
    if (Test-Path -LiteralPath (Split-Path $portable -Parent)) { throw 'Incomplete portable VLC directory exists; inspect it before retrying.' }
    Expand-Archive -LiteralPath $zip -DestinationPath $destination
    if (!(Test-Path -LiteralPath $portable)) { throw 'Portable VLC archive layout differs from the pinned release.' }
    return $portable
}
function Quote-Sh([string]$Value) {
    $single=[string][char]39
    $escaped=$single + [char]34 + $single + [char]34 + $single
    return $single + $Value.Replace($single,$escaped) + $single
}
function Get-SshArgs($State) {
    return @('-i',$State.IdentityFile,'-p',[string]$State.SshPort,'-o','BatchMode=yes','-o','ConnectTimeout=8','-o','StrictHostKeyChecking=accept-new','-o',('UserKnownHostsFile=' + (Join-Path $privateDir 'known_hosts')),($State.GuestUser + '@127.0.0.1'))
}
function Invoke-Guest($State,[string]$Command) {
    return Invoke-Native $script:ssh ((Get-SshArgs $State) + @($Command))
}
function Complete-State($State) {
    $defaults=@{GuestRtspPort=$GuestRtspPort;GuestPrefix=$GuestPrefix;GuestStateDirectory=$GuestStateDirectory;GuestConfig=$GuestConfig}
    foreach($name in $defaults.Keys) {
        if (-not $State.PSObject.Properties[$name]) { $State | Add-Member -NotePropertyName $name -NotePropertyValue $defaults[$name] }
    }
    return $State
}
function Convert-VmInfo($Lines) {
    $map=@{}
    foreach($line in $Lines) { if ([string]$line -match '^([^=]+)="(.*)"$') { $map[$matches[1]]=$matches[2] } }
    return $map
}
function Assert-LocalVmNetworking($Info,[int]$HostSshPort,[int]$HostRtspPort,[int]$InternalRtspPort) {
    $enabled=@($Info.Keys | Where-Object {$_ -match '^nic\d+$' -and $Info[$_] -notin @('none','null')})
    if ($enabled.Count -ne 1 -or $Info[$enabled[0]] -ne 'nat') { throw 'Local TV VMs require exactly one NAT network adapter; bridged, host-only and additional NICs are not accepted.' }
    $required=@("tcp,127.0.0.1,$HostSshPort,,22", "tcp,127.0.0.1,$HostRtspPort,,$InternalRtspPort")
    $found=@()
    foreach($key in @($Info.Keys | Where-Object {$_ -match '^Forwarding\('})) {
        $parts=$Info[$key].Split(',')
        if ($parts.Count -ne 6 -or $parts[2] -ne '127.0.0.1') { throw 'All VM port forwards must bind Windows loopback 127.0.0.1.' }
        $found+=($parts[1..5] -join ',')
    }
    foreach($rule in $required) { if ($rule -notin $found) { throw 'Required loopback SSH/RTSP port forward is missing or uses different ports.' } }
}
function Get-GuestHome($State) {
    $value=(Invoke-Guest $State ('getent passwd ' + (Quote-Sh $State.GuestUser) + " | cut -d: -f6")) -join ''
    if ($value -notmatch '^/[^\r\n\x00]+$') { throw 'Cannot determine the guest account home directory.' }
    return $value.TrimEnd('/')
}
function Get-VMInfo($State) {
    $State=Complete-State $State
    $lines = Invoke-Native $script:vbox @('showvminfo',$State.VmUuid,'--machinereadable')
    $map = Convert-VmInfo $lines
    if ($map.UUID -ne $State.VmUuid) { throw 'VM identity does not match installation state.' }
    Assert-LocalVmNetworking $map $State.SshPort $State.RtspPort $State.GuestRtspPort
    return $map
}
function Start-VM($State) {
    $info = Get-VMInfo $State
    if ($info.VMState -eq 'poweroff') { Invoke-Native $script:vbox @('startvm',$State.VmUuid,'--type','headless') | Out-Null }
    elseif ($info.VMState -ne 'running') { throw "VM is $($info.VMState); resume/shut it down explicitly before continuing." }
}
function Wait-Guest($State) {
    $deadline = [DateTime]::UtcNow.AddSeconds($InstallTimeoutSeconds)
    do {
        try { Invoke-Guest $State 'true' | Out-Null; return } catch { Write-Log WARN 'Waiting for Linux SSH...' }
        Start-Sleep -Seconds 5
    } while ([DateTime]::UtcNow -lt $deadline)
    throw 'Linux SSH did not become ready; inspect the VM installation console. Existing VM and logs were preserved.'
}
function Copy-ToGuest($State,[string[]]$Files,[string]$Target) {
    $argsList=@('-i',$State.IdentityFile,'-P',[string]$State.SshPort,'-o','BatchMode=yes','-o','StrictHostKeyChecking=accept-new','-o',('UserKnownHostsFile=' + (Join-Path $privateDir 'known_hosts')))
    Invoke-Native $script:scp ($argsList + $Files + @(($State.GuestUser + '@127.0.0.1:' + $Target))) | Out-Null
}
function Read-GuestExport($State,[string]$Name) {
    if ($Name -notin @('catalog.json','channels.m3u')) { throw 'Unknown producer export.' }
    $content=(Invoke-Guest $State ('sudo -n cat -- ' + (Quote-Sh ($State.GuestStateDirectory.TrimEnd('/') + '/' + $Name)))) -join "`n"
    if ($Name -eq 'catalog.json') { $content | ConvertFrom-Json | Out-Null }
    elseif (-not $content.StartsWith('#EXTM3U')) { throw 'Invalid playlist export.' }
    [IO.File]::WriteAllText((Join-Path $StateDirectory $Name),$content+"`n",[Text.UTF8Encoding]::new($false))
}
function Wait-Producer($State,[switch]$ForScan) {
    $restarted=$false
    for ($attempt=1; $attempt -le 3; $attempt++) {
        $problem=$null; $kind='probe'; $canRestart=$false
        Write-Log DEBUG ("Guest health probe $attempt/3.")
        try {
            $report=((Invoke-Guest $State ('sudo -n python3 ' + (Quote-Sh ($State.GuestPrefix.TrimEnd('/')+'/tv_producer.py')) + ' devices')) -join "`n") | ConvertFrom-Json
            if (-not $report.PSObject.Properties['devices']) { throw 'Invalid device report' }
            $devices=@($report.devices)
            Write-Log DEBUG ('Discovered DVB frontends: ' + $devices.Count)
            if ($devices.Count -eq 0) {
                $kind='missing'
                $problem='No Linux DVB tuner detected. Check USB assignment and guest driver/firmware logs.'
            } elseif ($ForScan) {
                if (-not @($devices | Where-Object {$_.adapter -eq $Adapter -and $_.frontend -eq $Frontend}).Count) {
                    $problem="Selected DVB frontend adapter $Adapter/frontend $Frontend is not present. Check Scan adapter/frontend settings."
                }
            } elseif (-not @($devices | Where-Object {$_.streamable -eq $true}).Count) {
                $problem='DVB devices lack usable frontend/demux/dvr nodes. Check guest drivers, firmware and device permissions.'
            } else {
                $ready=Invoke-Guest $State ('sudo -n systemctl is-active tv-stream.service; ss -H -ltn ' + (Quote-Sh ('sport = :' + $State.GuestRtspPort)))
                $text=$ready -join "`n"
                $service=[regex]::Match($text,'(?m)^(active|inactive|failed|activating|deactivating|reloading|maintenance|refreshing|unknown)\s*$').Groups[1].Value
                if (-not $service) { throw 'Invalid service report' }
                Write-Log DEBUG ('Producer service state: ' + $service)
                if ($service -ne 'active') { $problem='TV producer is not active yet. Inspect journalctl -u tv-stream.' }
                elseif ($text -notmatch (':' + $State.GuestRtspPort + '\b')) { $problem='TV producer is active but not listening on its configured RTSP port. Inspect journalctl -u tv-stream.' }
                $canRestart=[bool]$problem
            }
        } catch { $problem='Could not query guest health. Check SSH, noninteractive sudo and the installed producer.'; $canRestart=$false }
        if (-not $problem) { Write-Log INFO 'Guest tuner checks passed.'; return }
        if ($attempt -eq 3) {
            if ($kind -eq 'missing') { $problem+=' If USB capture remains stuck, as a last resort unplug the tuner, wait a few seconds, and reconnect it after Linux has booted.' }
            Write-Log ERROR $problem
            throw ($problem + ' Installation state is retained. Report log: ' + $logPath)
        }
        Write-Log WARN $problem
        if ($attempt -eq 2 -and $canRestart -and -not $restarted) {
            $restarted=$true
            Write-Log WARN 'Restarting the managed tv-stream.service once before the final check.'
            try {
                Invoke-Guest $State 'sudo -n systemctl --no-block restart tv-stream.service' | Out-Null
                Write-Log INFO 'Managed producer restart requested.'
            } catch { Write-Log WARN 'Managed producer restart failed; checking its final state.' }
        }
        Write-Log INFO 'Retrying guest health in 2 seconds.'
        Start-Sleep -Seconds 2
    }
}
function Open-Playlist([string]$Path) {
    $Path = (Resolve-Path -LiteralPath $Path).Path
    $player = if ($NoLaunch -and $PlayerPath) { $PlayerPath } else { Get-Player }
    $arguments=@('--no-metadata-network-access','--rtsp-tcp','--deinterlace=1','--deinterlace-mode=yadif',$Path)
    if (-not $NoLaunch) { Write-Log INFO 'Launching the native TV player.'; Start-Native $player $arguments -Visible | Out-Null }
    return [pscustomobject]@{ Player=$player; Playlist=$Path; Arguments=$arguments }
}
if ($Action -eq 'Plan') {
    return [pscustomobject]@{
        VmName=$(if ($ExistingVm) { $ExistingVm } else { $VmName }); StateDirectory=$StateDirectory
        Network=[pscustomobject]@{ BindAddress='127.0.0.1'; SshPort=$SshPort; RtspPort=$RtspPort }
        Resources=[pscustomobject]@{MemoryMiB=$MemoryMiB;CpuCount=$CpuCount;DiskMiB=$DiskMiB}
        Guest=[pscustomobject]@{RtspPort=$GuestRtspPort;Prefix=$GuestPrefix;StateDirectory=$GuestStateDirectory;Config=$GuestConfig;Hostname=$VmHostname;Locale=$GuestLocale;Country=$GuestCountry;TimeZone=$GuestTimeZone}
        Usb=[pscustomobject]@{ VendorId=$UsbVendorId; ProductId=$UsbProductId }
        ProducerIndependent=$true; Runtime='VirtualBox headless Debian'; Dependencies=$dependencies
        Operations=@('Verify downloads','Create/adopt dedicated VM','Install standalone Linux producer','Explicit scan','Launch native VLC')
    }
}
Write-Log INFO ('Starting action ' + $Action + '.')
if (-not ($Action -eq 'Connect' -and $NoLaunch)) { Write-Host ('Report log: ' + $logPath) }
if ($Action -eq 'Connect') {
    if (-not $PlaylistPath) { throw 'Connect requires -PlaylistPath exported by an existing producer.' }
    return Open-Playlist $PlaylistPath
}
$script:vbox=Find-Executable 'VBoxManage.exe' (Join-Path $env:ProgramFiles 'Oracle\VirtualBox\VBoxManage.exe')
$script:ssh=Find-Executable 'ssh.exe' (Join-Path $env:WINDIR 'System32\OpenSSH\ssh.exe')
$script:scp=Find-Executable 'scp.exe' (Join-Path $env:WINDIR 'System32\OpenSSH\scp.exe')
if (-not $script:ssh -or -not $script:scp) { throw 'Install the Windows OpenSSH Client optional feature, then rerun setup.' }
if ($Action -eq 'Setup') {
    Protect-Directory $StateDirectory
    Protect-Directory $privateDir
    if (-not $script:vbox) {
        $identity=[Security.Principal.WindowsIdentity]::GetCurrent()
        if (-not ([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Installing VirtualBox requires an elevated PowerShell session. Rerun Setup as Administrator.' }
        $installer=Get-Download $dependencies.VirtualBox
        $signature=Get-AuthenticodeSignature -LiteralPath $installer
        if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'Oracle') { throw 'VirtualBox installer signature is not a valid Oracle signature.' }
        Start-Native $installer @('--silent','--msiparams','ADDLOCAL=VBoxApplication,VBoxUSB') -Wait
        $script:vbox=Find-Executable 'VBoxManage.exe' (Join-Path $env:ProgramFiles 'Oracle\VirtualBox\VBoxManage.exe')
        if (-not $script:vbox) { throw 'VirtualBox install did not expose VBoxManage; restart Windows if requested by the installer.' }
    }
    if (Test-Path -LiteralPath $statePath) {
        $state=Complete-State (Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json)
        Get-VMInfo $state | Out-Null
        if ($state.Stage -eq 'ready') {
            Write-Log INFO 'Reusing the configured producer; channels and credentials preserved.'
            Start-VM $state
            Wait-Guest $state
            Wait-Producer $state
            return $state
        }
        if ($state.Stage -notin @('installing','guest-ready')) { throw "Previous setup stopped at stage $($state.Stage). Inspect the existing VM before resuming." }
    } else {
        if ($ExistingVm) {
            if (-not $IdentityFile) { throw 'Adopting an existing VM requires -IdentityFile and its matching -GuestUser/-SshPort. Noninteractive sudo is required.' }
            $info=Invoke-Native $script:vbox @('showvminfo',$ExistingVm,'--machinereadable')
            $map=Convert-VmInfo $info
            Assert-LocalVmNetworking $map $SshPort $RtspPort $GuestRtspPort
            $uuid=$map.UUID
            if (-not $uuid) { throw 'Cannot determine existing VM UUID.' }
            $state=[pscustomobject]@{ VmName=$ExistingVm; VmUuid=$uuid; GuestUser=$GuestUser; SshPort=$SshPort; RtspPort=$RtspPort; IdentityFile=(Resolve-Path -LiteralPath $IdentityFile).Path; Stage='installing'; Adopted=$true }
            Save-State $state
        } else {
            if (-not $UsbVendorId) { throw 'New VM setup requires -UsbVendorId and -UsbProductId. Find the selected tuner with VBoxManage list usbhost.' }
            foreach ($port in @($SshPort,$RtspPort)) {
                $listener=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,$port)
                try { $listener.Start() } catch { throw "Local port $port is occupied; choose different SSH/RTSP ports." } finally { $listener.Stop() }
            }
            $vmFolder=Join-Path (Join-Path $StateDirectory 'vm') $VmName
            if (Test-Path -LiteralPath $vmFolder) { throw 'VM destination already exists without managed state; it will not be overwritten.' }
            $existing=Invoke-Native $script:vbox @('list','vms')
            if ($existing | Where-Object { [string]$_ -like ('"' + $VmName + '" *') }) { throw 'VM name already exists. Choose a new name or explicitly use -ExistingVm.' }
            $key=Join-Path $privateDir 'id_ed25519'
            if (Test-Path -LiteralPath $key) { throw 'An untracked identity already exists; inspect previous setup before creating a VM.' }
            $keygen=Find-Executable 'ssh-keygen.exe' (Join-Path $env:WINDIR 'System32\OpenSSH\ssh-keygen.exe')
            if (-not $keygen) { throw 'Windows OpenSSH ssh-keygen.exe is missing.' }
            # Pass an explicit quoted empty passphrase to Windows OpenSSH under PowerShell 5.1.
            Start-Native $keygen @('-q','-t','ed25519','-C','tuner-stream','-N','','-f',$key) -Wait
            $bytes=New-Object byte[] 32; $rng=[Security.Cryptography.RandomNumberGenerator]::Create(); $rng.GetBytes($bytes); $rng.Dispose()
            $password=([BitConverter]::ToString($bytes)).Replace('-','').ToLowerInvariant()
            $passwordFile=Join-Path $privateDir 'guest-password.txt'
            [IO.File]::WriteAllText($passwordFile,$password,[Text.UTF8Encoding]::new($false))
            $password=$null
            $pubkey=(Get-Content -LiteralPath ($key + '.pub') -Raw).Trim()
            $bootstrap=@"
set -eu
install -d -m 700 -o $GuestUser -g $GuestUser /home/$GuestUser/.ssh
printf '%s\n' '$pubkey' > /home/$GuestUser/.ssh/authorized_keys
chown ${GuestUser}:${GuestUser} /home/$GuestUser/.ssh/authorized_keys
chmod 600 /home/$GuestUser/.ssh/authorized_keys
printf '%s\n' '$GuestUser ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/tuner-stream-setup
chmod 440 /etc/sudoers.d/tuner-stream-setup
visudo -cf /etc/sudoers.d/tuner-stream-setup
printf '%s\n' 'PasswordAuthentication no' 'PermitRootLogin no' > /etc/ssh/sshd_config.d/tuner-stream.conf
systemctl enable ssh
"@
            $encoded=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($bootstrap.Replace("`r`n","`n")))
            $templatePath=Join-Path (Split-Path $script:vbox -Parent) 'UnattendedTemplates\debian_preseed.cfg'
            $template=Get-Content -LiteralPath $templatePath -Raw
            $template=[regex]::Replace($template,'(?m)^d-i pkgsel/include string .*$', 'd-i pkgsel/include string openssh-server sudo python3 ca-certificates usbutils')
            $cut=$template.IndexOf('# Custom Commands.')
            if ($cut -lt 0) { throw 'Unrecognized VirtualBox Debian template; no VM created.' }
            $template=$template.Substring(0,$cut) + @"
# Minimal headless appliance. The standalone producer is installed over SSH after boot.
d-i pkgsel/run_tasksel boolean false
tasksel tasksel/first multiselect
d-i base-installer/install-recommends boolean false
d-i apt-setup/non-free-firmware boolean true
d-i passwd/root-login boolean false
d-i preseed/late_command string in-target /bin/sh -c "echo $encoded | base64 -d | /bin/sh"
"@
            $preseed=Join-Path $privateDir 'debian-preseed.cfg'
            [IO.File]::WriteAllText($preseed,$template.Replace("`r`n","`n"),[Text.UTF8Encoding]::new($false))
            $iso=if ($IsoPath) { (Resolve-Path -LiteralPath $IsoPath).Path } else { Get-Download $dependencies.Debian }
            if ((Get-FileHash -LiteralPath $iso -Algorithm SHA256).Hash -ne $dependencies.Debian.Sha256) { throw 'Debian ISO checksum mismatch.' }
            Invoke-Native $script:vbox @('createvm','--name',$VmName,'--ostype','Debian_64','--basefolder',(Join-Path $StateDirectory 'vm'),'--register') | Out-Null
            $info=Invoke-Native $script:vbox @('showvminfo',$VmName,'--machinereadable')
            $uuid=($info | Select-String '^UUID="([^"]+)"$').Matches.Groups[1].Value
            $state=[pscustomobject]@{VmName=$VmName; VmUuid=$uuid; GuestUser=$GuestUser; SshPort=$SshPort; RtspPort=$RtspPort; IdentityFile=$key; Stage='created'; Adopted=$false}
            Save-State $state
            $disk=Join-Path $vmFolder 'system.vdi'
            Invoke-Native $script:vbox @('createmedium','disk','--filename',$disk,'--size',[string]$DiskMiB,'--format','VDI') | Out-Null
            Invoke-Native $script:vbox @('modifyvm',$uuid,'--memory',[string]$MemoryMiB,'--cpus',[string]$CpuCount,'--boot1','disk','--boot2','dvd','--boot3','none','--boot4','none','--nic1','nat','--usb-ohci','off','--usb-ehci','off','--usb-xhci','on','--clipboard-mode','disabled','--drag-and-drop','disabled','--audio-enabled','off','--nat-pf1',"ssh,tcp,127.0.0.1,$SshPort,,22",'--nat-pf1',"rtsp,tcp,127.0.0.1,$RtspPort,,$GuestRtspPort") | Out-Null
            Invoke-Native $script:vbox @('storagectl',$uuid,'--name','SATA','--add','sata','--controller','IntelAhci') | Out-Null
            Invoke-Native $script:vbox @('storageattach',$uuid,'--storagectl','SATA','--port','0','--device','0','--type','hdd','--medium',$disk) | Out-Null
            Invoke-Native $script:vbox @('storageattach',$uuid,'--storagectl','SATA','--port','1','--device','0','--type','dvddrive','--medium',$iso) | Out-Null
            Invoke-Native $script:vbox @('usbfilter','add','0','--target',$uuid,'--name','Selected TV tuner','--vendorid',$UsbVendorId,'--productid',$UsbProductId,'--remote','no') | Out-Null
            $unattended=@('unattended','install',$uuid,('--iso='+$iso),('--user='+$GuestUser),('--user-password-file='+$passwordFile),('--hostname='+$VmHostname),('--locale='+$GuestLocale),('--time-zone='+$GuestTimeZone),'--no-install-additions','--package-selection-adjustment=minimal',('--script-template='+$preseed),'--start-vm=headless')
            if ($GuestCountry) { $unattended+=('--country='+$GuestCountry) }
            Invoke-Native $script:vbox $unattended | Out-Null
            $state.Stage='installing'; Save-State $state
        }
    }
    Start-VM $state
    Wait-Guest $state
    Invoke-Guest $state 'sudo -n true' | Out-Null
    $state=Complete-State $state
    $listeners=Invoke-Guest $state ('ss -H -ltn ' + (Quote-Sh ('sport = :' + $state.GuestRtspPort)))
    $ours=Invoke-Guest $state 'sudo -n systemctl is-active tv-stream.service || true'
    if (($listeners -join '').Trim() -and ($ours -join '').Trim() -ne 'active') {
        throw 'The configured guest RTSP port is occupied by another service. Choose a clean dedicated VM or explicitly migrate its existing tuner service before adopting it.'
    }
    $state.Stage='guest-ready'; Save-State $state
    $stage=(Get-GuestHome $state) + '/tuner-stream-install'
    Invoke-Guest $state ('mkdir -p -- ' + (Quote-Sh $stage)) | Out-Null
    $files=@((Join-Path $producerDir 'tv_producer.py'),(Join-Path $producerDir 'install.sh'))
    $builder=Join-Path $producerDir 'build-minisatip.sh'
    if (Test-Path -LiteralPath $builder) { $files+=$builder }
    Copy-ToGuest $state $files ($stage + '/')
    if ($ProducerBinary) {
        if (-not $ProducerBinarySha256) { throw '-ProducerBinary requires -ProducerBinarySha256.' }
        if ((Get-FileHash -LiteralPath $ProducerBinary -Algorithm SHA256).Hash -ne $ProducerBinarySha256) { throw 'Producer binary checksum mismatch.' }
        Copy-ToGuest $state @((Resolve-Path -LiteralPath $ProducerBinary).Path) ($stage + '/minisatip')
        $verify='printf ''%s  %s\n'' ' + (Quote-Sh $ProducerBinarySha256.ToLowerInvariant()) + ' ' + (Quote-Sh ($stage + '/minisatip')) + ' | sha256sum -c -'
        Invoke-Guest $state $verify | Out-Null
        Invoke-Guest $state ('chmod 755 ' + (Quote-Sh ($stage + '/minisatip'))) | Out-Null
        $installArgs=' --minisatip ' + (Quote-Sh ($stage + '/minisatip'))
    } else { $installArgs=' --build-minisatip' }
    $settings=' --port ' + $state.GuestRtspPort + ' --prefix ' + (Quote-Sh $state.GuestPrefix) + ' --state-dir ' + (Quote-Sh $state.GuestStateDirectory) + ' --config ' + (Quote-Sh $state.GuestConfig)
    Invoke-Guest $state ('sudo -n bash ' + (Quote-Sh ($stage + '/install.sh')) + ' --install-dependencies --bind 0.0.0.0' + $settings + $installArgs) | ForEach-Object { Write-Host $_ }
    Invoke-Guest $state 'sudo -n systemctl enable --now tv-stream.service' | Out-Null
    Start-Sleep -Seconds 2
    Wait-Producer $state
    $state.Stage='ready'; Save-State $state
    Write-Log INFO 'Producer installed. Run Scan with a DVBv5 frequency table, then Watch.'
    return $state
}
if (-not $script:vbox) { throw 'VirtualBox is not installed; run Setup or use Connect with an existing producer playlist.' }
if (!(Test-Path -LiteralPath $statePath)) { throw 'No managed installation state. Run Setup, or Connect to an existing producer playlist.' }
$state=Complete-State (Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json)
if ($Action -eq 'Status') {
    $vm=Get-VMInfo $state
    $producer=if ($vm.VMState -eq 'running') { Invoke-Guest $state ('sudo -n python3 ' + (Quote-Sh ($state.GuestPrefix.TrimEnd('/')+'/tv_producer.py')) + ' status --output-dir ' + (Quote-Sh $state.GuestStateDirectory) + ' --managed-unit tv-stream.service') } else { @('VM is not running') }
    return [pscustomobject]@{VmName=$state.VmName; VmState=$vm.VMState; Stage=$state.Stage; Producer=($producer -join "`n")}
}
Start-VM $state
Wait-Guest $state
if ($Action -in @('Start','Watch')) { Wait-Producer $state }
if ($Action -eq 'Start') { return [pscustomobject]@{VmName=$state.VmName; State='running'; RtspUrl=('rtsp://127.0.0.1:'+$state.RtspPort)} }
if ($Action -eq 'Scan') {
    if (-not $ScanTable) { throw 'Scan requires a local DVBv5 -ScanTable. Terrestrial/cable/satellite plans are region/provider specific.' }
    Wait-Producer $state -ForScan
    $remote=(Get-GuestHome $state) + '/tuner-stream-scan.conf'
    Copy-ToGuest $state @((Resolve-Path -LiteralPath $ScanTable).Path) $remote
    $command='sudo -n python3 ' + (Quote-Sh ($state.GuestPrefix.TrimEnd('/')+'/tv_producer.py')) + ' scan --table ' + (Quote-Sh $remote) + ' --output-dir ' + (Quote-Sh $state.GuestStateDirectory) + ' --managed-unit tv-stream.service --adapter ' + $Adapter + ' --frontend ' + $Frontend + ' --base-url ' + (Quote-Sh ('rtsp://127.0.0.1:'+$state.RtspPort))
    if ($Country) { $command+=' --country ' + $Country }
    if ($Lnb) { $command+=' --lnb ' + (Quote-Sh $Lnb) }
    if ($PSBoundParameters.ContainsKey('Satellite')) { $command+=' --satellite ' + $Satellite }
    Write-Log INFO 'Starting tuner scan; active clients may be interrupted.'
    Invoke-Guest $state $command | ForEach-Object { Write-Host $_ }
    Read-GuestExport $state 'catalog.json'
    Read-GuestExport $state 'channels.m3u'
    Write-Log INFO 'Scan completed; catalog and playlist exported.'
    return [pscustomobject]@{Catalog=(Join-Path $StateDirectory 'catalog.json'); Playlist=(Join-Path $StateDirectory 'channels.m3u')}
}
if ($Action -eq 'Watch') {
    $playlist=if ($PlaylistPath) { $PlaylistPath } else { Join-Path $StateDirectory 'channels.m3u' }
    if (!(Test-Path -LiteralPath $playlist)) { throw 'No playlist is available. Run Scan first or supply -PlaylistPath.' }
    return Open-Playlist $playlist
}
