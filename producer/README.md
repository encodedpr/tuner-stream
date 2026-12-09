# Standalone Linux producer

This directory works independently of Windows, VirtualBox, Docker and any player. It needs Bash, Python 3.9+, Linux DVB devices with appropriate drivers/firmware, `dvbv5-scan` and a compatible `minisatip` executable.

The original scripts and tests use the [MIT License](../LICENSE). Third-party licenses remain separate; see [UPSTREAM.md](../UPSTREAM.md). A standalone release ZIP retains this directory layout beneath its top-level folder.

```sh
# Read-only plan:
bash install.sh --dry-run --install-dependencies

# Use an existing engine; or replace --minisatip with --build-minisatip
# to explicitly download/hash-check/build the pinned upstream source:
sudo bash install.sh --install-dependencies --minisatip /usr/bin/minisatip

python3 tv_producer.py devices --probe
sudo python3 /opt/tv-stream/tv_producer.py scan \
  --table /path/to/initial-dvbv5-table.conf \
  --output-dir /var/lib/tv-stream --managed-unit tv-stream.service \
  --base-url rtsp://127.0.0.1:8554
```

The scanner requires a suitable regional/provider frequency table. Satellite setups also require their correct LNB/DiSEqC configuration; scanner options and streaming engine options are configured separately. All supported tuning fields are retained in `catalog.json`; export mappings that cannot be represented produce explicit warnings. `channels.m3u` uses VLC program selection inside complete RTSP multiplexes. Streaming preserves the broadcast codecs; FFmpeg is not required.

The installer detects APT, DNF/YUM, Zypper, Pacman and APK. Actual support still depends on package availability, a compatible compiler if building, the host kernel, firmware and device access. On non-systemd systems use `--no-service` with writable `--prefix`, `--state-dir` and `--config` paths; run the printed foreground command under your supervisor. No extra repositories are added.

Use `--help` on the installer and each Python subcommand for options. `scan --dry-run` displays the scanner argv. Normal scans allow NIT discovery; `--file-freqs-only` restricts a fully specified plan and validates logged coverage. A shared lock coordinates scanning/streaming. An explicitly selected managed service is restored after scan failure/interruption, and prior channel files are retained.

The installed service runs as nonroot `tvstream` with `video` access and local-only RTSP by default. `--bind` changes the listener address. Other clients need an explicitly reachable address in the exported playlist and appropriate network access. No remote authentication or internet exposure is configured by this package.

Tests: `python3 -m unittest discover -s tests -v`. The full package's README describes Windows and Docker separately. Upstream engine: https://github.com/catalinii/minisatip, GPL-2.0; binary/image redistribution must retain the corresponding source/build material and notices. Hardware without a Linux DVB driver, analog capture and DRM/conditional-access decryption are outside this producer's capability.
