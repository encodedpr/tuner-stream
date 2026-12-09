#!/usr/bin/env bash
set -Eeuo pipefail

prefix=/opt/tv-stream
state=/var/lib/tv-stream
config=/etc/tv-stream/producer.env
binary=minisatip
manager=auto
port=8554
bind=127.0.0.1
dry=0 dependencies=0 service=1 start=1 build=0
adapters=()
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
usage() {
    cat <<'HELP'
Usage: bash install.sh [options]
  --prefix PATH              Program files (default /opt/tv-stream)
  --state-dir PATH           Persistent catalog/cache/lock directory
  --config PATH              systemd EnvironmentFile (preserved if present)
  --minisatip PATH           Existing executable (default PATH lookup)
  --port NUMBER              RTSP port (default 8554)
  --bind ADDRESS             Numeric listen address (default 127.0.0.1)
  --adapter NUMBER           Limit to adapter; repeat for multiple adapters
  --install-dependencies     Install scanner/Python packages from existing repos
  --package-manager NAME     auto, apt-get, dnf, yum, zypper, pacman, apk
  --build-minisatip          Fetch/hash-check/build pinned upstream source
  --no-service               Install without systemd; no root account changes
  --no-start                 Register/enable service without restarting it
  --dry-run                  Show plan without downloads, installs, or writes
HELP
}
while (($#)); do
    case "$1" in
        --prefix|--state-dir|--config|--minisatip|--port|--bind|--adapter|--package-manager)
            (($# >= 2)) || die "Missing value for $1"
            case "$1" in
                --prefix) prefix=$2;; --state-dir) state=$2;; --config) config=$2;;
                --minisatip) binary=$2;; --port) port=$2;; --bind) bind=$2;;
                --adapter) adapters+=("$2");; --package-manager) manager=$2;;
            esac; shift 2;;
        --dry-run) dry=1; shift;;
        --install-dependencies) dependencies=1; shift;;
        --build-minisatip) build=1; shift;;
        --no-service) service=0; shift;;
        --no-start) start=0; shift;;
        --help|-h) usage; exit 0;;
        *) die "Unknown option: $1";;
    esac
