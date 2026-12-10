"""Capture the shared frozen store scenes on the connected Mate70 debug build.
Usage: python capture_mate_scenes.py DEVICE_ID OUTPUT_DIR
Requires Pillow and hdc; original device JPEGs are retained beside PNGs.
"""
import hashlib,json,os,re,subprocess,sys,time
from pathlib import Path
from PIL import Image
serial,out=sys.argv[1:3];selected=set(sys.argv[3:]);out=Path(out);out.mkdir(parents=True,exist_ok=True)
plan=json.loads((Path(__file__).parent/'creative-plan.json').read_text())
hdc=['/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/toolchains/hdc','-t',serial]
def run(*args):
 p=subprocess.run(hdc+list(args),capture_output=True,text=True,check=True)
 if '[Fail]' in p.stdout or 'error:' in p.stdout.lower():raise RuntimeError(p.stdout)
 return p.stdout
# Physical DPI, not the accessibility-adjustable logical density.
display_info=run('shell','hidumper','-s','DisplayManagerService','-a','-a')
m=re.search(r'DPI<X, Y>:\s*([\d.]+),\s*([\d.]+)',display_info)
if not m or min(map(float,m.groups()))<=0:raise RuntimeError('Physical display DPI unavailable')
dpi=sum(map(float,m.groups()))/2
cell_pixels=dpi*(360*.95/64)/(460/3)
manifest=out/'mate70-manifest.json'
rows=json.loads(manifest.read_text()) if selected and manifest.exists() else []
for lang in plan['languages']:
 if os.environ.get('CAPTURE_LANGUAGE') and lang != os.environ['CAPTURE_LANGUAGE']:continue
 for scene in plan['scenes']:
  if selected and scene['id'] not in selected:continue
  settings=plan['capture_parameters'][scene['id']].copy()
  run('shell','aa','force-stop','net.lazyjazz.gameoflife')
  args=['shell','aa','start','-b','net.lazyjazz.gameoflife','-a','EntryAbility','--ps','captureLanguage','zh-CN' if lang=='zh-Hans' else 'en-US']
  args+=['--ps','captureCellPixels',str(cell_pixels)]
  if 'store_scene' in settings:
   args+=['--ps','storeAgentScene',settings['store_scene']]
  else:
   if settings.get('panel')=='save':settings['save_name']=plan['save_display_names'][lang]
   names={'pattern':'capturePattern','zoom':'captureZoom','panel':'capturePanel','save_name':'captureSaveName','steps_per_frame':'captureStepsPerFrame','frames':'captureFrames'}
   for key,value in settings.items():
    value={'pi orbital':'pi-orbital',"Kok's galaxy":'koks-galaxy','Gosper glider gun':'gosper-glider-gun'}.get(str(value),str(value))
    args+=['--ps',names[key],value]
  result=run(*args)
  if 'start ability successfully' not in result:raise RuntimeError(result)
  # Both paused boards and the running-looking Agent fixture are frozen.
  time.sleep(8)
  stem=f'mate70-{lang}-{scene["id"]}';jpeg=out/(stem+'.jpeg');png=out/(stem+'.png')
  run('shell','snapshot_display','-f','/data/local/tmp/gol-store-fixed.jpeg')
  run('file','recv','/data/local/tmp/gol-store-fixed.jpeg',str(jpeg))
  with Image.open(jpeg) as im:
   if im.size!=(1316,2832):raise RuntimeError(f'Unexpected Mate70 capture size: {im.size}')
   im.save(png)
  rows=[r for r in rows if not (r['language']==lang and r['scene']==scene['id'])]
  rows.append(dict(dpi=dpi,cell_pixels_at_zoom1=cell_pixels,device=serial,language=lang,scene=scene['id'],settings=settings,file=str(png),original=str(jpeg),sha256=hashlib.sha256(png.read_bytes()).hexdigest(),qa='pending'))
  (out/'mate70-manifest.json').write_text(json.dumps(rows,ensure_ascii=False,indent=2)+'\n')
  print(png,flush=True)
