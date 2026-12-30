"""Campus P2P call test: one page that sends call-like UDP data both ways over WebRTC.
Usage: udp_server.py          opens TCP 8000 and UDP 42000 on the router for one hour
       udp_server.py --local  LAN only on port 8001, router untouched"""
import asyncio, json, signal, struct, sys, time
import aioice.ice
from aiohttp import web
from aiortc import RTCConfiguration, RTCPeerConnection, RTCSessionDescription
import upnp

LOCAL = "--local" in sys.argv
LAN_IP, HTTP, UDP, MAX_SECONDS = "192.168.0.121", 8001 if LOCAL else 8000, 42001 if LOCAL else 42000, 3600
SECS, PER_TICK, TICK, SIZE = 15, 3, 0.025, 1000   # about 1 Mbps each way, like a video call
public_ip = LAN_IP
aioice.ice.get_host_addresses = lambda use_ipv4, use_ipv6: [LAN_IP]
current = None

PAGE = """<!DOCTYPE html><html lang="bn"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>Campus call test</title>
<style>body{font:18px/1.6 sans-serif;max-width:32em;margin:2em auto;padding:0 1em}h1{color:#0a7a3c}</style>
<h1>পেজ খুলেছে ✅</h1><p>তোমার ঠিকানা (ল্যাপটপ যা দেখছে): <b>__IP__</b></p>
<p id="r">কলের পরীক্ষা (UDP) শুরু হচ্ছে…</p><script>
const r=document.getElementById('r'),S=__SECS__,wait=ms=>new Promise(f=>setTimeout(f,ms));
const post=(u,o)=>fetch(u,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(o)});
(async()=>{let id=null;try{
 const pc=new RTCPeerConnection(),dc=pc.createDataChannel('t',{ordered:false,maxRetransmits:0});
 dc.binaryType='arraybuffer';let got=0,rtt=[];
 dc.onmessage=e=>{const v=new DataView(e.data);if(v.getUint8(0)==2)got++;else if(v.getUint8(0)==3)rtt.push(performance.now()-v.getFloat64(1))};
 const opened=new Promise(f=>dc.onopen=()=>f(true));
 await pc.setLocalDescription(await pc.createOffer());
 let a;for(let i=0;i<40;i++){a=await post('/offer',{sdp:pc.localDescription.sdp});if(a.status!=409)break;
  r.textContent='আরেকজনের পরীক্ষা চলছে, একটু অপেক্ষা করো…';await wait(3000)}
 if(!a.ok)throw 'server '+a.status;
 a=await a.json();id=a.id;await pc.setRemoteDescription({type:'answer',sdp:a.sdp});
 if(!await Promise.race([opened,wait(15000).then(()=>false)])){await post('/result',{id,ok:false,state:pc.iceConnectionState});
  r.innerHTML='<b>UDP সংযোগ হয়নি ❌</b> ('+pc.iceConnectionState+')<br>স্ক্রিনশট রাখো।';return}
 r.textContent='সংযোগ হয়েছে, '+S+' সেকেন্ড কলের মতো ডেটা যাচ্ছে…';
 let sent=0,skip=0;const t0=performance.now(),end=t0+S*1000;
 while(performance.now()<end){const due=Math.floor((performance.now()-t0)/1000*120);
  while(sent+skip<due){if(dc.bufferedAmount>65536){skip++;continue}
   const b=new ArrayBuffer(1000),v=new DataView(b);v.setUint8(0,1);v.setFloat64(1,performance.now());dc.send(b);sent++}
  await wait(20)}
 await wait(1500);rtt.sort((x,y)=>x-y);
 const q=k=>rtt.length?+rtt[Math.min(rtt.length-1,Math.floor(rtt.length*k))].toFixed(1):null;
 const z=await(await post('/result',{id,ok:true,sent,skip,got,rtt50:q(.5),rtt95:q(.95)})).json();
 r.innerHTML='<b>UDP কাজ করছে ✅</b><br>দেরি: <b>'+q(.5)+' ms</b> (খারাপ সময়ে '+q(.95)+' ms)<br>ল্যাপটপ → তুমি, হারিয়েছে: <b>'+z.down_loss+'%</b><br>তুমি → ল্যাপটপ, হারিয়েছে: <b>'+z.up_loss+'%</b><br>পরীক্ষা শেষ, এই পেজের স্ক্রিনশট রাখো।';
 pc.close()}catch(e){r.textContent='পরীক্ষা শেষ করা যায়নি: '+e;if(id)post('/result',{id,ok:false,state:String(e).slice(0,80)})}})()</script></html>"""


def log(*a):
    print(time.strftime("%H:%M:%S"), *a, flush=True)


async def page(req):
    log("PAGE", req.remote, ascii(req.headers.get("User-Agent", "")[:120]))
    return web.Response(text=PAGE.replace("__IP__", req.remote).replace("__SECS__", str(SECS)),
                        content_type="text/html", headers={"Cache-Control": "no-store"})