done
[[ $port =~ ^[0-9]{1,5}$ ]] && ((10#$port >= 1024 && 10#$port <= 65535)) || die 'Port must be 1024..65535'
for adapter in "${adapters[@]}"; do
    [[ $adapter =~ ^[0-9]{1,3}$ ]] && ((10#$adapter <= 255)) || die 'Adapter must be 0..255'
done
[[ $binary != *$'\n'* && $binary != *$'\r'* ]] || die 'Executable path must not contain newlines'
for path in "$prefix" "$state" "$config"; do
    [[ $path == /* && $path != / && $path != *$'\n'* && $path != *$'\r'* ]] || die 'Use absolute non-root paths without newlines'
done
case "$manager" in auto|apt-get|dnf|yum|zypper|pacman|apk) ;; *) die "Unsupported package manager: $manager";; esac
if [[ $manager == auto ]]; then
    manager=none
    for candidate in apt-get dnf yum zypper pacman apk; do
        if command -v "$candidate" >/dev/null 2>&1; then manager=$candidate; break; fi
    done
fi
install_cmd=()
case "$manager" in
    apt-get) install_cmd=(apt-get install -y --no-install-recommends python3 dvb-tools dtv-scan-tables); build_packages=(build-essential cmake libssl-dev);;
    dnf|yum) install_cmd=("$manager" install -y python3 dvb-tools dtv-scan-tables); build_packages=(gcc-c++ cmake openssl-devel);;
    zypper) install_cmd=(zypper --non-interactive install python3 dvb-utils dtv-scan-tables-v5); build_packages=(gcc-c++ cmake libopenssl-devel);;
    pacman) install_cmd=(pacman -S --needed --noconfirm python v4l-utils); build_packages=(base-devel cmake openssl);;
    apk) install_cmd=(apk add python3 v4l-utils-dvbv5); build_packages=(build-base cmake openssl-dev linux-headers);;
esac
if ((build)) && ((${#install_cmd[@]})); then install_cmd+=("${build_packages[@]}"); fi
printf 'Install program: %s\nState: %s\nConfiguration: %s (preserve existing)\n' "$prefix" "$state" "$config"
if ((${#install_cmd[@]})); then printf 'Dependency plan: %s\n' "${install_cmd[*]}"; fi
if ((dependencies)) && [[ $manager == apt-get ]]; then printf 'Refresh plan: apt-get update\n'; fi
if ((dependencies)); then
    ((${#install_cmd[@]})) || die 'Unknown package manager; install Python 3.9+, dvbv5-scan and dvb-fe-tool manually'
    if ((!dry)); then
        ((EUID == 0)) || die 'Dependency installation needs root; rerun with sudo'
        command -v "$manager" >/dev/null || die "Package manager not found: $manager"
        if [[ $manager == apt-get ]]; then
            DEBIAN_FRONTEND=noninteractive apt-get update
            DEBIAN_FRONTEND=noninteractive "${install_cmd[@]}"
        else "${install_cmd[@]}"; fi
    fi
fi
if ((build)); then printf 'Build plan: pinned minisatip commit 473810204decb19b328daa1f5e93dfdef9b7f3d4; CMake and a C++23 compiler required; build tree retained\n'; fi
if ((dry)); then printf 'Dry run: no changes made.\n'; exit 0; fi
command -v python3 >/dev/null || die 'Python 3.9+ is required; use --install-dependencies or install it manually'
python3 -c 'import sys; assert sys.version_info >= (3,9), "Python 3.9+ required"'
python3 -c 'import ipaddress,sys; ipaddress.ip_address(sys.argv[1])' "$bind" || die 'Bind must be a numeric IPv4/IPv6 address'
source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
[[ -f $source_dir/tv_producer.py ]] || die 'tv_producer.py must be beside install.sh'
if ((service)); then
    if ! command -v systemctl >/dev/null || [[ ! -d /run/systemd/system ]]; then
        die 'systemd is not running; use --no-service for a foreground/supervisor installation'
    fi
    ((EUID == 0)) || die 'System service installation needs root; rerun with sudo or use --no-service'
    if [[ -e /etc/systemd/system/tv-stream.service ]] && ! grep -q '^# Managed by tuner-stream installer$' /etc/systemd/system/tv-stream.service; then
        die 'Refusing to replace unmanaged /etc/systemd/system/tv-stream.service'
    fi
fi
if [[ -e $prefix/tv_producer.py && ! -e $prefix/INSTALL-PROVENANCE.json ]]; then
    die "Refusing to replace unmanaged $prefix/tv_producer.py"
fi
if ((build)); then
    for tool in cmake c++; do command -v "$tool" >/dev/null || die "Missing build tool: $tool; use --install-dependencies"; done
    mkdir -p -- "$prefix/builds"
    build_dir=$(mktemp -d "$prefix/builds/minisatip-4738102.XXXXXXXX")
    python3 - "$build_dir" <<'PY'
import hashlib, pathlib, tarfile, urllib.request, sys
root = pathlib.Path(sys.argv[1]).resolve()
data = urllib.request.urlopen('https://api.github.com/repos/catalinii/minisatip/tarball/473810204decb19b328daa1f5e93dfdef9b7f3d4', timeout=120).read()
expected = '4c90f4f7ab4ad1d1d51fe5ae1cd89e65e2adc88bf133cf30927045563dfe7bfc'
if hashlib.sha256(data).hexdigest() != expected:
    raise SystemExit('Source SHA-256 mismatch; refusing to build')
archive = root / 'source.tar.gz'
archive.write_bytes(data)
with tarfile.open(archive) as source:
    members = []
    for member in source.getmembers():
        target = (root / member.name).resolve()
        if root not in target.parents:
            raise SystemExit('Unsafe archive member')
        if member.issym() or member.islnk():
            continue
        if not (member.isfile() or member.isdir()):
            raise SystemExit('Unsafe archive member')
        members.append(member)
    source.extractall(root, members=members)
PY
    sources=("$build_dir"/catalinii-minisatip-*)
    [[ ${#sources[@]} == 1 && -d ${sources[0]} ]] || die 'Unexpected upstream archive layout'
    cmake -S "${sources[0]}" -B "$build_dir/build" -DCMAKE_BUILD_TYPE=Release -DNETCVCLIENT=OFF -DSRT=OFF -DDVBCSA=OFF -DDVBCA=OFF -DDDCI=OFF -DCXX23=OFF -DBUILD_TESTING=OFF -DVERSION_STRING=v2.0.226~4738102
    cmake --build "$build_dir/build" --parallel 2
    binary="$build_dir/build/minisatip"
    python3 - "$build_dir" "$binary" <<'PY'
import datetime, hashlib, json, pathlib, platform, subprocess, sys
root, binary = map(pathlib.Path, sys.argv[1:])
record = dict(buildCompletedUtc=datetime.datetime.now(datetime.timezone.utc).isoformat(),
              host=platform.node(), sourceCommit='473810204decb19b328daa1f5e93dfdef9b7f3d4',
              sourceSha256=hashlib.sha256((root/'source.tar.gz').read_bytes()).hexdigest(),
              sourceFilter='regular files and directories only; symbolic and hard links skipped',
              binary=str(binary), binarySha256=hashlib.sha256(binary.read_bytes()).hexdigest(),
              cmake=subprocess.check_output(['cmake','--version'],text=True).splitlines()[0],
              compiler=subprocess.check_output(['c++','--version'],text=True).splitlines()[0],
              flags=['Release','NETCVCLIENT=OFF','SRT=OFF','DVBCSA=OFF','DVBCA=OFF','DDCI=OFF','CXX23=OFF','BUILD_TESTING=OFF','VERSION_STRING=v2.0.226~4738102'])
(root/'BUILD-PROVENANCE.json').write_text(json.dumps(record,indent=2)+'\n')
PY
fi
resolved=$(command -v -- "$binary" || true)
[[ -n $resolved && -x $resolved ]] || die 'minisatip executable missing; supply --minisatip PATH, install a distro package, or opt in to --build-minisatip'
binary=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$resolved")
stamp=$(date -u +%Y%m%dT%H%M%S)-$$
mkdir -p -- "$prefix/bin"
managed_binary="$prefix/bin/minisatip"
[[ ! -L $managed_binary ]] || die "Refusing symlink runtime executable: $managed_binary"
runtime_changed=0
if [[ $binary != "$managed_binary" ]] && ! cmp -s "$binary" "$managed_binary"; then
    if [[ -e $managed_binary ]]; then cp -p -- "$managed_binary" "$managed_binary.before-$stamp"; fi
    install -m 755 -- "$binary" "$managed_binary"
    runtime_changed=1
fi
binary="$managed_binary"
chmod 755 -- "$binary"
program_changed=0
if [[ -f $prefix/tv_producer.py ]] && ! cmp -s "$source_dir/tv_producer.py" "$prefix/tv_producer.py"; then
    cp -p -- "$prefix/tv_producer.py" "$prefix/tv_producer.py.before-$stamp"
    program_changed=1
fi
if [[ -f $prefix/INSTALL-PROVENANCE.json ]] && ((runtime_changed || program_changed)); then
    cp -p -- "$prefix/INSTALL-PROVENANCE.json" "$prefix/INSTALL-PROVENANCE.before-$stamp.json"
fi
mkdir -p -- "$prefix" "$state" "$(dirname -- "$config")"
if [[ $source_dir/tv_producer.py != "$prefix/tv_producer.py" ]]; then install -m 755 -- "$source_dir/tv_producer.py" "$prefix/tv_producer.py"; fi
env_quote() { local value=${1//\\/\\\\}; value=${value//\"/\\\"}; printf '"%s"' "$value"; }
unit_quote() { local value=${1//%/%%}; value=${value//\$/\$\$}; env_quote "$value"; }
if [[ ! -e $config ]]; then
    { printf 'MINISATIP='; env_quote "$binary"; printf '\nRTSP_PORT=%s\nBIND_ADDRESS=%s\nADAPTER_ARGS="' "$port" "$bind";
      for adapter in "${adapters[@]}"; do printf -- '--adapter %s ' "$adapter"; done; printf '"\n'; } > "$config"
    chmod 644 -- "$config"
fi
python3 - "$prefix" "$binary" "$config" "$state" <<'PY'
import datetime, hashlib, json, pathlib, platform, sys
prefix, binary, config, state = map(pathlib.Path, sys.argv[1:])
def digest(path): return hashlib.sha256(path.read_bytes()).hexdigest()
previous = prefix/'INSTALL-PROVENANCE.json'
predecessor = json.loads(previous.read_text()) if previous.exists() else None
record = dict(installedUtc=datetime.datetime.now(datetime.timezone.utc).isoformat(), host=platform.node(),
              component='tuner-stream producer', programSha256=digest(prefix/'tv_producer.py'),
              minisatip=str(binary), minisatipSha256=digest(binary), configuration=str(config),
              configurationSha256=digest(config), stateDirectory=str(state))
if predecessor:
    record['previousProgramSha256'] = predecessor['programSha256']
    record['previousMinisatipSha256'] = predecessor['minisatipSha256']
(prefix/'INSTALL-PROVENANCE.json').write_text(json.dumps(record,indent=2)+'\n')
PY
if ((service)); then
    if ! getent group video >/dev/null; then
        if command -v groupadd >/dev/null; then groupadd --system video; else addgroup -S video; fi
    fi
    if ! id tvstream >/dev/null 2>&1; then
        shell=$(command -v nologin || printf /bin/false)
        if command -v useradd >/dev/null; then useradd --system --no-create-home --gid video --shell "$shell" tvstream;
        else adduser -S -D -H -G video -s "$shell" tvstream; fi
    fi
    [[ $(id -u tvstream) != 0 ]] || die 'tvstream must not be root'
    chown tvstream:video -- "$state"
    chmod 750 -- "$state"
    python3 - "$state/producer.lock" <<'PY'
import grp, os, pwd, stat, sys
fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o660)
try:
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        raise SystemExit('Producer lock must be a regular file')
    os.fchown(fd, pwd.getpwnam('tvstream').pw_uid, grp.getgrnam('video').gr_gid)
    os.fchmod(fd, 0o660)
finally:
    os.close(fd)
PY
    unit=/etc/systemd/system/tv-stream.service
    [[ ! -e $unit ]] || cp -p -- "$unit" "$unit.before-$stamp"
    {
        printf '# Managed by tuner-stream installer\n[Unit]\nDescription=Linux DVB RTSP stream producer\nAfter=network.target\nStartLimitIntervalSec=0\n\n[Service]\nType=simple\nUser=tvstream\nSupplementaryGroups=video\n'
        # EnvironmentFile consumes one raw path, not an argv-quoted string.
        printf 'EnvironmentFile=%s\n' "${config//%/%%}"
        printf 'ExecStart=%s %s run --binary ${MINISATIP} --port ${RTSP_PORT} --bind ${BIND_ADDRESS} --cache-dir %s --lock-file %s $ADAPTER_ARGS\n' "$(unit_quote "$(command -v python3)")" "$(unit_quote "$prefix/tv_producer.py")" "$(unit_quote "$state")" "$(unit_quote "$state/producer.lock")"
        printf 'Restart=on-failure\nRestartSec=5\nNoNewPrivileges=true\nUMask=0027\n\n[Install]\nWantedBy=multi-user.target\n'
    } > "$unit"
    systemd-analyze verify "$unit"
    python3 - "$prefix/INSTALL-PROVENANCE.json" "$unit" <<'PY'
import hashlib, json, pathlib, sys
record, unit = map(pathlib.Path, sys.argv[1:])
data = json.loads(record.read_text())
data.update(systemdUnit=str(unit), systemdUnitSha256=hashlib.sha256(unit.read_bytes()).hexdigest())
record.write_text(json.dumps(data,indent=2)+'\n')
PY
    systemctl daemon-reload
    systemctl enable tv-stream.service
    if ((start)); then systemctl restart tv-stream.service; fi
    printf 'Service installed: tv-stream.service. Configuration preserved: %s\n' "$config"
else
    printf 'Foreground (configure explicit flags as needed):\n'
    printf 'python3 %q run --binary %q --port %q --bind %q --cache-dir %q --lock-file %q\n' "$prefix/tv_producer.py" "$binary" "$port" "$bind" "$state" "$state/producer.lock"
fi
for tool in dvbv5-scan dvb-fe-tool; do command -v "$tool" >/dev/null || printf 'Warning: %s is missing; install the dependency plan above before scanning.\n' "$tool" >&2; done
