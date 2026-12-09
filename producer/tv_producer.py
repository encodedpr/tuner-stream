#!/usr/bin/env python3
"""Linux DVB stream producer, Python 3.9+, with no third-party Python packages.

minisatip owns streaming; dvb-tools owns hardware discovery/scanning. Exported
RTSP URLs request a multiplex (pids=all); VLC playlist program= selects a service.
These are not generic single-service RTSP endpoints. Unsupported delivery systems
remain in the neutral catalog with their original fields and an export warning.
"""
import argparse
from contextlib import contextmanager
from datetime import datetime, timezone
from decimal import Decimal
import fcntl
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
from urllib.parse import urlencode, urlsplit


class ProducerError(Exception):
    """An actionable configuration, dependency, or runtime failure."""


SYSTEMS = {
    'ATSC': 'atsc', 'DVBT': 'dvbt', 'DVBT2': 'dvbt2', 'DVBS': 'dvbs',
    'DVBS2': 'dvbs2', 'DVBC': 'dvbc', 'DVBC2': 'dvbc2',
    'DVBCANNEXA': 'dvbc', 'DVBCANNEXB': 'dvbcb', 'DVBCANNEXC': 'dvbcc',
    'ISDBT': 'isdbt',
}
MODULATIONS = {'VSB/8': '8vsb', '8VSB': '8vsb', 'QPSK': 'qpsk',
               'PSK/8': '8psk', '8PSK': '8psk', 'APSK/16': '16apsk',
               'APSK/32': '32apsk', 'DQPSK': 'dqpsk', 'AUTO': 'auto'}


def integer(value, minimum, maximum, label):
    try:
        number = int(str(value), 10)
    except (TypeError, ValueError):
        raise ProducerError('%s must be an integer' % label)
    if not minimum <= number <= maximum:
        raise ProducerError('%s must be between %s and %s' % (label, minimum, maximum))
    return number


def executable(name):
    found = shutil.which(str(name))
    if not found:
        raise ProducerError('Install %s or provide its executable path; command not found: %s' % (name, name))
    return found


def parse_dvbv5(text):
    """Parse section records without collapsing repeated service names."""
    records, current = [], None
    for line_number, line in enumerate(text.splitlines(), 1):
        line = line.strip()
        if not line or line.startswith(('#', ';')):
            continue
        if line.startswith('[') and line.endswith(']'):
            current = {'name': line[1:-1], 'fields': {}}
            records.append(current)
        elif current is not None and '=' in line:
            key, value = line.split('=', 1)
            key = key.strip().upper()
            if not re.fullmatch(r'[A-Z0-9_]+', key):
                raise ProducerError('Invalid DVBv5 field on line %s' % line_number)
            current['fields'][key] = value.strip()
        else:
            raise ProducerError('Invalid DVBv5 record on line %s' % line_number)
    if not records:
        raise ProducerError('No DVBv5 records found')
    return records


def normalized_system(value):
    return re.sub(r'[^A-Z0-9]', '', value.upper())


