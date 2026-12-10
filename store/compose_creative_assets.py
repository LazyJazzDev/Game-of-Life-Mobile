"""Create distinct App Store header and search artwork from real captures.

Usage: compose_creative_assets.py <raw-dir> <output-dir>
Header: enlarged, text-free gameplay theme; check cropping in device preview.
Search: complete localized poster with captions and an actual app screenshot.
These are creative assets, not screenshots claiming to show another device.
"""
from pathlib import Path
import sys
import numpy as np
from PIL import Image, ImageDraw, ImageFont, ImageFilter
raw,out=map(Path,sys.argv[1:3]);out.mkdir(parents=True,exist_ok=True)
shot=Image.open(raw/'ipad-zh-Hans-1-running.png').convert('RGB')
assert shot.size==(2064,2752),'Recheck crop coordinates when capture dimensions change'
shot.crop((300,1150,1700,1750)).resize((3840,1646),Image.Resampling.LANCZOS).save(out/'header.png',optimize=True)
W,H=5244,2950;F='/System/Library/Fonts/Hiragino Sans GB.ttc'
y,x=np.mgrid[0:H,0:W];t=(x/W+y/H)/2
bg=((np.array([.32,.36,.42])*(1-t[...,None])+np.array([.16,.18,.21])*t[...,None])*255).astype('uint8')
for lang,brand,title,sub in [
 ('zh-Hans','生命游戏',['让小方格','自己动起来'],['画一画，点播放。','探索 736 种会变化的图案。']),
 ('en','Game of Life',['Little squares.','Endless surprises.'],['Draw, press play, and explore','736 ready-to-use patterns.'])]:
 canvas=Image.fromarray(bg).convert('RGBA');draw=ImageDraw.Draw(canvas)
 draw.text((300,440),brand,font=ImageFont.truetype(F,92,index=1),fill='#C5D1DF')
 size=190 if lang=='zh-Hans' else 164
 for i,line in enumerate(title):draw.text((290,850+i*265),line,font=ImageFont.truetype(F,size,index=1),fill='#F0F4FA')
 for i,line in enumerate(sub):draw.text((300,1560+i*120),line,font=ImageFont.truetype(F,74),fill='#BDC6D3')
 draw.rounded_rectangle((300,2010,490,2024),radius=7,fill='#A4D987')
 shot=Image.open(raw/f'ipad-{lang}-1-running.png').convert('RGB')
 sh=2520;sw=round(shot.width*sh/shot.height);shot=shot.resize((sw,sh),Image.Resampling.LANCZOS)
 x0=W-sw-250;y0=(H-sh)//2
 mask=Image.new('L',shot.size);ImageDraw.Draw(mask).rounded_rectangle((0,0,sw-1,sh-1),radius=65,fill=255)
 shadow=Image.new('RGBA',(W,H));ImageDraw.Draw(shadow).rounded_rectangle((x0,y0+30,x0+sw,y0+sh+30),radius=65,fill=(0,0,0,150))
 canvas=Image.alpha_composite(canvas,shadow.filter(ImageFilter.GaussianBlur(45)))
 canvas.paste(shot,(x0,y0),mask)
 p=out/lang;p.mkdir(parents=True,exist_ok=True);canvas.convert('RGB').save(p/'search.png',optimize=True)
print('Header and localized search posters ready')
