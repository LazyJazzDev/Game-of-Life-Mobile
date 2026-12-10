"""Render exact OTCA cell data as search artwork; no live simulation or AI requests."""
from pathlib import Path
import argparse,json,re,hashlib,random
import numpy as np
from PIL import Image,ImageDraw,ImageFont,ImageFilter
p=argparse.ArgumentParser();p.add_argument('--output',default='out/release-1.0.3/search-otca');a=p.parse_args();out=Path(a.output);out.mkdir(parents=True,exist_ok=True)
# An up-right glider in the lower-left 3x3 of a 4x4 macro grid.
active={(0,2),(1,1),(2,1),(2,2),(2,3)}
size=2048*3+2058; board=np.zeros((size,size),dtype=np.uint8)
sources={}
for state in ('on','off'):
 path=Path(f'mobile/AgentTemplates/otca_b3s23_{state}.rle');sources[state]={'path':str(path),'sha256':hashlib.sha256(path.read_bytes()).hexdigest()}
 lines=path.read_text().splitlines();body=''.join(l for l in lines if not l.startswith('#') and not re.match(r'\s*x\s*=',l));x=y=0;pts=[]
 for n,c in re.findall(r'(\d*)([bo$!])',body):
  n=int(n or 1)
  if c=='o':pts.extend((x+i,y) for i in range(n));x+=n
  elif c=='b':x+=n
  elif c=='$':y+=n;x=0
  elif c=='!':break
 xy=np.array(pts)
 for gy in range(4):
  for gx in range(4):
   if ((gx,gy) in active)==(state=='on'):board[xy[:,1]+gy*2048,xy[:,0]+gx*2048]=255
# Area sampling retains real circuitry; tonal mapping makes dense live macro cells legible.
mask=Image.fromarray(board).resize((930,930),Image.Resampling.BOX)
v=np.asarray(mask,dtype=np.float32)/255; v=np.clip(v**.30*2.0,0,1); mask=Image.fromarray((v*255).astype('uint8'))
W,H=3840,2560;y,x=np.mgrid[:H,:W];g=np.exp(-((x/W-.58)**2/.3+(y/H-.5)**2/.35));base=Image.fromarray(np.stack([7+g*7,11+g*8,16+g*10],axis=2).astype('uint8')).convert('RGBA')
# Deterministic scattered authentic Life configurations, kept clear of copy and the OTCA.
rng=random.Random(20261125)
lib=json.loads(Path('game/patterns/library.json').read_text())['patterns']
back=Image.new('RGBA',base.size);draw=ImageDraw.Draw(back);background_patterns=[]
names=['glider','pulsar',"Kok's galaxy",'Gosper glider gun','copperhead']
anchors=[(450,500),(1220,620),(1790,790),(3200,650),(3450,1200),(600,1380),(700,1800),(1400,1900),(2300,1950),(3100,1930),(1940,1710),(1980,1250)]
for cx,cy in anchors:
 name=rng.choice(names);q=next(z for z in lib if z['name']==name);pitch=rng.randint(5,8);xx=yy=0;points=[]
 for n,c in re.findall(r'(\d*)([bo$!])',q['rle']):
  n=int(n or 1)
  if c=='o':points.extend((xx+i,yy) for i in range(n));xx+=n
  elif c=='b':xx+=n
  elif c=='$':yy+=n;xx=0
 for xx,yy in points:
  px=cx+(xx-q['width']/2)*pitch;py=cy+(yy-q['height']/2)*pitch
  if 870<px<1950 and 900<py<1730:continue
  if 2028<px<2990 and 798<py<1770:continue
  draw.rounded_rectangle((px,py,px+pitch*.75,py+pitch*.75),radius=pitch*.12,fill=(137,164,185,65))
 background_patterns.append({'name':name,'center':[cx,cy],'pitch':pitch})
base.alpha_composite(back)
font='/System/Library/Fonts/Hiragino Sans GB.ttc'
for lang,lines,sub,providers in [('zh-Hans',['与 AI 一起，','探索更多可能。'],['广阔画布，流畅推演','用自然语言构建与验证图案'],'现支持接入 AI 服务'),('en',['Think bigger.','Explore with AI.'],['Vast canvas. Smooth evolution.','Build and verify with natural language.'],'Now supports AI services')]:
 im=base.copy();layer=Image.new('RGBA',im.size);tile=Image.new('RGBA',mask.size,(230,243,249,255));tile.putalpha(mask);layer.alpha_composite(tile,(2044,814));glow=layer.filter(ImageFilter.GaussianBlur(7));glow.putalpha(glow.getchannel('A').point(lambda z:round(z*.2)));im.alpha_composite(glow);im.alpha_composite(layer)
 d=ImageDraw.Draw(im)
 for i,line in enumerate(lines):d.text((910,935+i*200),line,font=ImageFont.truetype(font,128 if lang=='zh-Hans' else 108,index=1),fill='#EFF3F6')
 for i,line in enumerate(sub):d.text((916,1400+i*88),line,font=ImageFont.truetype(font,62 if lang=='zh-Hans' else 47),fill='#B8C9D3')
 d.text((916,1630),providers,font=ImageFont.truetype(font,49 if lang=='zh-Hans' else 47),fill='#53BFFF')
 # App Store displays the full 3:2 artwork: enlarge the composition, not just a cropped QA preview.
 scale=1.5
 cw,ch=round(W/scale),round(H/scale)
 im=im.crop(((W-cw)//2,(H-ch)//2,(W+cw)//2,(H+ch)//2)).resize((W,H),Image.Resampling.LANCZOS)
 folder=out/lang;folder.mkdir(exist_ok=True);im.convert('RGB').save(folder/'search-api-blue.png',optimize=True)
 im.resize((1152,768),Image.Resampling.LANCZOS).convert('RGB').save(folder/'search-safe.jpg',quality=95)
(out/'source.json').write_text(json.dumps({'composition_scale':1.5,'preview':'full artwork, no safe-area crop','background_seed':20261125,'background_patterns':background_patterns,'grid':[4,4],'active_macro_cells':sorted(active),'glider_location':'lower-left','glider_direction':'upper-right','macro_glider_4_generation_translation':[1,-1],'macro_origin':'top-left, x right, y down','stride':2048,'cell_extent':[size,size],'generation':0,'live_cells':int(np.count_nonzero(board)),'source':sources,'rendering':'Exact ON/OFF RLE union, area downsampling and tonal enhancement; promotional illustration, not device screenshot or claimed macro evolution','credit':'Brice Due / Dave Greene / Golly; GPL-2.0-or-later; see mobile/AgentTemplates/README.md'},indent=2)+'\n')
print(out)
