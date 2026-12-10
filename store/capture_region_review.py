"""Capture review-only mainland restriction UI; never upload to store screenshots.

Uses simulator-only failed-connectivity/CHN input and production decision/UI code.
No geolocation or model request is made by this fixture.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import time
from PIL import Image, ImageChops, ImageStat

p = argparse.ArgumentParser(description=__doc__)
p.add_argument('--build', default='67')
p.add_argument('device')
p.add_argument('output', type=Path)
a = p.parse_args()
a.output.mkdir(parents=True, exist_ok=True)
bundle = 'net.lazyjazz.gameoflife'

def run(*args, **kwargs):
    return subprocess.run(args, check=True, timeout=120, **kwargs)

container = Path(subprocess.check_output(
    ['xcrun', 'simctl', 'get_app_container', a.device, bundle, 'data'], text=True).strip())
proof = container / 'Documents/RegionReviewScene.json'
for lang in ['zh-Hans', 'en']:
    proof.unlink(missing_ok=True)
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(('SIMCTL_CHILD_LONGMARCH_', 'SIMCTL_CHILD_GOL_'))}
    env['SIMCTL_CHILD_GOL_REGION_REVIEW_SCENE'] = 'mainland'
    run('xcrun', 'simctl', 'launch', '--terminate-running-process', a.device,
        bundle, '-AppleLanguages', f'({lang})', env=env)
    deadline = time.monotonic() + 90
    while not proof.exists() and time.monotonic() < deadline:
        time.sleep(.2)
    evidence = json.loads(proof.read_text())
    assert evidence['decision'] == 'mainland' and evidence['fixture']
    output = a.output / f'ios{a.build}-mainland-unavailable-{lang}.png'
    previous, stable = None, 0
    deadline = time.monotonic() + 60
    while time.monotonic() < deadline:
        run('xcrun', 'simctl', 'io', a.device, 'screenshot', str(output))
        with Image.open(output) as source:
            current = source.convert('RGB').resize((256, 256))
        if previous is not None and sum(ImageStat.Stat(current).mean)/3 < 85:
            delta = sum(ImageStat.Stat(ImageChops.difference(current, previous)).mean)/3
            stable = stable + 1 if delta < .15 else 0
            if stable >= 2:
                break
        previous = current
        time.sleep(2)
    else:
        raise RuntimeError('Review scene did not stabilize')
    evidence.update(language=lang, device=a.device,
                    sha256=hashlib.sha256(output.read_bytes()).hexdigest())
    output.with_suffix('.json').write_text(json.dumps(evidence, indent=2))
    print(output, flush=True)
