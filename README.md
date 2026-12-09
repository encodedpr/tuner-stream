# Tuner Stream

A standalone Linux DVB scanning/streaming producer, plus a separate Windows-only setup and VLC launcher.

## Downloads

Get [v0.1.0](https://github.com/encodedpr/tuner-stream/releases/tag/v0.1.0):

- [Standalone producer ZIP](https://github.com/encodedpr/tuner-stream/releases/download/v0.1.0/tuner-stream-producer-v0.1.0.zip): Linux CLI, installer, documentation and producer tests. After extraction, enter its `producer` directory and read `README.md`.
- [Windows setup ZIP](https://github.com/encodedpr/tuner-stream/releases/download/v0.1.0/tuner-stream-windows-setup-v0.1.0.zip): the Windows launcher, dependency manifest, producer sources required by VM setup, documentation and the Windows script checks. Run `Setup-WindowsTV.ps1` from the extracted top-level directory.
- [SHA256SUMS](https://github.com/encodedpr/tuner-stream/releases/download/v0.1.0/SHA256SUMS): hashes of both downloads.

Each ZIP contains the MIT license, upstream notices, an archive-specific `SHA256SUMS` and `RELEASE.json` identifying its exact source commit. These are script/source packages; dependencies are obtained during explicit setup. VM images, firmware, credentials and third-party executables are not bundled. Use the [full repository](https://github.com/encodedpr/tuner-stream) for Docker deployment and the complete CI/publication test suite.

```text
antenna / cable / dish
        │
Linux DVB tuner + kernel driver + firmware
        │
minisatip ── RTSP/RTP over TCP ── Windows VLC or another compatible client
        ↑
producer CLI: discover, scan, catalog, export, status, run
```

The normal streaming path preserves the broadcast MPEG transport stream. FFmpeg is not a dependency and no video is re-encoded. Scanning uses `dvbv5-scan`; streaming uses [minisatip](https://github.com/catalinii/minisatip). VLC handles decoding, channel selection from its playlist, volume, mute, subtitles and fullscreen.

## Compatibility

The hardware boundary is **a working Linux DVB API device**, not a vendor list. USB and PCI tuners can work on a native Linux host when the kernel driver, firmware, permissions and broadcast system are supported. The Windows VM setup passes through USB devices only.

The exporter maps ATSC, DVB-T/T2, DVB-C/C2, DVB-S/S2 and ISDB-T tuning records and retains original DVBv5 fields. Unsupported mappings remain in the JSON catalog with warnings rather than fabricated streaming URLs. This does not provide missing drivers, analog V4L2 capture, ATSC 3.0 support, conditional-access subscriptions or DRM decryption.

Dependency plans cover APT, DNF/YUM, Zypper, Pacman and APK, using existing repositories. Bash and Python 3.9+ are required. A systemd service is optional; foreground mode works with another supervisor. Cross-distribution package names have been researched and their command plans tested; installations on every listed distribution have not been performed. Source-building the pinned engine requires CMake and a compiler supporting its C++23 code. Prefer a working distribution binary when available.

## Standalone Linux installation

Run from this package directory. Inspect the plan first:

```sh
bash producer/install.sh --dry-run --install-dependencies
```

Use an existing minisatip executable:

```sh
sudo bash producer/install.sh --install-dependencies --minisatip /usr/bin/minisatip
```

Or explicitly download, verify and build the pinned upstream engine:

```sh
sudo bash producer/install.sh --install-dependencies --build-minisatip
```

Only `--install-dependencies` installs packages. Only `--build-minisatip` downloads/builds source. It retains the build tree and provenance. No additional repositories are enabled. The installed binary is copied to the managed prefix so the service does not depend on another user's home directory.

Defaults:

| Item | Location / value |
|---|---|
| Producer | `/opt/tv-stream/tv_producer.py` |
| Runtime executable | `/opt/tv-stream/bin/minisatip` |
| Configuration | `/etc/tv-stream/producer.env` |
| Catalog, playlist, cache and shared lock | `/var/lib/tv-stream` |
| Service | `tv-stream.service`, nonroot user `tvstream`, supplementary group `video` |
| RTSP | `127.0.0.1:8554`, local access by default |
| Install evidence | `/opt/tv-stream/INSTALL-PROVENANCE.json` |

Existing configuration/catalogs are preserved. Changed managed program and binary versions retain predecessors. The installer refuses to overwrite an unmanaged program or service. Inspect installer output and the service journal after an upgrade; preserving configuration includes preserving its old port/path choices.

For another supervisor or an unprivileged installation, choose writable paths:

```sh
bash producer/install.sh --no-service --minisatip /usr/bin/minisatip \
  --prefix "$HOME/.local/lib/tv-stream" \
  --state-dir "$HOME/.local/state/tv-stream" \
  --config "$HOME/.config/tv-stream/producer.env"
```

The installer prints the foreground command. The account running it needs access to the DVB device nodes. Bash may need installing separately on minimal systems such as Alpine.

## Discover, scan and stream

```sh
python3 producer/tv_producer.py devices --probe
```

Choose an initial DVBv5 tuning table for your broadcast system and region/provider. Distribution scan tables are commonly under `/usr/share/dvb`; satellite scans need the correct transponder/LNB settings. Discovery alone cannot infer the connected antenna, cable provider or dish configuration.

For the installed service:

```sh
sudo python3 /opt/tv-stream/tv_producer.py scan \
  --table /path/to/initial-table.conf \
  --output-dir /var/lib/tv-stream \
  --managed-unit tv-stream.service \
  --adapter 0 --frontend 0 \
  --base-url rtsp://127.0.0.1:8554

sudo python3 /opt/tv-stream/tv_producer.py status \
  --output-dir /var/lib/tv-stream --managed-unit tv-stream.service
```

`--country US` is optional. Satellite inputs can use `--lnb ALIAS --satellite N`; these configure the scanning tool. Configure corresponding LNB/DiSEqC/Unicable options for the streaming engine as well. `run --server-arg=TOKEN` passes validated advanced options without a shell. See the installed tool's `--help` and upstream minisatip documentation for hardware-specific values.

Normal scans allow NIT-discovered frequencies. `--file-freqs-only` restricts scanning to the supplied frequencies and checks logged coverage; useful for an exhaustive, explicitly enumerated ATSC plan. There is no default whole-scan time limit. `--timeout SECONDS` is an explicit optional limit.

Scans take the shared producer lock. With `--managed-unit`, the previously active matching `tv-stream*.service` is paused and restored on completion, failure or interruption. Existing channel files survive a failed scan. Unrelated tuner applications are not killed; close/configure them yourself if they hold hardware. A scan interrupts clients using that producer.

Outputs:

- `catalog.json`: neutral channel identities, frequency, delivery system, service ID, media PIDs, original tuning fields and export warnings.
- `channels.m3u`: VLC-compatible playlist.
- `channels.conf`: latest successful DVBv5 service records.
- `scan.log`: latest scan's diagnostic output.

Export an existing scan without touching hardware:

```sh
python3 producer/tv_producer.py export --input channels.conf \
  --output-dir ./export --base-url rtsp://127.0.0.1:8554
```

Run directly without systemd:

```sh
python3 producer/tv_producer.py run --binary /usr/bin/minisatip \
  --bind 127.0.0.1 --port 8554 --cache-dir ./state
```

Physical adapter numbers are discovered, not hardcoded. Optional repeated `--adapter N` flags select adapters; the producer maps these to minisatip's internal indices. Concurrent reception is limited by tuner count and supported delivery modes. Multiple services on one frequency share a multiplex.

**Stream contract:** URLs currently request the complete RF multiplex (`pids=all`). The VLC M3U selects a service using `#EXTVLCOPT:program=SERVICE_ID`. Another client must support program selection itself; these are not universally compatible single-channel RTSP URLs. Changing channels can tune another frequency. Live pause/seek has the player's buffering limits; DVR/timeshift is not implemented.

## Windows-only setup and launcher

Use Windows PowerShell 5.1 or PowerShell 7. Windows OpenSSH Client is required. VirtualBox installation requires an elevated session if it is not already installed. VLC is reused when present; otherwise the verified portable ZIP is extracted under your local application state.

```powershell
# Read-only setup plan:
.\Setup-WindowsTV.ps1 -Action Plan

# Create a dedicated minimal headless Debian VM and install the producer:
# Set these to the selected device's four-digit hexadecimal IDs:
$vendorId = Read-Host 'USB vendor ID'
$productId = Read-Host 'USB product ID'
.\Setup-WindowsTV.ps1 -Action Setup -UsbVendorId $vendorId -UsbProductId $productId

# Scan a local DVBv5 table, then watch:
.\Setup-WindowsTV.ps1 -Action Scan -ScanTable C:\TV\initial-table.conf -Country US
.\Setup-WindowsTV.ps1 -Action Watch
.\Setup-WindowsTV.ps1 -Action Status
```

Find the selected USB IDs with `VBoxManage list usbhost` or Windows Device Manager. No tuner model or vendor IDs are selected by default. New setup downloads a pinned Debian installer and builds the pinned engine inside its guest unless `-ProducerBinary PATH -ProducerBinarySha256 SHA256` supplies an existing Linux binary. `-IsoPath PATH` reuses a matching local ISO.

State defaults to `%LOCALAPPDATA%\TunerStream`; VM name defaults to `TunerStream`. SSH and RTSP forward only Windows loopback (`2229→22`, `8555→8554`). Private keys, guest bootstrap material and state are restricted to the current Windows account and SYSTEM. The dedicated guest setup account has key-only SSH and passwordless sudo to manage this single-purpose VM. Host folders and clipboard sharing are not configured. The guest has no desktop/player/compiler stack unless building the engine explicitly requires compiler packages.

These are configurable appliance defaults:

| Options | Defaults |
|---|---|
| `-MemoryMiB`, `-CpuCount`, `-DiskMiB` | 2048, 1, 12288 |
| `-SshPort`, `-RtspPort`, `-GuestRtspPort` | 2229, 8555, 8554 |
| `-VmHostname`, `-GuestLocale`, `-GuestTimeZone` | `tuner-stream.local`, `en_US`, `UTC` |
| `-GuestCountry` | Unset; independent of the scanning `-Country` option |
| `-GuestPrefix` | `/opt/tv-stream` |
| `-GuestStateDirectory` | `/var/lib/tv-stream` |
| `-GuestConfig` | `/etc/tv-stream/producer.env` |

Guest port and path choices are saved per installation and used by later scan/status operations. Existing configuration is preserved on repeat setup. The Windows managed-VM mode intentionally requires exactly one NAT NIC and loopback-only forwards; use the standalone producer for an explicitly managed LAN deployment.

Setup is resumable after the guest is installing/ready. A partial failure during VM creation is retained for inspection instead of overwriting or deleting the VM. Repeating completed setup preserves credentials and channels; it does not silently upgrade/reconfigure a working installation. The script checks for missing devices and reports when physical USB reconnection or driver/firmware work is needed. No custom WSL kernel is installed.

Service checks use the setup account's existing noninteractive sudo access, so a minimal systemd guest does not need a system D-Bus socket for setup checks. The published v0.1.0 Windows package performs these two checks without sudo and can incorrectly report an occupied RTSP port on such a guest; the source here fixes that failure.

Setup (including repeated setup), Start and Watch check DVB devices, the producer service and its configured RTSP listener. They make up to three checks, two seconds apart. If devices are present but the producer is still unhealthy on the second check, the launcher requests one restart of its managed `tv-stream.service` before the final check. Missing devices only trigger a short wait and retry. Scan checks its selected frontend without restarting the producer through this preflight; its existing scan workflow still pauses/restores a previously active service. Status reports diagnostics without recovery. These checks do not establish RF lock or successful audio/video decoding.

If checks still fail, the launcher reports the remaining condition and a local report log. Keep the tuner assigned to one VM. Inspect the guest kernel log (`sudo journalctl -k`) and service log (`sudo journalctl -u tv-stream`), including driver/firmware or permission errors. If Linux logged a USB driver fault, restart the guest before trying again. Only if USB capture remains stuck after those checks, **as a last resort unplug the tuner, wait a few seconds, and reconnect it after Linux has booted**. The launcher does not reset USB devices or power-cycle VMs. If manual shutdown or reboot stalls, inspect the VM console and confirm filesystems are synced and unmounted before a cold power cycle.

Logging is enabled for managed operations and player launches. Each operation prints its report-log location under `%LOCALAPPDATA%\TunerStream\logs` (or the selected state directory). Files retain UTC timestamps and all four levels: `DEBUG`, `INFO`, `WARN` and `ERROR`. The console defaults to `INFO`; use `-LogLevel DEBUG` for more detail or `-LogLevel ERROR` for errors only. `-LogFile C:\TV\report.log` chooses an explicit append-only file instead of a separate default file per operation. Logs record classified failures, retries and restart outcomes, without raw command output, command arguments or credentials. Detailed native errors remain in the terminal; review them before sharing. Plan and Connect with `-NoLaunch` do not create logs.

An explicitly selected existing VM can be adopted with `-ExistingVm NAME -IdentityFile PATH -GuestUser USER -SshPort PORT -RtspPort PORT`; it must already have the corresponding loopback forwards, a single NAT NIC, key access and noninteractive sudo. Adoption rejects bridged/host-only/additional NICs, non-loopback forwards and an RTSP port occupied by another service. Network policy is checked again before later managed operations. The selected account's configured home directory is discovered. Migrate existing tuner services explicitly; adoption does not stop unrelated services.

Use another producer without any VM provisioning:

```powershell
.\Setup-WindowsTV.ps1 -Action Connect -PlaylistPath C:\TV\channels.m3u
```

The producer must export the playlist with an address reachable by the Windows client. Closing VLC leaves the producer running. Shutdown/lifecycle of a remote producer remains separate from watching.

## Docker on Linux; WSL on Windows

Docker files are available in the full repository/GitHub source archive, rather than the two targeted script downloads.

Docker uses the **host's kernel drivers**. The image does not add USB/DVB drivers to Windows or WSL. The Compose configuration passes `/dev/dvb` only, uses a nonroot process and an explicit supplementary device-group GID, retains state in a volume, and publishes RTSP on host loopback.

On a Linux host with working DVB devices:

```sh
export VIDEO_GID="$(stat -c '%g' /dev/dvb/adapter0/frontend0)"
docker compose up -d --build
```

Stop the streaming container before a one-off scan using its state volume. Restart it even if the scan fails:

```sh
docker compose stop producer
if docker compose run --rm --no-deps -v "$PWD:/scan:ro" producer scan \
     --table /scan/initial-table.conf --output-dir /var/lib/tv-stream \
     --base-url rtsp://127.0.0.1:8554; then
    docker compose start producer
else
    docker compose start producer
    echo 'Scan failed; previous catalog retained. Inspect scan.log.' >&2
fi
```

Retrieve the playlist/catalog with `docker compose cp producer:/var/lib/tv-stream/channels.m3u ./channels.m3u`. All device nodes must be accessible to the configured supplementary group; heterogeneous device groups need additional explicit group configuration. USB reconnects may require container recreation to refresh device bindings. The image builds for the selected architecture; minisatip source is commit/hash pinned, while the Debian base uses the mutable `13-slim` tag.

WSL2 can run the same producer after USB/IP passthrough and driver/firmware setup. Verify that the WSL kernel includes the drivers for the selected device; some tuners require additional modules or a custom kernel. Docker Desktop has the same host-driver requirement. The Windows script provisions VirtualBox; it does not install a custom WSL kernel. See [Microsoft USB instructions](https://learn.microsoft.com/en-us/windows/wsl/connect-usb) and [Docker USB limitations](https://docs.docker.com/desktop/troubleshoot-and-support/faqs/general).

## Validation and distribution

The complete test commands below apply to a full repository checkout. The producer download includes its own Linux tests; the Windows download includes `tests/Test-WindowsSetup.ps1`. Tests use the standard library and existing PowerShell:

```sh
python3 -m unittest discover -s producer/tests -v
python3 -m unittest discover -s tests -p 'test_*.py' -v
bash -n producer/install.sh
```

```powershell
.\tests\Test-WindowsSetup.ps1
```

Pinned upstream sources and build options are documented in [UPSTREAM.md](UPSTREAM.md) and `dependencies.json`. Installations generate their own local provenance records. Private VM images, keys, passwords, local catalogs, recordings, build trees and machine validation history are excluded from the repository and Docker context.

CI runs Linux producer/installer tests, the bounded publication audit, Windows PowerShell 5.1/7 checks, Compose validation and a container build/CLI smoke check. It has read-only repository permissions, requires no credentials or tuner hardware, and publishes no images.

Hardware validation has covered a dual-frontend USB ATSC receiver, bounded scanning, catalog export and audio/video decoding across multiple services/frequencies. A fresh minimal Debian bootstrap and repeat installation were also checked. Broad distribution/tuner coverage, physical delivery systems beyond that receiver, clean Windows dependency installation and long-term USB recovery remain unverified. Fixture tests and a container build do not establish compatibility with every driver or device.

The publication audit checks an explicit source-file allowlist and common credential/path signatures without printing matched values. It is a regression guard, not a guarantee that every possible secret format is detected. Review staged changes before publishing.

## License

This project's original scripts, tests and documentation are licensed under the [MIT License](LICENSE), copyright 2026 encodedpr. Third-party components retain their own licenses, including minisatip's GPL license; see [UPSTREAM.md](UPSTREAM.md).
