import os,sys,stat,tarfile,zipfile,io
root=sys.argv[1]
def z(name, entries):
 with zipfile.ZipFile(os.path.join(root,name), 'w', compression=zipfile.ZIP_DEFLATED) as out:
  for path,data in entries: out.writestr(path,data)
def t(name, mode='w', entries=None):
 with tarfile.open(os.path.join(root,name),mode) as out:
  for path,kind,data in entries or [('sub/file.txt','file',b'Pablo test')]:
   i=tarfile.TarInfo(path)
   if kind=='symlink': i.type=tarfile.SYMTYPE;i.linkname='../outside';out.addfile(i)
   elif kind=='hardlink':i.type=tarfile.LNKTYPE;i.linkname='existing';out.addfile(i)
   else: i.size=len(data);out.addfile(i,io.BytesIO(data))
z('good.zip',[('sub/file.txt',b'Pablo test'),('sub/',b'')])
t('good.tar'); t('good.tar.gz','w:gz')
z('traverse.zip',[('../outside.txt',b'bad')])
z('absolute.zip',[('/outside',b'bad')])
z('ads.zip',[('File:stream',b'bad')])
z('windows.zip',[('a\\b',b'bad')])
z('case.zip',[('Test.txt',b'one'),('test.TXT',b'two')])
z('unicode.zip',[('é.txt',b'one'),('e\u0301.txt',b'two')])
z('prefix.zip',[('sub',b'one'),('sub/file',b'two')])
z('oversized.zip',[('large',b'X'*10000)])
z('many.zip',[(f'f{i}',b'') for i in range(10)])
t('symlink.tar',entries=[('link','symlink',b'')])
t('hardlink.tar',entries=[('link','hardlink',b'')])
with open(os.path.join(root,'corrupt.zip'),'wb') as f:f.write(b'not an archive')
t('windows.tar',entries=[('a\\b','file',b'bad')])
t('ads.tar',entries=[('a:b','file',b'bad')])
t('traverse.tar',entries=[('../outside','file',b'bad')])
z('plain.zip',[('abc',b'12345')])
with open(os.path.join(root,'plain.zip'),'rb') as f: content=f.read()
with open(os.path.join(root,'nul.zip'),'wb') as f:f.write(content.replace(b'abc',b'a\x00c'))
with open(os.path.join(root,'truncated.zip'),'wb') as f:f.write(content[:-1])
with open(os.path.join(root,'encrypted.zip'),'wb') as f:
 b=bytearray(content); b[6]|=1; c=b.index(b'PK\x01\x02');b[c+8]|=1;f.write(b)
with zipfile.ZipFile(os.path.join(root,'link.zip'),'w') as f:
 i=zipfile.ZipInfo('link');i.create_system=3;i.external_attr=(stat.S_IFLNK|0o777)<<16;f.writestr(i,b'../outside')
# Many small entries force enough safe staging work to test cancellation without large IO.
z('cancel.zip',[(f'folder/f{i}.txt',bytes(range(256))*4) for i in range(3000)])
