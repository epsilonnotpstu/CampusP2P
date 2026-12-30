"""Campus P2P test page. Opens TCP 8000 on the router, serves one page, closes everything itself."""
import ipaddress, os, signal, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import upnp

LAN_IP, PORT, MAX_SECONDS = "192.168.0.121", 8000, 3600
MB = 1024 * 1024
BLOB = os.urandom(MB)
downloads = 0
lock = threading.Lock()

PAGE = """<!DOCTYPE html><html lang="bn"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>Campus P2P test</title>
<style>body{font:18px/1.6 sans-serif;max-width:32em;margin:2em auto;padding:0 1em}h1{color:#0a7a3c}</style>
<h1>সংযোগ হয়েছে ✅</h1><p>এই পেজ সরাসরি ল্যাপটপ থেকে এসেছে।</p>
<p>তোমার ঠিকানা (ল্যাপটপ যা দেখছে): <b>__IP__</b></p><p id="r">গতি মাপা হচ্ছে, ১–২ মিনিট লাগতে পারে…</p>
<script>(async()=>{const r=document.getElementById('r');try{
let t=[];for(let i=0;i<20;i++){const a=performance.now();await fetch('/ping?'+i,{cache:'no-store'});t.push(performance.now()-a)}
t.sort((a,b)=>a-b);const a=performance.now();const b=await(await fetch('/blob',{cache:'no-store'})).arrayBuffer();
const s=(performance.now()-a)/1000,m=(b.byteLength*8/1e6/s).toFixed(1),p=t[10].toFixed(1);
const c=performance.now();await fetch('/up',{method:'POST',body:new Uint8Array(5*1048576)});
const u=(5*8.388608/((performance.now()-c)/1000)).toFixed(1);
await fetch('/result?delay_ms='+p+'&down_mbps='+m+'&up_mbps='+u);
r.innerHTML='দেরি: <b>'+p+' ms</b><br>ল্যাপটপ → ফোন: <b>'+m+' Mbps</b><br>ফোন → ল্যাপটপ: <b>'+u+' Mbps</b><br>পরীক্ষা শেষ, এই পেজের স্ক্রিনশট রাখো।'
}catch(e){r.textContent='পেজ খুলেছে, কিন্তু গতি মাপা যায়নি: '+e}})()</script></html>"""


def log(*a):
    print(time.strftime("%H:%M:%S"), *a, flush=True)


class H(BaseHTTPRequestHandler):
    timeout = 20

    def log_message(self, *a):
        pass

    def reply(self, body, kind="text/plain", n=1):
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body) * n))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        for _ in range(n):
            self.wfile.write(body)

    def do_GET(self):
        global downloads
        ip, path = self.client_address[0], self.path.split("?")[0]
        outside = ipaddress.ip_address(ip) not in ipaddress.ip_network("192.168.0.0/24")
        where = "OUTSIDE" if outside else "same-router"
        if path != "/ping":
            log(where, ip, ascii(self.path[:100]), "|", ascii(self.headers.get("User-Agent", "")[:120]))
        if path == "/":
            self.reply(PAGE.replace("__IP__", ip).encode(), "text/html; charset=utf-8")
        elif path == "/ping":
            self.reply(b"ok")
        elif path == "/blob":
            with lock:
                downloads += 1
                ok = downloads <= 30
            self.reply(BLOB, "application/octet-stream", 20) if ok else self.send_error(429)
        elif path == "/result":
            self.reply(b"ok")
            if outside:
                log("FULL TEST PASSED FROM OUTSIDE")
        else:
            self.send_error(404)


def do_POST(self):
    n = int(self.headers.get("Content-Length") or 0)
    if self.path != "/up" or not 0 < n <= 5 * MB:
        self.close_connection = True
        return self.send_error(400)
    while n > 0:
        d = self.rfile.read(min(n, 65536))
        if not d:
            return
        n -= len(d)
    self.reply(b"ok")


H.do_POST = do_POST


def stop(*_):
    raise KeyboardInterrupt


signal.signal(signal.SIGTERM, stop)
for i in range(64):
    try:
        e = upnp.call("GetGenericPortMappingEntry", NewPortMappingIndex=i)
    except RuntimeError as err:
        log(f"router list ends after {i} entries ({err})")
        break
    if e.get("NewExternalPort") == str(PORT):
        sys.exit(f"router port {PORT} already used: {e}")

srv = ThreadingHTTPServer((LAN_IP, PORT), H)
srv.daemon_threads = True
threading.Thread(target=srv.serve_forever, daemon=True).start()
opened = False
try:
    upnp.open_port(PORT, LAN_IP, MAX_SECONDS)
    opened = True
    log(f"READY http://{upnp.wan_ip()}:{PORT} for {MAX_SECONDS // 60} min; mapping:", upnp.show(PORT))
    time.sleep(MAX_SECONDS)
except KeyboardInterrupt:
    log("stopped by signal")
finally:
    srv.shutdown()
    if opened:
        upnp.close_port(PORT)
        log("router port closed; mapping now:", upnp.show(PORT))
    log("server stopped")