class Test:
    def __init__(self, ip):
        self.ip, self.id, self.up, self.sent, self.skip = ip, time.monotonic_ns(), 0, 0, 0
        self.pc = RTCPeerConnection(RTCConfiguration(iceServers=[]))
        self.tasks = []
        self.pc.on("datachannel", self.channel)
        self.pc.on("iceconnectionstatechange", lambda: log("ICE", ip, self.pc.iceConnectionState))

    def channel(self, dc):
        def message(m):
            if isinstance(m, bytes) and len(m) >= 9 and m[0] == 1:
                self.up += 1
                if self.up % 10 == 0:
                    dc.send(b"\x03" + m[1:9])
        dc.on("message", message)
        self.tasks.append(asyncio.ensure_future(self.stream(dc)))

    async def stream(self, dc):
        t0 = time.monotonic()
        while (el := time.monotonic() - t0) < SECS and dc.readyState == "open":
            while self.sent + self.skip < int(el * PER_TICK / TICK):
                if dc.bufferedAmount > 65536:
                    self.skip += 1
                else:
                    dc.send(b"\x02" + struct.pack(">I", self.sent) + bytes(SIZE - 5))
                    self.sent += 1
            await asyncio.sleep(TICK)

    async def close(self):
        global current
        for t in self.tasks:
            if t is not asyncio.current_task():
                t.cancel()
        await self.pc.close()
        if current is self:
            current = None


async def expire(t):
    await asyncio.sleep(45)
    log("TIMEOUT", t.ip)
    await t.close()


async def offer(req):
    global current
    sdp = (await req.json())["sdp"]
    if current:
        return web.Response(status=409)
    t = current = Test(req.remote)
    try:
        # The visitor sits behind NAT, so its own candidates are useless here: it is learned from its first packet.
        lines = [l for l in sdp.split("\r\n") if l and not l.startswith(("a=candidate:", "a=end-of-candidates"))]
        lines.append(f"a=candidate:1 1 udp 1 {req.remote} 9 typ host")
        await t.pc.setRemoteDescription(RTCSessionDescription("\r\n".join(lines) + "\r\n", "offer"))
        await t.pc.setLocalDescription(await t.pc.createAnswer())
        t.tasks.append(asyncio.ensure_future(expire(t)))
        out = t.pc.localDescription.sdp.replace(f" {LAN_IP} {UDP} ", f" {public_ip} {UDP} ")
        return web.json_response({"id": str(t.id), "sdp": out})
    except Exception as e:
        log("OFFER ERROR", req.remote, ascii(repr(e))[:200])
        await t.close()
        return web.Response(status=400)


async def result(req):
    d, t = await req.json(), current
    if not t or str(t.id) != d.get("id"):
        return web.Response(status=404)
    if d.get("ok") is not True:
        log("UDP FAILED", t.ip, ascii(str(d.get("state"))[:80]))
        await t.close()
        return web.json_response({})
    pct = lambda got, sent: round(max(0, 100 * (1 - got / sent)), 1) if sent else None
    n = {k: d.get(k) if isinstance(d.get(k), (int, float)) else 0 for k in ("sent", "skip", "got", "rtt50", "rtt95")}
    out = {"up_loss": pct(t.up, n["sent"]), "down_loss": pct(n["got"], t.sent)}
    log("UDP OK", t.ip, json.dumps(out | n | {"up_received": t.up, "down_sent": t.sent, "down_skip": t.skip}))
    await t.close()
    return web.json_response(out)


async def main():
    global public_ip
    loop, stop = asyncio.get_running_loop(), asyncio.Event()
    for s in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(s, stop.set)
    make = loop.create_datagram_endpoint

    async def fixed_port(factory, local_addr=None, **kw):
        return await make(factory, local_addr=(LAN_IP, UDP) if local_addr == (LAN_IP, 0) else local_addr, **kw)
    loop.create_datagram_endpoint = fixed_port
    if not LOCAL:
        for i in range(64):
            try:
                e = upnp.call("GetGenericPortMappingEntry", NewPortMappingIndex=i)
            except RuntimeError:
                break
            if (e.get("NewExternalPort"), e.get("NewProtocol")) in ((str(HTTP), "TCP"), (str(UDP), "UDP")):
                sys.exit(f"router port already used: {e}")
        public_ip = upnp.wan_ip()
    app = web.Application(client_max_size=65536)
    app.add_routes([web.get("/", page), web.post("/offer", offer), web.post("/result", result)])
    runner = web.AppRunner(app, access_log=None)
    await runner.setup()
    await web.TCPSite(runner, LAN_IP, HTTP).start()
    opened = []
    try:
        if not LOCAL:
            for port, proto in ((HTTP, "TCP"), (UDP, "UDP")):
                upnp.open_port(port, LAN_IP, MAX_SECONDS, proto)
                opened.append((port, proto))
                log("router open:", proto, upnp.show(port, proto))
        log(f"READY http://{public_ip}:{HTTP} for {MAX_SECONDS // 60} min")
        try:
            await asyncio.wait_for(stop.wait(), MAX_SECONDS)
        except asyncio.TimeoutError:
            pass
    finally:
        for port, proto in opened:
            try:
                upnp.close_port(port, proto)
                log("router closed:", proto, port)
            except Exception as e:
                log("COULD NOT CLOSE", proto, port, e)
        if current:
            await current.close()
        await runner.cleanup()
        log("server stopped")


asyncio.run(main())
