#!/usr/bin/env python3
"""Offline regression tests: never touches a real keychain or compiler."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
IDENTITY = "a64fca41257f28874c614d3a1f8a316224cd68c0"


class SigningTests(unittest.TestCase):
    def setUp(self):
        (ROOT / ".build/signing-fix-evidence").mkdir(parents=True, exist_ok=True)
        self.temp = tempfile.TemporaryDirectory(dir=ROOT / ".build/signing-fix-evidence")
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)
        self.bin = self.base / "bin"
        self.bin.mkdir()
        self.log = self.base / "calls.jsonl"
        self.env = dict(os.environ)
        for key in list(self.env):
            if key.startswith("MINUTEFLOW_SIGNING_"):
                del self.env[key]
        self.env.update(HOME=str(self.base), PATH=str(self.bin) + ":" + os.environ["PATH"],
                        FAKE_LOG=str(self.log), FAKE_IDENTITY=IDENTITY)
        fake = '''#!/usr/bin/env python3
import json, os, pathlib, sys
name = pathlib.Path(sys.argv[0]).name
with open(os.environ["FAKE_LOG"], "a") as out:
    out.write(json.dumps([name] + sys.argv[1:]) + "\\n")
if name == "security":
    if os.environ.get("FAKE_UNAVAILABLE") != "1":
        print('  1) ' + os.environ["FAKE_IDENTITY"].upper() + ' "Offline fixture"')
elif name == "codesign":
    if "--sign" in sys.argv and os.environ.get("FAKE_SIGN_FAIL") == "1": sys.exit(1)
    if "--verify" in sys.argv and os.environ.get("FAKE_VERIFY_FAIL") == "1": sys.exit(1)
elif name in ("swiftc", "node"):
    sys.exit(91)
'''
        for name in ("security", "codesign", "swiftc", "node"):
            path = self.bin / name
            path.write_text(fake)
            path.chmod(0o755)

    def calls(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []

    def build(self):
        return subprocess.run(["bash", str(ROOT / "scripts/build-macos.sh")], env=self.env,
                              capture_output=True, text=True)

    def helper(self, *args):
        return subprocess.run(["python3", str(ROOT / "scripts/macos-signing.py"), *args],
                              env=self.env, capture_output=True, text=True)

    def test_missing_identity_stops_build_before_expensive_work(self):
        result = self.build()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("signing identity", result.stderr.lower())
        self.assertEqual(self.calls(), [])

    def configure(self):
        config = self.base / "Library/Application Support/MinuteFlow/Signing/signing.json"
        config.parent.mkdir(parents=True, exist_ok=True)
        self.keychain = self.base / "dedicated signing.keychain-db"
        self.keychain.touch()
        config.write_text(json.dumps({"identity": IDENTITY, "keychain": str(self.keychain)}))

    def test_persistent_identity_signs_and_verifies_exact_certificate(self):
        self.configure()
        bundle = self.base / "MinuteFlow.app"
        result = self.helper("sign", str(bundle))
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.calls()
        self.assertEqual(len(calls), 3, "preflight, signing and verification must all run")
        self.assertEqual(calls[0], ["security", "find-identity", "-p", "codesigning", str(self.keychain)])
        signing = next(c for c in calls if c[0] == "codesign" and "--sign" in c)
        self.assertEqual(signing[signing.index("--sign") + 1], IDENTITY)
        self.assertEqual(signing[signing.index("--keychain") + 1], str(self.keychain))
        verification = next(c for c in calls if c[0] == "codesign" and "--verify" in c)
        self.assertIn("--strict", verification)
        self.assertIn("--deep", verification)
        self.assertIn('certificate leaf = H"' + IDENTITY + '"', verification[verification.index("-R") + 1])
        self.assertTrue(verification[verification.index("-R") + 1].startswith("="), "codesign requires '=' for inline requirements; otherwise it treats the expression as a filename")
        self.assertEqual(verification[-1], str(bundle))
        self.assertNotIn("-", signing)

    def test_unavailable_identity_stops_build_before_compilation(self):
        self.env.update(MINUTEFLOW_SIGNING_IDENTITY=IDENTITY, FAKE_UNAVAILABLE="1")
        result = self.build()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unavailable", result.stderr.lower())
        self.assertEqual([c[0] for c in self.calls()], ["security"])

    def test_adhoc_and_malformed_identity_rejected_without_commands(self):
        for identity in ("-", "Developer ID: ambiguous name", "a" * 39, "--help"):
            with self.subTest(identity=identity):
                self.env["MINUTEFLOW_SIGNING_IDENTITY"] = identity
                result = self.build()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("signing identity", result.stderr.lower())
        self.assertEqual(self.calls(), [])

    def test_env_identity_without_keychain_uses_exact_hash(self):
        self.env["MINUTEFLOW_SIGNING_IDENTITY"] = IDENTITY.upper()
        result = self.helper("sign", str(self.base / "MinuteFlow.app"))
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.calls()
        self.assertEqual(calls[0], ["security", "find-identity", "-p", "codesigning"])
        self.assertNotIn("--keychain", calls[1])
        self.assertEqual(calls[1][calls[1].index("--sign") + 1], IDENTITY)

    def test_config_is_data_only_and_rejects_extra_or_malformed_fields(self):
        config = self.base / "public config.json"
        self.env["MINUTEFLOW_SIGNING_CONFIG"] = str(config)
        for content in ('source ./credentials', '{"identity": 123}',
                        json.dumps({"identity": IDENTITY, "password": "not-accepted"}),
                        json.dumps({"identity": IDENTITY, "keychain": "--help"})):
            with self.subTest(content=content):
                config.write_text(content)
                result = self.helper("preflight")
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn("not-accepted", result.stderr)
        self.assertEqual(self.calls(), [])

    def test_build_wires_preflight_and_verified_sign_before_packaging(self):
        script = (ROOT / "scripts/build-macos.sh").read_text()
        self.assertLess(script.index("macos-signing.py preflight"), script.index("node scripts/check-version"))
        self.assertLess(script.index('macos-signing.py sign "$bundle"'), script.index("ditto -c"))
        self.assertNotIn("--sign -", script)
        self.assertIn("for arch in arm64 x86_64", script)
        self.assertIn("lipo -create", script)

    def test_failed_signing_or_wrong_certificate_never_falls_back(self):
        self.configure()
        for flag in ("FAKE_SIGN_FAIL", "FAKE_VERIFY_FAIL"):
            with self.subTest(flag=flag):
                if self.log.exists(): self.log.unlink()
                self.env[flag] = "1"
                result = self.helper("sign", str(self.base / "MinuteFlow.app"))
                del self.env[flag]
                self.assertNotEqual(result.returncode, 0)
                signing = [c for c in self.calls() if "--sign" in c]
                self.assertEqual(len(signing), 1)
                self.assertNotIn("-", signing[0])


if __name__ == "__main__":
    unittest.main()
