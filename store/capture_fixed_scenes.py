"""Capture paused store scenes: UDID DEVICE_PREFIX OUTPUT_DIR."""
import argparse
import re
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import time
import uuid
from PIL import Image, ImageChops, ImageStat

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('device'); parser.add_argument('prefix'); parser.add_argument('output')
parser.add_argument('display', nargs='?')
parser.add_argument('--scenes', nargs='+'); parser.add_argument('--languages', nargs='+')
args = parser.parse_args()
device, prefix, output, display = args.device, args.prefix, args.output, args.display
output = Path(output)
output.mkdir(parents=True, exist_ok=True)
here = Path(__file__).resolve().parent
plan = json.loads((here / 'creative-plan.json').read_text())
manifest = output / f'{prefix}-manifest.json'
records = json.loads(manifest.read_text()) if manifest.exists() else []
info = subprocess.check_output(['xcrun', 'simctl', 'io', device, 'enumerate'], text=True)
match = re.search(r'Screen ID: ' + re.escape(display or '1') + r'\b.*?Dot Pitch: (\d+(?:\.\d+)?)', info, re.S)
if not match: raise RuntimeError('Cannot determine active display DPI')
dpi = float(match.group(1))
# Same physical cell size as the 460-DPI, 3x phone at the fixed 360-point reference.
cell_pixels = dpi * (360 * .95 / 64) / (460 / 3)


def run(*args, **kwargs):
    kwargs.setdefault('timeout', 120)
    subprocess.run(args, check=True, **kwargs)

def capture_settled(path):
    """Wait for frozen rendering and sheet presentation to settle under load."""
    previous = None
    stable = 0
    deadline = time.monotonic() + 60
    time.sleep(2)
    while time.monotonic() < deadline:
        run('xcrun', 'simctl', 'io', device, 'screenshot',
            *(['--display=' + display] if display else []), str(path))
        with Image.open(path) as source:
            current = source.convert('RGB').resize((256,256))
        # Reject blank/white launch frames and bright SpringBoard captures.
        valid = sum(ImageStat.Stat(current).mean) / 3 < 85
        if valid and previous is not None:
            delta = sum(ImageStat.Stat(ImageChops.difference(current, previous)).mean) / 3
            stable = stable + 1 if delta < .15 else 0
            if stable >= 2: return
        else:
            stable = 0
        previous = current
        time.sleep(2)
    raise RuntimeError(f'Capture did not settle: {path}')

# Modal sheets can expose the system status bar, notably on Duo. Freeze it too.
run('xcrun', 'simctl', 'status_bar', device, 'override', '--time', '9:41',
    '--batteryState', 'charged', '--batteryLevel', '100', '--wifiMode', 'active',
    '--wifiBars', '3')

for language in args.languages or plan['languages']:
    for scene in plan['scenes']:
        if args.scenes and scene['id'] not in args.scenes: continue
        settings = plan['capture_parameters'][scene['id']].copy()
        path = output / f'{prefix}-{language}-{scene["id"]}.png'
        # Do not inherit timed input or a previous scene.
        env = {k: v for k, v in os.environ.items()
               if not k.startswith('SIMCTL_CHILD_LONGMARCH_')
               and k != 'SIMCTL_CHILD_GOL_STORE_SCENE'}
        env['SIMCTL_CHILD_LONGMARCH_CAPTURE_CELL_PIXELS'] = str(cell_pixels)
        if 'store_scene' in settings:
            run('sh', str(here / 'capture_agent_scene.sh'), device, language,
                str(path), *([display] if display else []), env=env)
        else:
            container = subprocess.check_output(['xcrun','simctl','get_app_container',device,
                'net.lazyjazz.gameoflife','data'],text=True).strip()
            ready_path = Path(container) / 'Documents/store-capture-ready.json'
            capture_token = str(uuid.uuid4())
            env['SIMCTL_CHILD_LONGMARCH_CAPTURE_TOKEN'] = capture_token
            proof_path = None
            if 'steps_per_frame' in settings:
                container = subprocess.check_output(['xcrun','simctl','get_app_container',device,
                    'net.lazyjazz.gameoflife','data'],text=True).strip()
                proof_path = Path(container) / 'Documents/store-lightning-evidence.json'
                proof_path.unlink(missing_ok=True)
            if settings.get('panel') == 'save':
                settings['save_name'] = plan['save_display_names'][language]
            env.update({'SIMCTL_CHILD_LONGMARCH_CAPTURE_' + k.upper(): str(v)
                        for k, v in settings.items()})
            run('xcrun', 'simctl', 'launch', '--terminate-running-process',
                device, 'net.lazyjazz.gameoflife', '-AppleLanguages',
                f'({language})', env=env)
            deadline = time.monotonic() + 90
            while time.monotonic() < deadline:
                ready = json.loads(ready_path.read_text()) if ready_path.exists() else {}
                if ready.get('token') == capture_token and ready.get('ready'): break
                time.sleep(.2)
            else:
                raise RuntimeError('Native scene loading/presentation did not complete')
            (output/f'{prefix}-{language}-{scene["id"]}-ready.json').write_text(json.dumps(ready,indent=2))
            if proof_path:
                deadline = time.monotonic() + 45
                while not proof_path.exists() and time.monotonic() < deadline: time.sleep(.2)
                proof = json.loads(proof_path.read_text())
                if not proof.get('ok') or proof.get('generation') != settings['frames']*settings['steps_per_frame']:
                    raise RuntimeError('Lightning fixture did not reach the requested generation')
                (output/f'{prefix}-{language}-lightning-evidence.json').write_text(json.dumps(proof,indent=2))
        capture_settled(path)
        records = [r for r in records if not (r['language'] == language and r['scene'] == scene['id'])]
        records.append(dict(dpi=dpi, cell_pixels_at_zoom1=cell_pixels, device=prefix, udid=device, language=language,
                            scene=scene['id'], settings=settings, file=str(path),
                            sha256=hashlib.sha256(path.read_bytes()).hexdigest(),
                            qa='pending'))
        (output / f'{prefix}-manifest.json').write_text(
            json.dumps(records, ensure_ascii=False, indent=2) + '\n')
