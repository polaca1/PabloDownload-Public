from http.server import BaseHTTPRequestHandler,ThreadingHTTPServer
import sys,time
DATA=bytes(range(256))*12288
class H(BaseHTTPRequestHandler):
 def do_HEAD(self): self.respond(False)
 def do_GET(self): self.respond(True)
 def respond(self,body):
  assert self.headers.get('Accept-Encoding')=='identity'
  rng=self.headers.get('Range')
  a,b=0,len(DATA)-1
  ranged=bool(rng and self.path not in ('/single.bin','/ignore.bin'))
  if ranged:
   a,b=map(int,rng.removeprefix('bytes=').split('-'))
   assert self.headers.get('If-Range')=='"test-v1"'
  if ranged and self.path=='/416.bin':
   self.send_response(416);self.send_header('Content-Length','0');self.end_headers();return
  self.send_response(206 if ranged else 200)
  self.send_header('Content-Length',str(b-a+2 if ranged and self.path=='/wrong-length.bin' else b-a+1))
  if self.path!='/absent.bin' and not (ranged and self.path=='/missing-get.bin'):self.send_header('ETag','"test-v2"' if ranged and self.path=='/changed.bin' else '"test-v1"')
  if ranged and self.path=='/multipart.bin': self.send_header('Content-Type','multipart/byteranges; boundary=test')
  if ranged and self.path=='/gzip.bin': self.send_header('Content-Encoding','gzip')
  if self.path!='/single.bin': self.send_header('Accept-Ranges','bytes')
  if ranged: self.send_header('Content-Range',f'bytes {a+1 if self.path==chr(47)+"wrong-offset.bin" else a}-{b}/{len(DATA)+1 if self.path==chr(47)+"wrong-total.bin" else len(DATA)}')
  self.end_headers()
  if body:
   print(self.path,rng,flush=True)
   try:
    for i in range(a,b+1,32768):
     self.wfile.write(DATA[i:min(i+32768,b+1)])
     if self.path=='/slow.bin': time.sleep(.025)
   except (BrokenPipeError,ConnectionResetError): pass
server=ThreadingHTTPServer(('127.0.0.1',0),H)
open(sys.argv[1],'w').write(str(server.server_port))
server.serve_forever()
