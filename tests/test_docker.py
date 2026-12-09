"""Static deployment contracts; these do not establish a successful image build."""
from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[1]


class DockerContractTests(unittest.TestCase):
    def test_build_pins_and_verifies_minisatip_source(self):
        dockerfile = (ROOT / "Dockerfile").read_text()
        commit = "473810204decb19b328daa1f5e93dfdef9b7f3d4"
        digest = "4c90f4f7ab4ad1d1d51fe5ae1cd89e65e2adc88bf133cf30927045563dfe7bfc"
        self.assertIn(commit, dockerfile)
        self.assertIn(digest, dockerfile)
        self.assertIn("sha256sum -c", dockerfile)
        self.assertIn("AS builder", dockerfile)
        self.assertIn("COPY --from=builder", dockerfile)
        self.assertIn("-DNETCVCLIENT=OFF", dockerfile)
        self.assertIn("-DCXX23=OFF", dockerfile)
        self.assertIn("-DVERSION_STRING=", dockerfile)
        self.assertNotIn(":latest", dockerfile)

    def test_runtime_is_nonroot_and_producer_foreground(self):
        dockerfile = (ROOT / "Dockerfile").read_text()
        self.assertRegex(dockerfile, r"(?m)^USER 10001:10001$")
        self.assertIn('ENTRYPOINT ["python3", "/opt/tv-stream/tv_producer.py"]', dockerfile)
        self.assertRegex(dockerfile, r'CMD \["run",')
        self.assertIn('"--bind", "0.0.0.0"', dockerfile)
        self.assertIn('"--cache-dir", "/var/lib/tv-stream"', dockerfile)
        self.assertIn("dvb-tools dtv-scan-tables", dockerfile)
        self.assertNotRegex(dockerfile, r"apt-get[^\n]*(?:xfce|kaffeine|xorg|vlc)")

    def test_compose_limits_access_to_dvb_devices_and_local_rtsp(self):
        compose = (ROOT / "compose.yaml").read_text()
        self.assertIn('"/dev/dvb:/dev/dvb"', compose)
        self.assertIn("group_add:", compose)
        self.assertIn("${VIDEO_GID:?", compose)
        self.assertIn('"127.0.0.1:8554:8554/tcp"', compose)
        self.assertNotRegex(compose, r"(?m)^\s*privileged:\s*true")
        self.assertNotIn("network_mode: host", compose)
        self.assertNotIn("/var/run/docker.sock", compose)
        self.assertIn("no-new-privileges:true", compose)
        self.assertIn("cap_drop:", compose)
        self.assertIn("read_only: true", compose)
        self.assertIn("tv-stream-state:/var/lib/tv-stream", compose)
        self.assertIn("tmpfs:", compose)
        self.assertNotIn("8080:", compose)


if __name__ == "__main__":
    unittest.main()