def decimal_text(number, divisor):
    return format(Decimal(number) / Decimal(divisor), 'f').rstrip('0').rstrip('.') if number % divisor else str(number // divisor)


def rtsp_base(value):
    if any(ord(c) < 33 or ord(c) == 127 for c in value):
        raise ProducerError('base URL cannot contain whitespace or control characters')
    try:
        url = urlsplit(value)
        if url.scheme != 'rtsp' or not url.hostname or url.path not in ('', '/') or url.query or url.fragment:
            raise ValueError()
        if url.username or url.password:
            raise ValueError()
        if url.port is not None:
            integer(url.port, 1, 65535, 'RTSP port')
    except ValueError:
        raise ProducerError('base URL must be rtsp://HOST[:PORT], without credentials, path, or query')
    return value.rstrip('/') + '/'


def tuning_url(fields, frequency_hz, base):
    system = SYSTEMS.get(normalized_system(fields.get('DELIVERY_SYSTEM', '')))
    if system is None:
        raise ProducerError('unsupported delivery system %r' % fields.get('DELIVERY_SYSTEM', 'missing'))
    # libdvbv5 SAT_NUMBER / dvbv5-scan -S are zero-based DiSEqC positions;
    # SAT>IP src is one-based. -1 means DiSEqC disabled, using the default source.
    source = 1
    if system in ('dvbs', 'dvbs2') and 'SAT_NUMBER' in fields:
        satellite = integer(fields['SAT_NUMBER'], -1, 255, 'SAT_NUMBER')
        source = integer(max(0, satellite) + 1, 1, 255, 'SAT>IP source')
    params = {'src': str(source), 'freq': decimal_text(frequency_hz, 1000000), 'msys': system}
    modulation = fields.get('MODULATION', '').upper()
    if modulation and modulation not in ('AUTO', 'QAM/AUTO'):
        mtype = MODULATIONS.get(modulation)
        if not mtype:
            match = re.fullmatch(r'(?:QAM/|QAM_?)(16|32|64|128|256)', modulation)
            mtype = match.group(1) + 'qam' if match else None
        if not mtype:
            raise ProducerError('unsupported modulation %r' % modulation)
        params['mtype'] = mtype
    elif system == 'atsc' and not modulation:
        raise ProducerError('ATSC requires explicit MODULATION (8VSB or QAM)')
    if system in ('dvbs', 'dvbs2', 'dvbc', 'dvbc2', 'dvbcc'):
        params['sr'] = decimal_text(integer(fields.get('SYMBOL_RATE'), 1, 1000000000, 'SYMBOL_RATE'), 1000)
    if system in ('dvbs', 'dvbs2'):
        pol = {'HORIZONTAL': 'h', 'VERTICAL': 'v', 'LEFT': 'l', 'RIGHT': 'r',
               'H': 'h', 'V': 'v', 'L': 'l', 'R': 'r'}.get(fields.get('POLARIZATION', '').upper())
        if not pol:
            raise ProducerError('satellite service requires supported POLARIZATION')
        params['pol'] = pol
    if 'BANDWIDTH_HZ' in fields:
        params['bw'] = decimal_text(integer(fields['BANDWIDTH_HZ'], 1, 100000000, 'BANDWIDTH_HZ'), 1000000)
    for field, parameter in (('INNER_FEC', 'fec'), ('CODE_RATE_HP', 'fec'),
                             ('ROLLOFF', 'ro'), ('PILOT', 'plts'),
                             ('TRANSMISSION_MODE', 'tmode'), ('GUARD_INTERVAL', 'gi')):
        value = fields.get(field)
        if value and value.upper() != 'AUTO':
            if field == 'ROLLOFF':
                value = {'35': '0.35', '25': '0.25', '20': '0.20'}.get(value, value)
            elif field == 'PILOT':
                value = value.lower()
                if value not in ('on', 'off'):
                    raise ProducerError('unsupported PILOT %r' % value)
            else:
                value = value.lower().replace('/', '')
            if not re.fullmatch(r'[a-z0-9.]+', value):
                raise ProducerError('unsupported %s value %r' % (field, value))
            params[parameter] = value
    if fields.get('STREAM_ID') not in (None, '-1', '4294967295'):
        value = str(integer(fields['STREAM_ID'], 0, 255, 'STREAM_ID'))
        if system == 'dvbt2':
            params['plp'] = value
        elif system == 'dvbs2':
            params['isi'] = value
        else:
            raise ProducerError('STREAM_ID mapping is not supported for %s' % system)
    params['pids'] = 'all'
    return base + '?' + urlencode(params, safe=',')


def catalog_from_text(text, base):
    base = rtsp_base(base)
    channels, warnings, identities = [], [], {}
    for record in parse_dvbv5(text):
        fields = record['fields']
        if 'SERVICE_ID' not in fields:
            raise ProducerError('Record %r has no SERVICE_ID; export expects scan output, not an initial table' % record['name'])
        service_id = integer(fields['SERVICE_ID'], 0, 65535, 'SERVICE_ID')
        frequency = integer(fields.get('FREQUENCY'), 1, 100000000000, 'FREQUENCY')
        delivery = normalized_system(fields.get('DELIVERY_SYSTEM', ''))
        # Linux DVB API uses kHz for satellite and Hz for terrestrial/cable.
        frequency_hz = frequency * (1000 if delivery in ('DVBS', 'DVBS2', 'DSS', 'TURBO') else 1)
        identity = (delivery, frequency_hz, service_id, fields.get('POLARIZATION', ''),
                    fields.get('STREAM_ID', ''), fields.get('SAT_NUMBER', '-1'))
        if identity in identities:
            if identities[identity] != fields:
                raise ProducerError('Conflicting duplicate service at frequency %s, service %s' % (frequency, service_id))
            continue
        identities[identity] = fields
        audio = [integer(v, 0, 8191, 'AUDIO_PID') for v in re.split(r'[ ,]+', fields.get('AUDIO_PID', '')) if v]
        video = [integer(v, 0, 8191, 'VIDEO_PID') for v in re.split(r'[ ,]+', fields.get('VIDEO_PID', '')) if v]
        channel = {'id': hashlib.sha256(json.dumps(identity).encode()).hexdigest()[:24],
                   'name': record['name'], 'frequencyHz': frequency_hz,
                   'serviceId': service_id, 'deliverySystem': fields.get('DELIVERY_SYSTEM'),
                   'virtualChannel': fields.get('VCHANNEL'), 'audioPids': audio,
                   'videoPids': video, 'fields': fields, 'rtspUrl': None}
        try:
            channel['rtspUrl'] = tuning_url(fields, frequency_hz, base)
        except ProducerError as error:
            channel['exportWarning'] = str(error)
            warnings.append({'channelId': channel['id'], 'name': channel['name'], 'reason': str(error)})
        channels.append(channel)
    return {'schemaVersion': 1, 'generatedUtc': datetime.now(timezone.utc).isoformat(),
            'baseUrl': base.rstrip('/'), 'channels': channels, 'warnings': warnings,
            'streamSemantics': 'RTSP multiplex; VLC program option selects service; no transcoding'}


def playlist(catalog):
    lines = ['#EXTM3U', '# RTSP URLs contain multiplexes; EXT VLC program selects the service.']
    for channel in catalog['channels']:
        if not channel['rtspUrl']:
            continue
        name = channel['name'].replace('\r', ' ').replace('\n', ' ')
        virtual = (channel['virtualChannel'] or '').replace('"', '').replace('\r', '').replace('\n', '')
        lines.extend(['#EXTINF:-1 tvg-chno="%s",%s' % (virtual, name),
                      '#EXTVLCOPT:program=%s' % channel['serviceId'],
                      '#EXTVLCOPT:rtsp-tcp', channel['rtspUrl']])
    return '\n'.join(lines) + '\n'


def open_regular(path, mode, *, dir_fd=None, exclusive=False):
    """Do not follow state-file links or truncate a file before checking its type."""
    flags = os.O_NOFOLLOW | os.O_NONBLOCK
    writing = mode in ('w', 'wb')
    flags |= (os.O_WRONLY | os.O_CREAT) if writing else os.O_RDONLY
    if exclusive:
        flags |= os.O_EXCL
    descriptor = os.open(str(path), flags, 0o600, dir_fd=dir_fd)
    try:
        info = os.fstat(descriptor)
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise ProducerError('State file must be a regular file with one link: %s' % path)
        if writing:
            os.ftruncate(descriptor, 0)
        return os.fdopen(descriptor, mode, **({'encoding': 'utf-8'} if 'b' not in mode else {}))
    except BaseException:
        os.close(descriptor)
        raise


def save_catalog(catalog, output, scan_text=None):
    output = Path(output)
    output.mkdir(parents=True, exist_ok=True)
    # Prepare both outputs first. A scanner/tool/parse failure never reaches here.
    files = {'channels.m3u': playlist(catalog)}
    if scan_text is not None:
        files['channels.conf'] = scan_text
    files['catalog.json'] = json.dumps(catalog, indent=2, ensure_ascii=False) + '\n'
    # Hold directory descriptors: the service-owned parent must not redirect root
    # staging or rollback operations by renaming a directory and inserting a link.
    directory_flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    output_fd = os.open(str(output), directory_flags)
    stage_fd = None
    stage_name = '.export-' + secrets.token_hex(12)
    try:
        os.mkdir(stage_name, 0o700, dir_fd=output_fd)
        stage_fd = os.open(stage_name, directory_flags, dir_fd=output_fd)
        info = os.fstat(stage_fd)
        if info.st_uid != os.geteuid() or info.st_mode & 0o077:
            raise ProducerError('Export staging directory has unsafe ownership or permissions')
        previous, committed = {}, []
        for name, content in files.items():
            try:
                with open_regular(name, 'rb', dir_fd=output_fd) as old:
                    previous[name] = old.read()
            except FileNotFoundError:
                previous[name] = None
            with open_regular(name, 'w', dir_fd=stage_fd, exclusive=True) as prepared:
                prepared.write(content)
                prepared.flush()
                os.fsync(prepared.fileno())
        try:
            for name in files:
                os.replace(name, name, src_dir_fd=stage_fd, dst_dir_fd=output_fd)
                committed.append(name)
            os.fsync(output_fd)
        except BaseException:
            for name in reversed(committed):
                if previous[name] is None:
                    try:
                        os.unlink(name, dir_fd=output_fd)
                    except FileNotFoundError:
                        pass
                else:
                    with open_regular(name, 'wb', dir_fd=stage_fd, exclusive=True) as restore:
                        restore.write(previous[name])
                        restore.flush()
                        os.fsync(restore.fileno())
                    os.replace(name, name, src_dir_fd=stage_fd, dst_dir_fd=output_fd)
            raise
    finally:
        if stage_fd is not None:
            for name in files:
                try:
                    os.unlink(name, dir_fd=stage_fd)
                except FileNotFoundError:
                    pass
            os.close(stage_fd)
        try:
            os.rmdir(stage_name, dir_fd=output_fd)
        except OSError:
            pass
        os.close(output_fd)


def discover(device_root, sys_root, probe=False):
    devices = []
    for path in Path(device_root).glob('adapter*/frontend*'):
        a = re.fullmatch(r'adapter(\d+)', path.parent.name)
        f = re.fullmatch(r'frontend(\d+)', path.name)
        if not a or not f:
            continue
        adapter, frontend = int(a[1]), int(f[1])
        entry = {'adapter': adapter, 'frontend': frontend, 'path': str(path),
                 'readable': os.access(str(path), os.R_OK), 'writable': os.access(str(path), os.W_OK),
                 'identity': {}}
        companions = [path.parent / ('demux%d' % frontend), path.parent / ('dvr%d' % frontend)]
        entry['streamable'] = (all(p.exists() and os.access(str(p), os.R_OK) for p in [path] + companions)
                               and not os.access(str(path.parent / ('sec%d' % frontend)), os.W_OK))
        device = Path(sys_root) / 'class/dvb' / ('dvb%d.frontend%d' % (adapter, frontend)) / 'device'
        if device.exists():
            resolved = device.resolve()
            for parent in [resolved] + list(resolved.parents)[:5]:
                for field in ('manufacturer', 'product', 'idVendor', 'idProduct', 'vendor', 'device'):
                    item = parent / field
                    if field not in entry['identity'] and item.is_file():
                        try:
                            entry['identity'][field] = item.read_text(encoding='utf-8', errors='replace')[:1024].strip()
                        except OSError:
                            pass
                driver = parent / 'driver'
                if driver.is_symlink() and 'driver' not in entry['identity']:
                    entry['identity']['driver'] = driver.resolve().name
        if probe:
            tool = shutil.which('dvb-fe-tool')
            if tool:
                try:
                    result = subprocess.run([tool, '-a', str(adapter), '-f', str(frontend)],
                                            capture_output=True, text=True, timeout=10)
                    entry['capabilityProbe'] = {'returncode': result.returncode,
                                                'output': result.stdout + result.stderr}
                except subprocess.TimeoutExpired:
                    entry['capabilityProbe'] = {'error': 'dvb-fe-tool probe timed out'}
            else:
                entry['capabilityProbe'] = {'error': 'Install dvb-fe-tool (dvb-tools/v4l-utils) to probe capabilities'}
        devices.append(entry)
    devices.sort(key=lambda d: (d['adapter'], d['frontend']))
    # minisatip enumerates complete frontendN/demuxN/dvrN triplets, then compacts
    # physical adapter/frontend pairs into internal indexes. Never assume adapterN=N.
    internal = 0
    for device in devices:
        device['minisatipIndex'] = internal if device['streamable'] else None
        if device['streamable']:
            internal += 1
    return devices


@contextmanager
def tuner_lock(path):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    flags = os.O_RDWR | os.O_CREAT | getattr(os, 'O_NOFOLLOW', 0)
    descriptor = os.open(str(path), flags, 0o660)
    with os.fdopen(descriptor, 'a+') as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise ProducerError('Tuner lock is held: %s. Stop this producer or use --managed-unit for its installed service.' % path)
        yield


def check_unit(unit):
    if unit and not re.fullmatch(r'tv-stream(?:[-@][A-Za-z0-9_.:@-]+)?\.service', unit):
        raise ProducerError('Managed unit must be an explicitly configured tv-stream*.service; unrelated services are never stopped')


@contextmanager
def paused_service(unit):
    check_unit(unit)
    active, tool = False, None
    if unit:
        tool = executable('systemctl')
        result = subprocess.run([tool, 'is-active', '--quiet', unit], capture_output=True, text=True)
        if result.returncode not in (0, 3):
            raise ProducerError('Cannot inspect managed service %s: %s' % (unit, result.stderr.strip()))
        active = result.returncode == 0
    try:
        if active:
            result = subprocess.run([tool, 'stop', unit], capture_output=True, text=True)
            if result.returncode:
                raise ProducerError('Cannot stop managed service %s; run with service-management permission: %s' % (unit, result.stderr.strip()))
        yield
    finally:
        if active:
            result = subprocess.run([tool, 'start', unit], capture_output=True, text=True)
            if result.returncode:
                raise ProducerError('Scan ended but managed service %s could not be restored: %s' % (unit, result.stderr.strip()))


@contextmanager
def scan_signals():
    # SIGTERM must unwind service restoration, not exit with the service paused.
    def interrupted(signum, frame):
        raise KeyboardInterrupt()
    previous = signal.signal(signal.SIGTERM, interrupted)
    try:
        yield
    finally:
        signal.signal(signal.SIGTERM, previous)


def extra_scan_args(values):
    allowed_flags = {'-v', '--verbose', '-N', '--nit', '-G', '--get_frontend', '-R', '--streaming', '-p', '--parse-other-nit'}
    numeric = {'-T': (1, 100), '--timeout-multiply': (1, 100), '-W': (0, 60000), '--wait': (0, 60000),
               '-w': (-1, 1), '--lna': (-1, 1), '-U': (0, 100000000), '--freq_bpf': (0, 100000000)}
    result, index = [], 0
    while index < len(values):
        token = values[index]
        key, equal, value = token.partition('=')
        if key in allowed_flags and not equal:
            result.append(key)
        elif key in numeric:
            if not equal:
                index += 1
                if index >= len(values):
                    raise ProducerError('Missing value for scan option %s' % key)
                value = values[index]
            low, high = numeric[key]
            result.extend([key, str(integer(value, low, high, key))])
        else:
            raise ProducerError('Unsupported --scan-arg %r; output/device arguments are controlled by this producer' % token)
        index += 1
    return result


def server_args(values):
    """Advanced dish/tuner controls are explicit argv tokens, never shell code."""
    flags = {'-k', '--no-all-pids'}
    valued = {'-L', '--lnb', '-u', '--unicable', '-j', '--jess', '-d', '--diseqc',
              '-q', '--diseqc-timing', '-A', '--virtual-diseqc', '-Y', '--delsys',
              '-Z', '--adapter-timeout', '-1', '--demux-dev', '-b', '--buffer',
              '-B', '--app-buffer', '-H', '--threshold', '-M', '--multiplier'}
    result, index = [], 0
    while index < len(values):
        key, equal, value = values[index].partition('=')
        if key in flags and not equal:
            result.append(key)
        elif key in valued:
            if not equal:
                index += 1
                if index >= len(values):
                    raise ProducerError('Missing value for server option %s' % key)
                value = values[index]
            if not value or len(value) > 4096 or any(ord(c) < 32 for c in value):
                raise ProducerError('Invalid value for server option %s' % key)
            result.extend([key, value])
        else:
            raise ProducerError('Unsupported --server-arg %r; lifecycle, adapters, paths and listeners use dedicated options' % values[index])
        index += 1
    return result


def preserve_scan_satellite(text, satellite):
    """Carry explicit zero-based -S through scanners that omit SAT_NUMBER.

    libdvbv5 normally writes it unchanged. Keep the DVBv5 file zero-based too,
    so later exports and dvbv5-zap observe the same physical dish selection.
    """
    if satellite is None:
        return text
    expected = integer(satellite, 0, 255, 'satellite')
    records = parse_dvbv5(text)
    changed = False
    for record in records:
        fields = record['fields']
        if normalized_system(fields.get('DELIVERY_SYSTEM', '')) not in ('DVBS', 'DVBS2'):
            continue
        if 'SAT_NUMBER' in fields:
            if integer(fields['SAT_NUMBER'], -1, 255, 'SAT_NUMBER') != expected:
                raise ProducerError('Scanner SAT_NUMBER conflicts with explicit --satellite %s; previous catalog retained' % expected)
        else:
            fields['SAT_NUMBER'] = str(expected)
            changed = True
    if not changed:
        return text
    return ''.join('[%s]\n%s\n' % (record['name'], ''.join('%s = %s\n' % item for item in record['fields'].items()))
                   for record in records)


def do_scan(args):
    check_unit(args.managed_unit)
    table = Path(args.table).resolve()
    if not table.is_file():
        raise ProducerError('Initial DVBv5 tuning table does not exist: %s' % table)
    parse_dvbv5(table.read_text(encoding='utf-8-sig'))
    adapter = integer(args.adapter, 0, 255, 'adapter')
    frontend = integer(args.frontend, 0, 255, 'frontend')
    demux = integer(args.demux, 0, 255, 'demux')
    if args.country and not re.fullmatch('[A-Za-z]{2}', args.country):
        raise ProducerError('country must be an ISO two-letter code')
    tool = executable(args.scan_binary)
    # Fixed output format and frequency plan ensure the scan cannot overwrite user paths.
    argv = [tool, '-a', str(adapter), '-f', str(frontend), '-d', str(demux), '-I', 'DVBV5', '-O', 'DVBV5']
    if args.file_freqs_only:
        argv.append('-F')
    if args.country:
        argv.extend(['-C', args.country.upper()])
    if args.lnb:
        if not re.fullmatch('[A-Za-z0-9_.+-]+', args.lnb):
            raise ProducerError('LNB must be a dvbv5-scan LNB alias, without whitespace')
        argv.extend(['-l', args.lnb])
    if args.satellite is not None:
        argv.extend(['-S', str(integer(args.satellite, 0, 255, 'satellite'))])
    argv.extend(extra_scan_args(args.scan_arg))
    rtsp_base(args.base_url)
    if args.dry_run:
        print(json.dumps({'argv': argv + ['-o', '<temporary-scan-output>', str(table)],
                          'managedUnit': args.managed_unit, 'outputDirectory': str(args.output_dir)}))
        return 0
    device = Path(args.device_root) / ('adapter%d' % adapter) / ('frontend%d' % frontend)
    if not device.exists():
        raise ProducerError('No frontend at %s. Connect a supported tuner and inspect devices --probe.' % device)
    output = Path(args.output_dir)
    output.mkdir(parents=True, exist_ok=True)
    lock = args.lock_file or output / 'producer.lock'
    timeout = integer(args.timeout, 1, 604800, 'timeout') if args.timeout is not None else None
    with paused_service(args.managed_unit), tuner_lock(lock), tempfile.TemporaryDirectory(prefix='tv-stream-scan-') as temporary:
        scanned = Path(temporary) / 'channels.conf'
        log = output / 'scan.log'
        with open_regular(log, 'w') as handle:
            try:
                child = subprocess.Popen(argv + ['-o', str(scanned), str(table)], stdout=handle,
                                         stderr=subprocess.STDOUT, env=dict(os.environ, LC_ALL='C'))
                try:
                    returncode = child.wait(timeout=timeout)
                except (subprocess.TimeoutExpired, KeyboardInterrupt) as error:
                    child.terminate()  # Only the scanner this process started.
                    try:
                        child.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        child.kill()
                        child.wait()
                    if isinstance(error, KeyboardInterrupt):
                        raise
                    raise ProducerError('Scan timed out; previous catalog retained. See %s' % log)
            except OSError as error:
                raise ProducerError('Could not start scanner: %s' % error)
        if returncode or not scanned.is_file() or not scanned.stat().st_size:
            raise ProducerError('Scan failed (exit %s or empty output); previous catalog retained. See %s' % (returncode, log))
        expected = {integer(r['fields']['FREQUENCY'], 1, 100000000000, 'FREQUENCY')
                    for r in parse_dvbv5(table.read_text(encoding='utf-8-sig')) if 'FREQUENCY' in r['fields']}
        with open_regular(log, 'rb') as scan_log:
            attempted = {int(f) for f in re.findall(r'Scanning frequency #\d+\s+(\d+)', scan_log.read().decode('utf-8', errors='replace'))}
        if args.file_freqs_only and (not expected or not expected.issubset(attempted)):
            raise ProducerError('Scan coverage incomplete despite exit zero; previous catalog retained. Missing frequencies: %s. See %s' % (sorted(expected - attempted), log))
        scan_text = preserve_scan_satellite(scanned.read_text(encoding='utf-8-sig', errors='replace'), args.satellite)
        catalog = catalog_from_text(scan_text, args.base_url)
        catalog['scan'] = {'adapter': adapter, 'frontend': frontend, 'initialTable': table.name,
                           'country': args.country, 'lnb': args.lnb, 'satellite': args.satellite,
                           'extraOptions': args.scan_arg, 'returncode': returncode,
                           'fileFrequenciesOnly': args.file_freqs_only,
                           'expectedFrequencies': sorted(expected), 'attemptedFrequencies': sorted(attempted),
                           'coverageNote': 'Tool exited normally; reception and total frequency coverage must be checked in scan.log.'}
        save_catalog(catalog, output, scan_text)
    print(json.dumps({'channels': len(catalog['channels']), 'warnings': catalog['warnings'], 'outputDirectory': str(output)}))
    return 0


def do_run(args):
    binary = executable(args.binary)
    port = integer(args.port, 1, 65535, 'port')
    try:
        bind_address = ipaddress.ip_address(args.bind)
    except ValueError:
        raise ProducerError('bind must be an IPv4 or IPv6 address')
    devices = discover(args.device_root, args.sys_root)
    available = {d['adapter'] for d in devices if d['streamable']}
    selected = sorted({integer(v, 0, 255, 'adapter') for v in args.adapter}) if args.adapter else sorted(available)
    if not selected or set(selected) - available:
        raise ProducerError('Configured DVB adapters lack accessible frontend/demux/dvr triplets. Connect a supported tuner and run devices --probe; available adapters: %s' % sorted(available))
    cache = Path(args.cache_dir)
    cache.mkdir(parents=True, exist_ok=True)
    internal = [str(d['minisatipIndex']) for d in devices if d['streamable'] and d['adapter'] in selected]
    argv = [binary, '-f', '-e', ','.join(internal), '-y', str(port), '-V', args.bind,
            '-G', '-U', '127.0.0.1', '-x', str(integer(args.http_port, 1, 65535, 'HTTP port')), '-z', str(cache)]
    if bind_address.version == 6:
        argv.append('-4')  # minisatip's historical flag toggles its default IPv4-only mode.
    argv.extend(server_args(args.server_arg))
    with tuner_lock(args.lock_file or cache / 'producer.lock'):
        child = subprocess.Popen(argv)
        previous = {}
        def forward(signum, frame):
            if child.poll() is None:
                child.send_signal(signum)
        try:
            for signum in (signal.SIGTERM, signal.SIGINT):
                previous[signum] = signal.signal(signum, forward)
            code = child.wait()
        finally:
            for signum, handler in previous.items():
                signal.signal(signum, handler)
        return code if code >= 0 else 128 - code


def parser():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest='command', required=True)
    def hardware(command):
        command.add_argument('--device-root', default='/dev/dvb')
        command.add_argument('--sys-root', default='/sys')
    def output(command):
        command.add_argument('--output-dir', default=str(Path.home() / '.local/state/tv-stream'))
    def base(command):
        command.add_argument('--base-url', default='rtsp://127.0.0.1:8554')
    devices = sub.add_parser('devices', help='List Linux DVB frontends and optional dvb-fe-tool capability output')
    hardware(devices)
    devices.add_argument('--probe', action='store_true')
    export = sub.add_parser('export', help='Export DVBv5 services as neutral JSON and VLC M3U')
    export.add_argument('--input', required=True)
    output(export)
    base(export)
    scan = sub.add_parser('scan', help='Scan a supplied DVBv5 table; preserve old catalog on failure')
    hardware(scan)
    output(scan)
    base(scan)
    scan.add_argument('--table', required=True)
    scan.add_argument('--adapter', default=0)
    scan.add_argument('--frontend', default=0)
    scan.add_argument('--demux', default=0)
    scan.add_argument('--country')
    scan.add_argument('--lnb')
    scan.add_argument('--satellite', help='Zero-based dvbv5-scan DiSEqC position; exported SAT>IP src is position+1')
    scan.add_argument('--scan-arg', action='append', default=[], help='Allowed tool option token; use --scan-arg=-T --scan-arg=2')
    scan.add_argument('--scan-binary', default='dvbv5-scan')
    scan.add_argument('--managed-unit', help='Explicit tv-stream*.service to pause and restore; never inferred')
    scan.add_argument('--lock-file')
    scan.add_argument('--timeout', help='Optional total seconds; full scan has no default wall-clock cutoff')
    scan.add_argument('--dry-run', action='store_true')
    scan.add_argument('--file-freqs-only', action='store_true', help='Bound scan to table frequencies; otherwise allow NIT-discovered transponders')
    status = sub.add_parser('status', help='Report catalog, devices, and optional managed unit state')
    hardware(status)
    output(status)
    status.add_argument('--managed-unit')
    run = sub.add_parser('run', help='Run installed minisatip in foreground under the shared tuner lock')
    hardware(run)
    run.add_argument('--binary', default='minisatip')
    run.add_argument('--adapter', action='append')
    run.add_argument('--port', default=8554)
    run.add_argument('--bind', default='127.0.0.1')
    run.add_argument('--http-port', default=8080)
    run.add_argument('--cache-dir', default=str(Path.home() / '.local/state/tv-stream'))
    run.add_argument('--lock-file')
    run.add_argument('--server-arg', '--minisatip-arg', action='append', default=[],
                     help='Advanced LNB/DiSEqC/Unicable/tuner argv token; adapter numbers here use minisatip internal indexes')
    return p


