import os,pathlib,subprocess,struct,tarfile,io,hashlib,json,plistlib,shutil
src=pathlib.Path(os.environ['SOURCE']); packages=list((src/'packages').glob('*.deb')); assert len(packages)==1,packages
out=pathlib.Path('textmenu-output');out.mkdir(exist_ok=True);deb=out/packages[0].name;shutil.copyfile(packages[0],deb)
data=deb.read_bytes();assert data.startswith(b'!<arch>\n') and len(data)<50*1024*1024
pos=8;parts={}
while pos<len(data):
 h=data[pos:pos+60];assert h[58:60]==b'`\n'; n=h[:16].decode().strip().rstrip('/');size=int(h[48:58]);pos+=60;parts[n]=data[pos:pos+size];pos+=size+(size%2)
def archive(prefix):
 name=next(k for k in parts if k.startswith(prefix));return tarfile.open(fileobj=io.BytesIO(parts[name]),mode='r:*')
def entries(t): return {m.name.removeprefix('./'):m for m in t.getmembers() if m.isfile()}
with archive('control.tar') as t:
 e=entries(t); control=t.extractfile(e['control']).read().decode();print(control);assert 'Architecture: iphoneos-arm64e' in control
with archive('data.tar') as t:
 e=entries(t);print('Payload:',list(e)); bins=[k for k in e if k.endswith('TextMenuPlus.dylib')];assert len(bins)==1 and bins[0].startswith('Library/MobileSubstrate/'); binary=t.extractfile(e[bins[0]]).read();assert struct.unpack_from('<I',binary)[0]==0xfeedfacf;assert struct.unpack_from('<I',binary,4)[0]==0x100000c;assert struct.unpack_from('<I',binary,8)[0]==0x80000002
 res='Library/Application Support/TextMenuPlus/com.schlub51.textmenuplus.styles.plist';assert res in e;assert plistlib.loads(t.extractfile(e[res]).read())==plistlib.loads((src/'Resources/com.schlub51.textmenuplus.styles.plist').read_bytes());assert 'usr/share/doc/textmenuplus/copyright' in e;assert t.extractfile(e['usr/share/doc/textmenuplus/copyright']).read()==(src/'LICENSE').read_bytes()
 filt='Library/MobileSubstrate/DynamicLibraries/TextMenuPlus.plist';assert plistlib.loads(t.extractfile(e[filt]).read())['Filter']['Bundles']==['com.apple.UIKit']
 path=out/'verify.dylib';path.write_bytes(binary);subprocess.run(['codesign','--verify','--strict','--all-architectures',str(path)],check=True);print(subprocess.check_output(['otool','-L',str(path)],text=True));path.unlink()
 report={'upstream':'ce399c7ca26cdb1d087e6bf8dbdb080c1922b1d9','theos':'958fea4f779943505b15b93c88bb4db8d97b346d','package':deb.name,'size':len(data),'sha256':hashlib.sha256(data).hexdigest(),'macho_cpu':'arm64e subtype 0x80000002','codesign_strict_verified':True,'resources_and_license_in_package':True,'runtime_tested':False}
 (out/'verification.json').write_text(json.dumps(report,indent=2)+'\n');print(json.dumps(report,indent=2))
