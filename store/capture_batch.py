"""Batch frozen store scenes, compose posters and build a review gallery.
Run with the release venv Python (Pillow + NumPy). See --help for filters.
"""
import argparse
import concurrent.futures
import json
from pathlib import Path
import subprocess
import sys
from PIL import Image, ImageStat

ROOT=Path(__file__).resolve().parent.parent
HERE=ROOT/'store'
p=argparse.ArgumentParser(description=__doc__)
p.add_argument('--devices',nargs='+')
p.add_argument('--scenes',nargs='+')
p.add_argument('--languages',nargs='+',choices=['zh-Hans','en'])
p.add_argument('--output',type=Path,default=ROOT/'out/release-1.0.3/batch')
p.add_argument('--app',type=Path,default=ROOT/'out/ios-orientation-sim/Release-iphonesimulator/GameOfLife.app')
p.add_argument('--jobs',type=int,default=2)
p.add_argument('--retries',type=int,default=1)
p.add_argument('--compose-only',action='store_true',help='Refresh cached posters and gallery without launching apps')
a=p.parse_args();a.output=a.output.resolve()
config=json.loads((HERE/'capture-devices.json').read_text())
plan=json.loads((HERE/'creative-plan.json').read_text())
names=a.devices or [n for n in config if not n.startswith('iphone-duo-')]
if any(n not in config for n in names):p.error('Unknown device profile')
if a.scenes and any(s not in {x['id'] for x in plan['scenes']} for s in a.scenes):p.error('Unknown scene')
raw=a.output/'raw';logs=a.output/'logs';posters=a.output/'screenshots'
for d in [raw,logs,posters]:d.mkdir(parents=True,exist_ok=True)
def run(cmd,log):subprocess.run([str(c) for c in cmd],cwd=ROOT,stdout=log,stderr=subprocess.STDOUT,check=True)
listing=json.loads(subprocess.check_output(['xcrun','simctl','list','devices','available','--json']))
available=[d for group in listing['devices'].values() for d in group]
def capture(name):
 spec=config[name]
 with (logs/(name+'.log')).open('w') as log:
  if spec['platform']=='ios':
   candidates=[d for d in available if d['name']==spec['name']]
   if len(candidates)!=1:raise RuntimeError(f'{name}: simulator name missing or ambiguous')
   device=candidates[0];udid=device['udid']
   # The two Duo profiles share a simulator; the outer capture may have booted
   # it since the initial inventory. Read its current state before booting.
   current=json.loads(subprocess.check_output(['xcrun','simctl','list','devices','available','--json']))
   state=next(d['state'] for group in current['devices'].values() for d in group if d['udid']==udid)
   if state!='Booted':run(['xcrun','simctl','boot',udid],log)
   run(['xcrun','simctl','bootstatus',udid,'-b'],log)
   run(['xcrun','simctl','install',udid,a.app],log)
   cmd=[sys.executable,HERE/'capture_fixed_scenes.py',udid,name,raw]
   if 'display' in spec:cmd.append(spec['display'])
   if a.scenes:cmd+=['--scenes',*a.scenes]
   if a.languages:cmd+=['--languages',*a.languages]
  else:
   cmd=[sys.executable,HERE/'capture_mate_scenes.py',spec['serial'],raw,*(a.scenes or [])]
  for attempt in range(a.retries+1):
   try:
    run(cmd,log)
    for lang in a.languages or plan['languages']:
     for scene in a.scenes or [s['id'] for s in plan['scenes']]:
      image=raw/f'{name}-{lang}-{scene}.png'
      with Image.open(image) as im:
       if max(ImageStat.Stat(im.convert('RGB')).stddev)<2:raise RuntimeError(f'Blank capture: {image}')
    print(name+': captured',flush=True);return
   except Exception:
    if attempt==a.retries:raise
    print(name+': retrying failed capture',flush=True)
errors={}
# Independent simulators can run concurrently; both Duo profiles share one device.
independent=[] if a.compose_only else [n for n in names if not n.startswith('iphone-duo-')]
with concurrent.futures.ThreadPoolExecutor(max_workers=max(1,a.jobs)) as pool:
 futures={pool.submit(capture,n):n for n in independent}
 for f in concurrent.futures.as_completed(futures):
  try:f.result()
  except Exception as e:errors[futures[f]]=str(e)
for n in names:
 if n.startswith('iphone-duo-') and not a.compose_only:
  try:capture(n)
  except Exception as e:errors[n]=str(e)
# Compose only complete device sets; a partial rerun retains other existing scenes.
complete=[n for n in names if all((raw/f'{n}-{l}-{s["id"]}.png').exists() for l in plan['languages'] for s in plan['scenes']) and n not in errors]
if complete:
 with (logs/'compose.log').open('w') as log:
  run([sys.executable,HERE/'compose_screenshots.py',raw,posters,*complete,'--plan',HERE/'creative-plan.json'],log)
parts=['<!doctype html><meta charset="utf-8"><title>固定场景截图预览</title><style>body{background:#18212b;color:#eef3fa;font:16px system-ui;margin:32px}.gallery{display:grid;grid-template-columns:repeat(6,minmax(0,1fr));gap:12px}img{width:100%}a{color:#bde0ff}</style><h1>固定场景截图预览</h1><p>由固定场景脚本生成；视觉复核与上传状态请查看本批次检查记录。</p>']
for n in config:
 for lang in plan['languages']:
  files=sorted((posters/n/lang).glob('*.png'))
  if not files:continue
  parts.append(f'<h2>{n} · {lang}</h2><div class="gallery">')
  for image in files:
   rel=image.relative_to(a.output).as_posix();parts.append(f'<a href="{rel}"><img src="{rel}">{image.stem}</a>')
  parts.append('</div>')
parts[0]=parts[0].replace('repeat(6,',f'repeat({len(plan["scenes"])},')
(a.output/'preview.html').write_text('\n'.join(parts))
(a.output/'batch-result.json').write_text(json.dumps(dict(devices=names,composed=complete,errors=errors,visual_qa='pending'),ensure_ascii=False,indent=2))
print('Preview:',a.output/'preview.html')
if errors:print(json.dumps(errors,ensure_ascii=False));sys.exit(1)
