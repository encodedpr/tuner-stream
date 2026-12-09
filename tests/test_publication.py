"""Bounded source-publication checks; diagnostics never include matched values."""
import json
from pathlib import Path
import re
import subprocess
import tempfile
import unittest
from urllib.parse import urlsplit


ROOT = Path(__file__).resolve().parents[1]
PUBLIC_FILES = {
    ".gitignore", ".gitattributes", ".dockerignore", ".github/workflows/ci.yml",
    "README.md", "UPSTREAM.md", "LICENSE", "Dockerfile", "compose.yaml",
    "dependencies.json", "Setup-WindowsTV.ps1", "producer/README.md",
    "producer/install.sh", "producer/tv_producer.py",
    "producer/tests/test_install.py", "producer/tests/test_tv_producer.py",
    "tests/Test-WindowsSetup.ps1", "tests/test_docker.py", "tests/test_publication.py",
}
PATTERNS = {
    "personal absolute path": re.compile(r"(?i)(?:[A-Z]:[\\/]Users[\\/][^\s\\/]+|/(?:home|Users)/[a-z0-9_.-]+)"),
    "workstation identifier": re.compile(r"(?i)\b(?:PIONEER\d+|DESKTOP-[A-Z0-9]{5,}|LAPTOP-[A-Z0-9]{5,})\b"),
    "personal dynamic-DNS endpoint": re.compile(r"(?i)\b[a-z0-9.-]+\.mywire\.org\b"),
    "private key material": re.compile(r"-----BEGIN (?:[A-Z ]+ )?PRIVATE KEY-----"),
    "embedded SSH public key": re.compile(r"\bssh-(?:ed25519|rsa)\s+[A-Za-z0-9+/]{64,}={0,2}(?:\s|$)"),
    "credential token": re.compile(r"\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{30,}|AKIA[A-Z0-9]{16})\b"),
    "literal credential assignment": re.compile(r'''(?i)\b(?:password|passwd|api[_-]?key|access[_-]?token|client[_-]?secret)\s*[:=]\s*['"](?!<|example-|synthetic-)[^'"\r\n]{8,}['"]'''),
}


def public_path(name):
    return name in PUBLIC_FILES or bool(re.fullmatch(r"producer/tests/fixtures/[^/]+\.(?:conf|json|m3u)", name))


def dependency_errors(data):
    errors = []
    if not isinstance(data, dict) or not data:
        return ["dependencies.json: dependency manifest must contain component records"]
    for component in data.values():
        if not isinstance(component, dict):
            errors.append("dependencies.json: invalid dependency record")
            continue
        try:
            parsed = urlsplit(component.get("Url", ""))
            valid_url = parsed.scheme == "https" and parsed.hostname and not parsed.username and not parsed.password and not parsed.fragment
        except (ValueError, TypeError):
            valid_url = False
        if not valid_url or not re.fullmatch(r"[a-fA-F0-9]{64}", str(component.get("Sha256", ""))):
            errors.append("dependencies.json: dependency requires HTTPS and a pinned SHA-256")
        filename = component.get("FileName", "")
        if not isinstance(filename, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.+-]*", filename):
            errors.append("dependencies.json: unsafe dependency filename")
    return errors


def audit_tree(root, *, require_files=False, tracked_paths=None):
    root = Path(root)
    errors = []
    if tracked_paths is None and (root / ".git").exists():
        result = subprocess.run(["git", "-C", str(root), "ls-files", "-z"], capture_output=True)
        if result.returncode:
            errors.append("Unable to inspect tracked publication paths")
        else:
            tracked_paths = result.stdout.decode("utf-8", errors="replace").split("\0")
    for name in tracked_paths or []:
        if name and not public_path(name):
            safe_name = PATTERNS["credential token"].sub("<redacted>", name)
            errors.append("Unapproved publication path: " + safe_name)
    names = set(PUBLIC_FILES)
    names.update(path.relative_to(root).as_posix() for path in root.glob("producer/tests/fixtures/*") if path.is_file())
    for name in sorted(names):
        if not public_path(name):
            continue
        path = root / name
        if not path.exists():
            if require_files and name != "LICENSE":
                errors.append(name + ": required public source file is missing")
            continue
        if path.is_symlink() or not path.is_file() or path.stat().st_size > 2 * 1024 * 1024:
            errors.append(name + ": expected a small regular source file")
            continue
        try:
            text = path.read_text(encoding="utf-8-sig")
        except (OSError, UnicodeError):
            errors.append(name + ": source is unreadable or not UTF-8 text")
            continue
        if "\0" in text:
            errors.append(name + ": binary payload is not public source")
            continue
        # shortcut: heuristic signatures can miss new credential formats; extend
        # the patterns when a new format is introduced and review before release.
        for category, pattern in PATTERNS.items():
            if pattern.search(text):
                errors.append(name + ": " + category)
        if name == "dependencies.json":
            try:
                errors.extend(dependency_errors(json.loads(text)))
            except (ValueError, TypeError):
                errors.append(name + ": invalid dependency JSON")
    return errors


