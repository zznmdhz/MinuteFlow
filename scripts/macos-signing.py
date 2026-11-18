#!/usr/bin/env python3
"""Fail-closed macOS release signing; config contains public metadata only."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys


def main():
    config_path = Path(os.environ.get(
        "MINUTEFLOW_SIGNING_CONFIG",
        str(Path.home() / "Library/Application Support/MinuteFlow/Signing/signing.json"),
    ))
    config = {}
    if config_path.is_file():
        try:
            config = json.loads(config_path.read_text())
        except (OSError, ValueError):
            raise ValueError("Cannot read signing configuration") from None
        if not isinstance(config, dict) or set(config) - {"identity", "keychain"}:
            raise ValueError("Signing configuration accepts only identity and keychain")
    elif "MINUTEFLOW_SIGNING_CONFIG" in os.environ:
        raise ValueError("Explicit signing configuration does not exist")
    identity = os.environ.get("MINUTEFLOW_SIGNING_IDENTITY", config.get("identity", ""))
    keychain = os.environ.get("MINUTEFLOW_SIGNING_KEYCHAIN", config.get("keychain", ""))
    if not isinstance(identity, str) or not re.fullmatch(r"[0-9a-fA-F]{40}", identity):
        raise ValueError("A non-ad-hoc signing identity (40-character certificate SHA1) is required")
    if not isinstance(keychain, str) or (keychain and not Path(keychain).is_absolute()):
        raise ValueError("Signing keychain path must be absolute")
    if sys.argv[1:] != ["preflight"] and not (len(sys.argv) == 3 and sys.argv[1] == "sign"):
        raise ValueError("Usage: macos-signing.py preflight | sign APP_PATH")
    identity = identity.lower()
    # Enumerate certificate/private-key pairs, not only trust-validated identities:
    # a dedicated local certificate must not require changing global trust.
    command = ["security", "find-identity", "-p", "codesigning"]
    if keychain:
        command.append(keychain)
    available = subprocess.run(command, capture_output=True, text=True)
    identities = re.findall(r'^\s*\d+\)\s+([0-9a-fA-F]{40})\s', available.stdout, re.MULTILINE)
    if available.returncode or identity not in [value.lower() for value in identities]:
        raise ValueError("Configured signing identity is unavailable; no build was started")
    if sys.argv[1] == "preflight":
        return
    bundle = str(Path(sys.argv[2]).resolve())
    root = Path(__file__).resolve().parents[1]
    command = ["codesign", "--force", "--sign", identity]
    if keychain:
        command.extend(["--keychain", keychain])
    command.extend(["--entitlements", str(root / "MinuteFlow/Supporting/MinuteFlow.entitlements"), bundle])
    signed = subprocess.run(command, capture_output=True)
    if signed.returncode:
        raise ValueError("Certificate signing failed; no ad-hoc fallback is permitted")
    # A certificate requirement cannot be satisfied by an ad-hoc signature.
    requirement = f'=identifier "com.minuteflow.app" and certificate leaf = H"{identity}"'
    verified = subprocess.run(["codesign", "--verify", "--deep", "--strict", "-R", requirement, bundle],
                              capture_output=True)
    if verified.returncode:
        raise ValueError("Signed bundle failed expected certificate/identifier verification")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError) as error:
        print(f"macOS signing: {error}", file=sys.stderr)
        sys.exit(1)
