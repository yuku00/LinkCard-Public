import os,pathlib,plistlib
p=pathlib.Path(os.environ['SOURCE']); f=p/'Tweak.x'; s=f.read_text()
resource=(p/'Resources/com.schlub51.textmenuplus.styles.plist').read_bytes()
# Embed the original resource so sandboxed host apps can access styles without jbroot read access.
header='static const unsigned char FSStylesData[] = {'+','.join(map(str,resource))+'};\n'
s=s.replace('static NSString *const FSStylesPath = @"/var/jb/Library/Application Support/TextMenuPlus/com.schlub51.textmenuplus.styles.plist";',header)
old='styleDefinitions = [NSArray arrayWithContentsOfFile:FSStylesPath] ?: @[];'
new='styleDefinitions = [NSPropertyListSerialization propertyListWithData:[NSData dataWithBytes:FSStylesData length:sizeof(FSStylesData)] options:NSPropertyListImmutable format:NULL error:NULL] ?: @[];'
assert old in s and 'FSStylesData[]' in s
f.write_text(s.replace(old,new))
m=p/'Makefile'; text=m.read_text();text += '\n\tmkdir -p "$(THEOS_STAGING_DIR)/usr/share/doc/textmenuplus"\n\tcp "$(CURDIR)/LICENSE" "$(THEOS_STAGING_DIR)/usr/share/doc/textmenuplus/copyright"\n\tcodesign --force --sign - "$(THEOS_STAGING_DIR)/Library/MobileSubstrate/DynamicLibraries/TextMenuPlus.dylib"\n';m.write_text(text)
assert isinstance(plistlib.loads(resource), list)
