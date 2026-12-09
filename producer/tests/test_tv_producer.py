"""Behavioral CLI tests; fake tools never open a real tuner or service."""
import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import signal
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "tv_producer.py"
CHANNELS = """[Same name]
SERVICE_ID = 3
VCHANNEL = 5.1
FREQUENCY = 500000000
MODULATION = VSB/8
DELIVERY_SYSTEM = ATSC
VIDEO_PID = 49
AUDIO_PID = 52 53
[Same name]
SERVICE_ID = 4
FREQUENCY = 500000000
MODULATION = VSB/8
DELIVERY_SYSTEM = ATSC
VIDEO_PID = 65
AUDIO_PID = 68
[Same name]
SERVICE_ID = 3
FREQUENCY = 600000000
MODULATION = VSB/8
DELIVERY_SYSTEM = ATSC
VIDEO_PID = 49
"""


class ProducerCliTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.out = self.root / "state"
        self.source = self.root / "channels.conf"
        self.source.write_text(CHANNELS)
        self.devices = self.root / "dev/dvb"
        (self.devices / "adapter2").mkdir(parents=True)
        (self.devices / "adapter2/frontend0").touch()
        (self.devices / "adapter2/demux0").touch()
        (self.devices / "adapter2/dvr0").touch()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.env = dict(os.environ, PATH=str(self.bin) + os.pathsep + os.environ["PATH"])
        self.calls = self.root / "calls.jsonl"

    def tearDown(self):
        self.tmp.cleanup()

    def cli(self, *args):
        return subprocess.run([sys.executable, str(SCRIPT), *map(str, args)],
                              capture_output=True, text=True, env=self.env)

    def fake(self, name, body):
        path = self.bin / name
        path.write_text("#!" + sys.executable + "\n" + body)
        path.chmod(0o755)
        return path

    def scanner(self, fail=False):
        return self.fake("dvbv5-scan", "import pathlib,sys,json\n"
                         + "a=sys.argv[1:]\n"
                         + f"pathlib.Path({str(self.calls)!r}).write_text(json.dumps(a))\n"
                         + ("sys.exit(7)\n" if fail else
                            f"pathlib.Path(a[a.index('-o')+1]).write_text({CHANNELS!r})\n"
                            "print('Scanning frequency #1 500000000')\n"))

    def export(self, source=None):
        return self.cli("export", "--input", source or self.source,
                        "--output-dir", self.out, "--base-url", "rtsp://example.test:8554")

    def test_export_preserves_duplicate_names_and_service_identity(self):
        result = self.export()
        self.assertEqual(result.returncode, 0, result.stderr)
        catalog = json.loads((self.out / "catalog.json").read_text())
        self.assertEqual(len(catalog["channels"]), 3)
        self.assertEqual(catalog["channels"][0]["audioPids"], [52, 53])
        self.assertEqual(catalog["channels"][0]["virtualChannel"], "5.1")
        self.assertEqual(len({c["id"] for c in catalog["channels"]}), 3)
        playlist = (self.out / "channels.m3u").read_text()
        self.assertEqual(playlist.count("#EXTINF:"), 3)
        self.assertIn("#EXTVLCOPT:program=4", playlist)
        self.assertIn("freq=500&msys=atsc", playlist)
        self.assertIn("pids=all", playlist)

    def test_satellite_frequency_units_and_tuning_fields(self):
        self.source.write_text("[Satellite]\nSERVICE_ID=8\nFREQUENCY=11538000\n"
                               "DELIVERY_SYSTEM=DVBS2\nPOLARIZATION=HORIZONTAL\n"
                               "SYMBOL_RATE=22000000\nMODULATION=PSK/8\n")
        result = self.export()
        self.assertEqual(result.returncode, 0, result.stderr)
        item = json.loads((self.out / "catalog.json").read_text())["channels"][0]
        self.assertEqual(item["frequencyHz"], 11538000000)
        self.assertIn("freq=11538", item["rtspUrl"])
        self.assertIn("sr=22000", item["rtspUrl"])
        self.assertIn("pol=h", item["rtspUrl"])

    def test_invalid_export_preserves_existing_files(self):
        self.assertEqual(self.export().returncode, 0)
        before = {p.name: p.read_bytes() for p in self.out.glob("*.json")}
        self.source.write_text("[Broken]\nSERVICE_ID=70000\nFREQUENCY=4\n")
        result = self.export()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(before, {p.name: p.read_bytes() for p in self.out.glob("*.json")})

    def test_unknown_delivery_system_retained_without_false_rtsp_support(self):
        self.source.write_text("[Future]\nSERVICE_ID=2\nFREQUENCY=123000000\nDELIVERY_SYSTEM=DTMB\n")
        result = self.export()
        self.assertEqual(result.returncode, 0, result.stderr)
        data = json.loads((self.out / "catalog.json").read_text())
        self.assertIsNone(data["channels"][0]["rtspUrl"])
        self.assertTrue(data["warnings"])

    def test_discovery_reports_multiple_frontends_without_hardware_assumptions(self):
        (self.devices / "adapter2/frontend1").touch()
        result = self.cli("devices", "--device-root", self.devices, "--sys-root", self.root / "sys")
        self.assertEqual(result.returncode, 0, result.stderr)
        data = json.loads(result.stdout)
        self.assertEqual([(d["adapter"], d["frontend"]) for d in data["devices"]], [(2, 0), (2, 1)])

    def scan_args(self):
        return ["scan", "--table", self.source, "--output-dir", self.out,
                "--adapter", "2", "--device-root", self.devices, "--country", "US"]

    def test_scan_explicit_argv_and_atomic_failed_scan(self):
        self.scanner()
        result = self.cli(*self.scan_args())
        self.assertEqual(result.returncode, 0, result.stderr)
        args = json.loads(self.calls.read_text())
        self.assertNotIn("-F", args)
        self.assertEqual(args[args.index("-a") + 1], "2")
        before = (self.out / "catalog.json").read_bytes()
        self.scanner(fail=True)
        result = self.cli(*self.scan_args())
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("scan", result.stderr.lower())
        self.assertEqual((self.out / "catalog.json").read_bytes(), before)

    def test_scan_restores_only_explicit_active_managed_service_after_failure(self):
        self.scanner(fail=True)
        self.fake("systemctl", "import sys,pathlib\n"
                  + f"p=pathlib.Path({str(self.root / 'service-calls')!r})\n"
                  + "with p.open('a') as f: f.write(' '.join(sys.argv[1:])+'\\n')\n"
                  + "sys.exit(0)\n")
        result = self.cli(*self.scan_args(), "--managed-unit", "tv-stream.service")
        self.assertNotEqual(result.returncode, 0)
        calls = (self.root / "service-calls").read_text().splitlines()
        self.assertEqual(calls, ["is-active --quiet tv-stream.service",
                                 "stop tv-stream.service", "start tv-stream.service"])

    def test_unmanaged_unit_is_rejected(self):
        result = self.cli(*self.scan_args(), "--managed-unit", "ssh.service", "--dry-run")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("tv-stream", result.stderr)

    def test_dry_run_never_stops_service_or_scans(self):
        self.scanner()
        result = self.cli(*self.scan_args(), "--managed-unit", "tv-stream.service", "--dry-run")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.calls.exists())
        self.assertFalse((self.out / "catalog.json").exists())
        self.assertIn("argv", json.loads(result.stdout))

    def test_lock_contention_does_not_touch_device(self):
        self.scanner()
        lock = self.root / "producer.lock"
        with lock.open("w") as handle:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            result = self.cli(*self.scan_args(), "--lock-file", lock)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("lock", result.stderr.lower())
        self.assertFalse(self.calls.exists())

    def test_scan_extra_options_cannot_override_output_or_run_shell(self):
        self.scanner()
        result = self.cli(*self.scan_args(), "--scan-arg=--output=/tmp/unwanted", "--dry-run")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.calls.exists())

    def test_run_uses_discovered_adapters_and_correct_bind(self):
        binary = self.fake("minisatip", "import json,pathlib,sys\n"
                           + f"pathlib.Path({str(self.calls)!r}).write_text(json.dumps(sys.argv[1:]))\n")
        result = self.cli("run", "--binary", binary, "--port", "8554", "--bind", "127.0.0.1",
                          "--device-root", self.devices, "--cache-dir", self.out)
        self.assertEqual(result.returncode, 0, result.stderr)
        args = json.loads(self.calls.read_text())
        # minisatip compacts physical adapter2/frontend0 into its internal index0.
        self.assertEqual(args[args.index("-e") + 1], "0")
        self.assertEqual(args[args.index("-V") + 1], "127.0.0.1")
        self.assertEqual(args[args.index("-U") + 1], "127.0.0.1")
        self.assertIn("-G", args)

    def test_missing_tool_is_actionable(self):
        result = self.cli("run", "--binary", "/missing/minisatip", "--device-root", self.devices,
                          "--cache-dir", self.out)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("minisatip", result.stderr)
        self.assertIn("install", result.stderr.lower())

    def test_missing_demux_dvr_is_not_advertised_as_streamable(self):
        (self.devices / "adapter2/dvr0").unlink()
        binary = self.fake("minisatip", "raise SystemExit(0)\n")
        result = self.cli("run", "--binary", binary, "--device-root", self.devices,
                          "--cache-dir", self.out)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("demux", result.stderr)

    def test_explicit_bounded_scan_rejects_partial_zero_exit(self):
        self.scanner()
        result = self.cli(*self.scan_args(), "--file-freqs-only")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("coverage", result.stderr.lower())
        self.assertFalse((self.out / "catalog.json").exists())

    def test_sigterm_scan_restores_service_and_preserves_catalog(self):
        self.assertEqual(self.export().returncode, 0)
        before = (self.out / 'catalog.json').read_bytes()
        self.fake('dvbv5-scan', 'import time,pathlib\n'
                  + f'pathlib.Path({str(self.calls)!r}).touch()\n'
                  + 'time.sleep(30)\n')
        self.fake('systemctl', 'import sys,pathlib\n'
                  + f'p=pathlib.Path({str(self.root / "service-calls")!r})\n'
                  + "with p.open('a') as f: f.write(' '.join(sys.argv[1:])+'\\n')\n")
        child = subprocess.Popen([sys.executable, str(SCRIPT), *map(str, self.scan_args()),
                                  '--managed-unit', 'tv-stream.service'],
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=self.env)
        try:
            deadline = time.monotonic() + 5
            while not self.calls.exists() and time.monotonic() < deadline:
                time.sleep(.02)
            self.assertTrue(self.calls.exists(), 'scanner never started')
            child.send_signal(signal.SIGTERM)
            stdout, stderr = child.communicate(timeout=5)
            self.assertNotEqual(child.returncode, 0)
            self.assertEqual((self.out / 'catalog.json').read_bytes(), before)
            self.assertEqual((self.root / 'service-calls').read_text().splitlines()[-1],
                             'start tv-stream.service')
        finally:
            if child.poll() is None:
                child.kill()
                child.communicate()

    def test_run_allows_explicit_satellite_backend_options_as_argv(self):
        binary = self.fake('minisatip', 'import pathlib,json,sys\n'
                           + f'pathlib.Path({str(self.calls)!r}).write_text(json.dumps(sys.argv[1:]))\n')
        result = self.cli('run', '--binary', binary, '--device-root', self.devices,
                          '--cache-dir', self.out, '--server-arg=-L', '--server-arg=*:10750-0-0')
        self.assertEqual(result.returncode, 0, result.stderr)
        args = json.loads(self.calls.read_text())
        self.assertEqual(args[-2:], ['-L', '*:10750-0-0'])

    def test_base_url_control_characters_are_rejected(self):
        result = self.cli('export', '--input', self.source, '--output-dir', self.out,
                          '--base-url', 'rtsp://example.test\n')
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.out / 'catalog.json').exists())

    def test_satellite_source_is_part_of_service_identity(self):
        record = '[Sat]\nSERVICE_ID=3\nFREQUENCY=11538000\nDELIVERY_SYSTEM=DVBS2\nPOLARIZATION=H\nSYMBOL_RATE=22000000\n'
        self.source.write_text(record + 'SAT_NUMBER=0\n' + record + 'SAT_NUMBER=1\n')
        result = self.export()
        self.assertEqual(result.returncode, 0, result.stderr)
        data = json.loads((self.out / 'catalog.json').read_text())
        self.assertEqual(len(data['channels']), 2)
        self.assertIn('src=1', data['channels'][0]['rtspUrl'])
        self.assertIn('src=2', data['channels'][1]['rtspUrl'])

    def test_scan_satellite_selection_survives_missing_tool_output_field(self):
        satellite = ('[Sat]\nSERVICE_ID=3\nFREQUENCY=11538000\nDELIVERY_SYSTEM=DVBS2\n'
                     'POLARIZATION=H\nSYMBOL_RATE=22000000\n')
        self.source.write_text(satellite)
        self.fake('dvbv5-scan', 'import pathlib,sys\n'
                  + f'pathlib.Path(sys.argv[sys.argv.index("-o")+1]).write_text({satellite!r})\n')
        result = self.cli(*self.scan_args(), '--satellite', '1')
        self.assertEqual(result.returncode, 0, result.stderr)
        data = json.loads((self.out / 'catalog.json').read_text())
        self.assertEqual(data['channels'][0]['fields']['SAT_NUMBER'], '1')
        self.assertIn('src=2', data['channels'][0]['rtspUrl'])
        self.assertIn('SAT_NUMBER = 1', (self.out / 'channels.conf').read_text())
        result = self.cli('export', '--input', self.out / 'channels.conf', '--output-dir', self.root / 'reexport')
        self.assertEqual(result.returncode, 0, result.stderr)
        data = json.loads((self.root / 'reexport/catalog.json').read_text())
        self.assertIn('src=2', data['channels'][0]['rtspUrl'])

    def test_conflicting_scan_satellite_selection_preserves_catalog(self):
        self.assertEqual(self.export().returncode, 0)
        before = (self.out / 'catalog.json').read_bytes()
        satellite = ('[Sat]\nSERVICE_ID=3\nFREQUENCY=11538000\nDELIVERY_SYSTEM=DVBS2\n'
                     'POLARIZATION=H\nSYMBOL_RATE=22000000\nSAT_NUMBER=0\n')
        self.fake('dvbv5-scan', 'import pathlib,sys\n'
                  + f'pathlib.Path(sys.argv[sys.argv.index("-o")+1]).write_text({satellite!r})\n')
        result = self.cli(*self.scan_args(), '--satellite', '1')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('SAT_NUMBER', result.stderr)
        self.assertEqual((self.out / 'catalog.json').read_bytes(), before)

    def test_scan_log_symlink_cannot_truncate_another_file(self):
        self.out.mkdir()
        victim = self.root / 'private-victim.txt'
        victim.write_text('private fixture content')
        (self.out / 'scan.log').symlink_to(victim)
        self.fake('dvbv5-scan', 'raise SystemExit(0)\n')
        result = self.cli(*self.scan_args())
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(victim.read_text(), 'private fixture content')

    def test_export_does_not_read_symlinked_previous_outputs(self):
        self.out.mkdir()
        victim = self.root / 'private-victim.txt'
        victim.write_text('private fixture content')
        (self.out / 'channels.m3u').symlink_to(victim)
        result = self.export()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(victim.read_text(), 'private fixture content')
        self.assertFalse((self.out / 'catalog.json').exists())
        self.assertNotIn('private fixture content', result.stdout + result.stderr)

    def test_scan_log_hardlink_cannot_truncate_another_file(self):
        self.out.mkdir()
        victim = self.root / 'private-victim.txt'
        victim.write_text('private fixture content')
        os.link(victim, self.out / 'scan.log')
        self.fake('dvbv5-scan', 'raise SystemExit(0)\n')
        result = self.cli(*self.scan_args())
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(victim.read_text(), 'private fixture content')

    def test_scan_log_fifo_is_rejected_without_waiting_for_a_reader(self):
        self.out.mkdir()
        os.mkfifo(self.out / 'scan.log')
        self.fake('dvbv5-scan', 'raise SystemExit(0)\n')
        result = subprocess.run([sys.executable, str(SCRIPT), *map(str, self.scan_args())],
                                capture_output=True, text=True, env=self.env, timeout=5)
        self.assertNotEqual(result.returncode, 0)

    def test_export_staging_directory_cannot_be_redirected(self):
        import importlib.util
        from unittest.mock import patch
        spec = importlib.util.spec_from_file_location('producer_race_test', SCRIPT)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        self.out.mkdir()
        victim = self.root / 'private-directory'
        victim.mkdir()
        private_file = victim / 'catalog.json'
        private_file.write_text('private fixture content')
        original_replace = module.os.replace
        redirected = []

        def redirect_after_first_replace(*args, **kwargs):
            result = original_replace(*args, **kwargs)
            if not redirected:
                stage = next(self.out.glob('.export-*'))
                stage.rename(self.root / 'moved-stage')
                stage.symlink_to(victim, target_is_directory=True)
                redirected.append(True)
            return result

        error = None
        with patch.object(module.os, 'replace', side_effect=redirect_after_first_replace):
            try:
                module.save_catalog(module.catalog_from_text(CHANNELS, 'rtsp://127.0.0.1:8554'), self.out)
            except Exception as caught:
                error = caught
        self.assertEqual(private_file.read_text(), 'private fixture content')
        self.assertIsNone(error)
        self.assertTrue((self.out / 'catalog.json').is_file())

    def test_export_commit_failure_restores_previous_outputs(self):
        import importlib.util
        from unittest.mock import patch
        spec = importlib.util.spec_from_file_location('producer_rollback_test', SCRIPT)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        catalog = module.catalog_from_text(CHANNELS, 'rtsp://127.0.0.1:8554')
        module.save_catalog(catalog, self.out)
        before = {p.name: p.read_bytes() for p in self.out.iterdir() if p.is_file()}
        catalog['channels'][0]['name'] = 'Changed fixture name'
        original_replace = module.os.replace
        calls = []

        def fail_second_commit(*args, **kwargs):
            calls.append(True)
            if len(calls) == 2:
                raise OSError('injected publication failure')
            return original_replace(*args, **kwargs)

        with patch.object(module.os, 'replace', side_effect=fail_second_commit):
            with self.assertRaises(OSError):
                module.save_catalog(catalog, self.out)
        self.assertEqual({p.name: p.read_bytes() for p in self.out.iterdir() if p.is_file()}, before)

    def test_ipv6_bind_enables_backend_ipv6_mode(self):
        binary = self.fake('minisatip', 'import pathlib,json,sys\n'
                           + f'pathlib.Path({str(self.calls)!r}).write_text(json.dumps(sys.argv[1:]))\n')
        result = self.cli('run', '--binary', binary, '--device-root', self.devices,
                          '--cache-dir', self.out, '--bind', '::1')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('-4', json.loads(self.calls.read_text()))


if __name__ == "__main__":
    unittest.main()
