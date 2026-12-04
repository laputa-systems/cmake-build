#!/usr/bin/python3
# STUF-148 evidence adapter: same mapping as docs/results/stuf148-arm-conditional/docker-wrapper.py,
# with child containers capped at four CPUs and 8 GiB without added swap (the x86 qualification bound).
import os,sys
from pathlib import Path
args=sys.argv[1:]
if args and args[0] in {"create","run"}:
 out=[args[0],"--cpuset-cpus","0-3","--cpus","4","--memory","8g","--memory-swap","8g"]
 i=1
 while i<len(args):
  if args[i]=="--volume":
   src,dst,mode=args[i+1].rsplit(":",2)
   source=Path(src)
   if not source.is_absolute(): raise RuntimeError("non-absolute qualification mount: "+src)
   try: relative=source.relative_to("/src")
   except ValueError: raise RuntimeError("qualification mount outside VM volume: "+src)
   spec="type=volume,source=stuf148-cmake-arm-work,target="+dst
   if str(relative)!=".": spec+=",volume-subpath="+str(relative)
   if mode=="ro": spec+=",readonly"
   elif mode!="rw": raise RuntimeError("unexpected mount mode: "+mode)
   out.extend(["--mount",spec]); i+=2
  else: out.append(args[i]); i+=1
 args=out
os.execv("/src/.work/tmp/ctrs-arm",["ctrs","client",*args])
