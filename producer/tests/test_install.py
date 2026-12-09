import os
import json
import hashlib
import io
import re
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest import mock


INSTALLER = Path(__file__).resolve().parents[1] / 'install.sh'


class InstallerTests(unittest.TestCase):
    def setUp(self):
        source = tempfile.TemporaryDirectory()
        self.addCleanup(source.cleanup)
        self.installer = Path(source.name) / 'install.sh'
        shutil.copyfile(INSTALLER, self.installer)
        (self.installer.parent / 'tv_producer.py').write_text('# installer payload fixture\n')

    def invoke(self, *args, env=None):
        return subprocess.run(['bash', str(self.installer), *map(str, args)],
                              text=True, capture_output=True, env=env)

    def test_dry_run_dependency_plans_do_not_install(self):
        expected = {
            'apt-get': 'apt-get install -y --no-install-recommends python3 dvb-tools dtv-scan-tables',
            'dnf': 'dnf install -y python3 dvb-tools dtv-scan-tables',
            'yum': 'yum install -y python3 dvb-tools dtv-scan-tables',
            'zypper': 'zypper --non-interactive install python3 dvb-utils dtv-scan-tables-v5',
            'pacman': 'pacman -S --needed --noconfirm python v4l-utils',
            'apk': 'apk add python3 v4l-utils-dvbv5',
        }
        for manager, command in expected.items():
            with self.subTest(manager=manager), tempfile.TemporaryDirectory() as directory:
                marker = Path(directory) / 'executed'
                fake = Path(directory) / manager
                fake.write_text('#!/bin/sh\nprintf invoked > "$INSTALL_TEST_MARKER"\n')
                fake.chmod(0o755)
                env = dict(os.environ, PATH=directory + ':' + os.environ['PATH'],
                           INSTALL_TEST_MARKER=str(marker))
                result = self.invoke('--dry-run', '--install-dependencies',
                                     '--package-manager', manager, env=env)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(command, result.stdout)
                if manager == 'apt-get':
                    self.assertIn('Refresh plan: apt-get update', result.stdout)
                self.assertFalse(marker.exists(), 'dry-run executed package manager')

    def test_build_is_explicit_and_dry_run_does_not_fetch(self):
        with tempfile.TemporaryDirectory() as directory:
            result = self.invoke('--dry-run', '--build-minisatip', '--install-dependencies',
                                 '--prefix', Path(directory) / 'program', '--package-manager', 'apt-get')
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn('build-essential cmake libssl-dev', result.stdout)
            self.assertIn('473810204decb19b328daa1f5e93dfdef9b7f3d4', result.stdout)
            self.assertFalse((Path(directory) / 'program').exists())
            alpine = self.invoke('--dry-run', '--build-minisatip', '--install-dependencies',
                                 '--package-manager', 'apk')
            self.assertEqual(alpine.returncode, 0, alpine.stderr)
            self.assertIn('build-base cmake openssl-dev linux-headers', alpine.stdout)

    def extract_archive(self, data, destination, mock_digest=False):
        code = re.search(r'python3 - "\$build_dir" <<\'PY\'\n(.*?)\nPY',
                         self.installer.read_text(), re.S).group(1)
        with mock.patch('urllib.request.urlopen', return_value=io.BytesIO(data)), \
                mock.patch.object(sys, 'argv', ['-', str(destination)]):
            if mock_digest:
                with mock.patch('hashlib.sha256') as digest:
                    digest.return_value.hexdigest.return_value = '4c90f4f7ab4ad1d1d51fe5ae1cd89e65e2adc88bf133cf30927045563dfe7bfc'
                    exec(compile(code, str(self.installer) + ':source-extraction', 'exec'), {})
            else:
                exec(compile(code, str(self.installer) + ':source-extraction', 'exec'), {})

    def test_source_extraction_skips_links_and_keeps_regular_files(self):
        data = io.BytesIO()
        with tarfile.open(fileobj=data, mode='w:gz') as archive:
            content = b'build source\n'
            source = tarfile.TarInfo('minisatip/source.cpp')
            source.size = len(content)
            archive.addfile(source, io.BytesIO(content))
            for kind in (tarfile.SYMTYPE, tarfile.LNKTYPE):
                link = tarfile.TarInfo('minisatip/link-' + kind.decode())
                link.type = kind
                link.linkname = '/outside-target'
                archive.addfile(link)
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.extract_archive(data.getvalue(), root, mock_digest=True)
            self.assertEqual((root/'minisatip/source.cpp').read_bytes(), content)
            self.assertEqual(sorted(p.name for p in (root/'minisatip').iterdir()), ['source.cpp'])

    def test_source_extraction_rejects_escaping_paths(self):
        data = io.BytesIO()
        with tarfile.open(fileobj=data, mode='w:gz') as archive:
            archive.addfile(tarfile.TarInfo('../escaped'))
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaisesRegex(SystemExit, 'Unsafe archive member'):
                self.extract_archive(data.getvalue(), Path(directory), mock_digest=True)

    @unittest.skipUnless(shutil.which('systemd-analyze'), 'systemd-analyze is needed for unit parser verification')
    def test_generated_service_environment_file_path_is_accepted_by_systemd(self):
        installer = self.installer.read_text()
        helpers = '\n'.join(line for line in installer.splitlines()
                            if line.startswith(('env_quote()', 'unit_quote()')))
        render = re.search(r'    \{\n        printf \'# Managed by tuner-stream installer.*?\n    \} > "\$unit"',
                           installer, re.S).group(0)
        script = helpers + '\nconfig=$1; prefix=$2; state=$3; unit=$4\n' + render
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name in ('normal', 'config with spaces%'):
                with self.subTest(path=name):
                    config = root / name / 'producer.env'
                    config.parent.mkdir()
                    config.write_text('RTSP_PORT=8554\n')
                    unit = root / 'tv-stream-test.service'
                    result = subprocess.run(['bash', '-c', script, 'unit-render-test',
                                             str(config), str(root), str(root), str(unit)],
                                            text=True, capture_output=True)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    checked = subprocess.run(['systemd-analyze', 'verify', '--man=no', str(unit)],
                                             text=True, capture_output=True)
                    self.assertEqual(checked.returncode, 0, checked.stderr)
                    self.assertNotIn('EnvironmentFile=', checked.stderr)

    @unittest.skipUnless(os.environ.get('TV_STREAM_TEST_ARCHIVE'), 'set TV_STREAM_TEST_ARCHIVE for retained official archive check')
    def test_retained_official_source_archive_extracts_without_links(self):
        data = Path(os.environ['TV_STREAM_TEST_ARCHIVE']).read_bytes()
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.extract_archive(data, root)
            sources = list(root.glob('catalinii-minisatip-*'))
            self.assertEqual(len(sources), 1)
            self.assertTrue((sources[0]/'CMakeLists.txt').is_file())
            self.assertFalse(any(path.is_symlink() for path in root.rglob('*')))

    def test_foreground_install_preserves_config_and_channel_data(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            config = root / 'custom settings' / 'producer.env'
            config.parent.mkdir()
            config.write_text('RTSP_PORT=9876\n')
            state = root / 'state'
            state.mkdir()
            channels = state / 'channels.json'
            channels.write_text('["existing channels"]\n')
            fake = root / 'minisatip'
            fake.write_text('#!/bin/sh\nexit 0\n')
            fake.chmod(0o755)
            args = ('--no-service', '--prefix', root / 'program files', '--state-dir', state,
                    '--config', config, '--minisatip', fake)
            first = self.invoke(*args)
            self.assertEqual(first.returncode, 0, first.stderr)
            installed = root / 'program files' / 'tv_producer.py'
            self.assertTrue(installed.is_file())
            self.assertTrue((installed.parent / 'INSTALL-PROVENANCE.json').is_file())
            second = self.invoke(*args)
            self.assertEqual(second.returncode, 0, second.stderr)
            self.assertEqual(config.read_text(), 'RTSP_PORT=9876\n')
            self.assertEqual(channels.read_text(), '["existing channels"]\n')
            self.assertIn('Foreground', second.stdout)

    def test_supplied_binary_is_installed_outside_private_input_directory(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            private = root / 'private setup home'
            private.mkdir(mode=0o700)
            supplied = private / 'minisatip'
            supplied.write_text('#!/bin/sh\nprintf supplied-binary\n')
            supplied.chmod(0o700)
            prefix = root / 'installed'
            config = root / 'config' / 'producer.env'
            result = self.invoke('--no-service', '--prefix', prefix,
                                 '--state-dir', root / 'state', '--config', config,
                                 '--minisatip', supplied)
            self.assertEqual(result.returncode, 0, result.stderr)
            installed = prefix / 'bin' / 'minisatip'
            self.assertTrue(installed.is_file(), 'external binary was not copied into managed prefix')
            self.assertEqual(installed.read_bytes(), supplied.read_bytes())
            self.assertEqual(installed.stat().st_mode & 0o777, 0o755)
            self.assertIn(f'MINISATIP="{installed}"', config.read_text())
            self.assertNotIn(str(private), config.read_text())
            record = json.loads((prefix / 'INSTALL-PROVENANCE.json').read_text())
            self.assertEqual(record['minisatip'], str(installed))
            installed.chmod(0o700)
            result = self.invoke('--no-service', '--prefix', prefix,
                                 '--state-dir', root / 'state', '--config', config,
                                 '--minisatip', installed)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(installed.stat().st_mode & 0o777, 0o755)

    def test_replacing_supplied_binary_retains_predecessor(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            prefix = root / 'installed'
            config = root / 'config' / 'producer.env'
            supplied = root / 'minisatip'
            original = '#!/bin/sh\nprintf first\n'
            supplied.write_text(original)
            supplied.chmod(0o755)
            args = ('--no-service', '--prefix', prefix, '--state-dir', root / 'state',
                    '--config', config, '--minisatip', supplied)
            self.assertEqual(self.invoke(*args).returncode, 0)
            supplied.write_text('#!/bin/sh\nprintf updated\n')
            result = self.invoke(*args)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual((prefix / 'bin' / 'minisatip').read_bytes(), supplied.read_bytes())
            backups = list((prefix / 'bin').glob('minisatip.before-*'))
            self.assertEqual(len(backups), 1)
            self.assertEqual(backups[0].read_text(), original)
            record = json.loads((prefix / 'INSTALL-PROVENANCE.json').read_text())
            self.assertEqual(record['previousMinisatipSha256'], hashlib.sha256(original.encode()).hexdigest())
            self.assertEqual(len(list(prefix.glob('INSTALL-PROVENANCE.before-*.json'))), 1)

    def test_unknown_package_manager_fails_before_changes(self):
        result = self.invoke('--dry-run', '--package-manager', 'invented')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Unsupported package manager', result.stderr)

    def test_missing_binary_fails_before_installing_files(self):
        with tempfile.TemporaryDirectory() as directory:
            prefix = Path(directory) / 'install'
            result = self.invoke('--no-service', '--prefix', prefix,
                                 '--minisatip', Path(directory) / 'missing')
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(prefix.exists())
            self.assertIn('minisatip', result.stderr.lower())

    def test_refuses_unmanaged_program_replacement(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            program = root / 'tv_producer.py'
            program.write_text('unrelated data')
            fake = root / 'minisatip'
            fake.write_text('#!/bin/sh\nexit 0\n')
            fake.chmod(0o755)
            result = self.invoke('--no-service', '--prefix', root,
                                 '--minisatip', fake)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(program.read_text(), 'unrelated data')
            self.assertIn('unmanaged', result.stderr.lower())


if __name__ == '__main__':
    unittest.main()
