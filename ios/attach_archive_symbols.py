"""Attach CMake's out-of-archive dSYM after checking every architecture UUID.

Usage: python3 ios/attach_archive_symbols.py APP.xcarchive APP.app.dSYM
"""
import argparse
import plistlib
from pathlib import Path
import shutil
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('archive', type=Path)
parser.add_argument('symbols', type=Path)
args = parser.parse_args()
apps = list((args.archive / 'Products/Applications').glob('*.app'))
if len(apps) != 1:
    raise SystemExit('Expected exactly one app in the archive')
app = apps[0]
info = plistlib.loads((app / 'Info.plist').read_bytes())


def uuids(path):
    output = subprocess.check_output(['xcrun', 'dwarfdump', '--uuid', str(path)], text=True)
    return sorted(' '.join(line.split()[:3]) for line in output.splitlines() if line.startswith('UUID:'))


expected = uuids(app / info['CFBundleExecutable'])
if not expected or uuids(args.symbols) != expected:
    raise SystemExit('dSYM UUIDs do not match the archived executable')
destination = args.archive / 'dSYMs' / (app.name + '.dSYM')
if destination.exists():
    if uuids(destination) != expected:
        raise SystemExit('Archive already contains mismatched symbols; refusing to overwrite')
else:
    destination.parent.mkdir(parents=True, exist_ok=True)
    shutil.copytree(args.symbols, destination)
if uuids(destination) != expected:
    raise SystemExit('Copied dSYM verification failed')
print('Archive symbols verified:', ', '.join(expected))