def main(argv=None):
    args = parser().parse_args(argv)
    try:
        if args.command == 'devices':
            print(json.dumps({'devices': discover(args.device_root, args.sys_root, args.probe)}, indent=2))
        elif args.command == 'export':
            catalog = catalog_from_text(Path(args.input).read_text(encoding='utf-8-sig', errors='replace'), args.base_url)
            save_catalog(catalog, args.output_dir)
            print(json.dumps({'channels': len(catalog['channels']), 'warnings': catalog['warnings']}))
        elif args.command == 'scan':
            with scan_signals():
                return do_scan(args)
        elif args.command == 'run':
            return do_run(args)
        elif args.command == 'status':
            check_unit(args.managed_unit)
            path = Path(args.output_dir) / 'catalog.json'
            try:
                with open_regular(path, 'r') as saved:
                    catalog = json.load(saved)
            except FileNotFoundError:
                catalog = None
            state = {'devices': discover(args.device_root, args.sys_root), 'catalogPath': str(path),
                     'channels': len(catalog['channels']) if catalog else 0, 'service': None}
            if args.managed_unit:
                result = subprocess.run([executable('systemctl'), 'is-active', args.managed_unit],
                                        capture_output=True, text=True)
                state['service'] = {'unit': args.managed_unit, 'state': result.stdout.strip(), 'returncode': result.returncode}
            print(json.dumps(state, indent=2))
        return 0
    except (ProducerError, OSError, ValueError) as error:
        print('tv-producer: %s' % error, file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        print('tv-producer: interrupted; managed service restoration attempted', file=sys.stderr)
        return 130


if __name__ == '__main__':
    sys.exit(main())
