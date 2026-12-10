#!/usr/bin/env python3
"""Build a local HAP with Huawei's documented unpublished-app privacy setup.

Restores release configuration even when the build fails. Never use this HAP
for store submission. Do not run concurrently with another HarmonyOS build.
"""
import json
import os
from pathlib import Path
import shutil
import subprocess

ROOT = Path(__file__).resolve().parent
PROFILE = ROOT / "build-profile.json5"
MODULE = ROOT / "entry/src/main/module.json5"
POLICY = "https://agreement-drcn.hispace.dbankcloud.cn/index.html?lang=zh&agreementId=2060870700201172672"

def main():
    originals = {p: p.read_bytes() for p in (PROFILE, MODULE)}
    try:
        profile = json.loads(originals[PROFILE])
        product = next(p for p in profile["app"]["products"] if p["name"] == "default")
        product["signingConfig"] = "debug-new-account"
        module = json.loads(originals[MODULE])
        metadata = module["module"].setdefault("metadata", [])
        metadata[:] = [m for m in metadata if not m["name"].startswith("appgallery_privacy_")]
        metadata.extend([
            {"name": "appgallery_privacy_hosted", "value": "1"},
            {"name": "appgallery_privacy_link_privacy_statement", "value": POLICY},
        ])
        PROFILE.write_text(json.dumps(profile, indent=2) + "\n")
        MODULE.write_text(json.dumps(module, indent=2) + "\n")
        subprocess.run(["sh", str(ROOT / "build_hap.sh")], check=True,
                       env={**os.environ, "BUILD_MODE": "debug", "TASK": "assembleHap"})
        destination = ROOT.parent / "out/harmony-device/entry-debug-signed.hap"
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(ROOT / "entry/build/default/outputs/default/entry-default-signed.hap", destination)
        print("Local device HAP:", destination)
    finally:
        for path, data in originals.items():
            path.write_bytes(data)

if __name__ == "__main__":
    main()