class PublicationAuditTests(unittest.TestCase):
    def fixture(self, content, name="README.md", tracked_paths=None):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            target = root / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(content, encoding="utf-8")
            return audit_tree(root, tracked_paths=tracked_paths)

    def test_detects_personal_paths_without_echoing_values(self):
        value = "C:" + "\\Users\\" + "private-person" + "\\project"
        errors = self.fixture("Configuration: " + value)
        self.assertTrue(errors)
        self.assertFalse(any(value in error for error in errors))

    def test_detects_private_key_material_without_echoing_it(self):
        header = "-----" + "BEGIN OPENSSH PRIVATE KEY" + "-----"
        errors = self.fixture(header + "\nnot-a-real-key\n")
        self.assertTrue(any("private key" in error for error in errors))
        self.assertFalse(any(header in error for error in errors))

    def test_detects_token_without_echoing_value(self):
        token = "ghp_" + "x" * 36
        errors = self.fixture("credential: " + token)
        self.assertTrue(any("token" in error for error in errors))
        self.assertFalse(any(token in error for error in errors))

    def test_known_hashes_and_synthetic_public_keys_are_allowed(self):
        content = "sha256: " + "a1" * 32 + "\nssh-ed25519 AAAATEST synthetic-key\n"
        self.assertEqual(self.fixture(content), [])

    def test_local_runtime_and_unlisted_files_cannot_be_tracked(self):
        errors = self.fixture("public docs", tracked_paths=["README.md", "private/id_ed25519", "PLAN.md"])
        self.assertTrue(any("private/id_ed25519" in error for error in errors))
        self.assertTrue(any("PLAN.md" in error for error in errors))

    def test_dependency_sources_require_https_and_pinned_hash(self):
        data = {"Example": {"Url": "http://example.test/tool.zip", "Sha256": "bad", "FileName": "tool.zip"}}
        errors = self.fixture(json.dumps(data), "dependencies.json")
        self.assertTrue(any("dependency" in error for error in errors))

    def test_dependency_filename_cannot_escape_download_directory(self):
        data = {"Example": {"Url": "https://example.test/tool.zip", "Sha256": "a1" * 32, "FileName": "../tool.zip"}}
        errors = self.fixture(json.dumps(data), "dependencies.json")
        self.assertTrue(any("filename" in error for error in errors))

    def test_dependency_filename_cannot_be_drive_qualified(self):
        data = {"Example": {"Url": "https://example.test/tool.zip", "Sha256": "a1" * 32, "FileName": "C:tool.zip"}}
        errors = self.fixture(json.dumps(data), "dependencies.json")
        self.assertTrue(any("filename" in error for error in errors))

    def test_binary_payload_is_not_public_source(self):
        self.assertTrue(self.fixture("text\0binary"))

    def test_repository_public_source_passes(self):
        self.assertEqual(audit_tree(ROOT, require_files=True), [])

    def test_windows_workflow_uses_explicit_supported_shells(self):
        workflow = (ROOT / '.github/workflows/ci.yml').read_text(encoding='utf-8')
        shells = set(re.findall(r'(?m)^\s+shell:\s+(powershell|pwsh)\s*$', workflow))
        self.assertEqual(shells, {'powershell', 'pwsh'})
        self.assertNotRegex(workflow, r'shell:\s*\$\{\{')


if __name__ == "__main__":
    unittest.main()
