#!/usr/bin/env python3
"""Loopback-only diagnostic TLS peer. No key logging, certificate bypass, or payload output to logs."""
import argparse, os, re, socket, ssl, time
from pathlib import Path

def run(a):
    assert re.fullmatch(r"[0-9a-fA-F-]{36}", a.id)
    start = time.monotonic_ns(); end = start + 8_000_000_000
    def mark(phase):
        with a.trace.open("a", encoding="ascii") as f:
            now=time.monotonic_ns()
            print(f"D5_PEER id={a.id} mode={a.mode} ns={now-start} mono_ns={now} phase={phase}", file=f, flush=True)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.load_verify_locations(cafile=str(a.ca))
    ctx.check_hostname = True
    ctx.verify_mode = ssl.CERT_REQUIRED
    ctx.set_alpn_protocols(["http/1.1"])
    incoming, outgoing = ssl.MemoryBIO(), ssl.MemoryBIO()
    tls = ctx.wrap_bio(incoming,outgoing,server_hostname="127.0.0.1")
    body = a.input.read_bytes()
    if not 0 < len(body) <= 16_384: raise ValueError("input size")
    headers = ("POST /mcp HTTP/1.1\r\nHost: localhost\r\n"
               "Accept: application/json, text/event-stream\r\nContent-Type: application/json\r\n"
               "MCP-Protocol-Version: 2026-07-28\r\nMcp-Method: subscriptions/listen\r\n"
               f"Content-Length: {len(body)}\r\n\r\n").encode("ascii")
    def remaining():
        t=(end-time.monotonic_ns())/1e9
        if t <= 0: raise TimeoutError("peer budget")
        return t
    with socket.create_connection(("127.0.0.1",a.port),timeout=remaining()) as sock, a.output.open("xb") as out:
        def flush():
            while outgoing.pending:
                sock.settimeout(remaining()); sock.sendall(outgoing.read())
        def receive():
            sock.settimeout(remaining()); data=sock.recv(64*1024)
            if not data:
                incoming.write_eof(); mark("tcp.eof"); return False
            incoming.write(data); return True
        def call(fn):
            while True:
                remaining()
                try:
                    v=fn(); flush(); return v
                except ssl.SSLWantReadError:
                    flush()
                    if not receive(): raise EOFError("unexpected TCP EOF")
                except ssl.SSLWantWriteError:
                    flush()
        call(tls.do_handshake); mark("handshake.verified")
        payload=headers+body
        while payload:
            n=call(lambda:tls.write(payload)); payload=payload[n:]
        mark("request.sent")
        total=0; observed=b""; ack=False
        while True:
            # Do not use call(), whose successful-result path flushes output:
            # withholding must never accidentally flush a peer alert.
            try:
                remaining(); data=tls.read(16_384)
            except ssl.SSLWantReadError:
                flush()
                if not receive(): raise EOFError("unexpected TCP EOF")
                continue
            except ssl.SSLWantWriteError:
                flush(); continue
            except ssl.SSLZeroReturnError: data=b""
            if not data:
                if a.mode=="withhold" and outgoing.pending:
                    raise ValueError("unexpected TLS output at clean EOF")
                # SSLObject returned clean TLS EOF before raw socket EOF. We
                # intentionally keep TCP open until the server closes it.
                mark("server.close_notify.received"); break
            flush()
            total+=len(data)
            if total>65536: raise ValueError("response bound")
            if not ack:
                observed=(observed+data)[-16384:]
                if b"notifications/subscriptions/acknowledged" in observed:
                    ack=True; mark("subscription.acknowledged")
            if out.tell()<16384:
                out.write(data[:16384-out.tell()]); out.flush()
        if not ack: raise ValueError("missing acknowledgement")
        if a.mode=="cooperate":
            mark("unwrap.enter")
            call(tls.unwrap)
            mark("peer.close_notify.flushed")
        else:
            # SSL_read does not initiate SSL_shutdown. No outbound encryption,
            # unwrap or socket half-close is performed after the received alert.
            # Guard even against an unexpected automatic output from SSL_read.
            if outgoing.pending: raise ValueError("unexpected TLS output")
            mark("peer.close_notify.withheld")
        while True:
            sock.settimeout(remaining()); data=sock.recv(65536)
            if not data: mark("socket.eof.after_alert"); break
            # Encrypted bytes may remain in flight; never dump or reply.
        mark("peer.exit.zero")
    return 0
def main():
    p=argparse.ArgumentParser()
    p.add_argument("--port",type=int,required=True)
    for x in ("ca","input","output","trace"): p.add_argument("--"+x,type=Path,required=True)
    p.add_argument("--mode",choices=("cooperate","withhold"),required=True); p.add_argument("--id",required=True)
    a=p.parse_args()
    if not 1<=a.port<=65535: p.error("port")
    try: return run(a)
    except Exception as e:
        if re.fullmatch(r"[0-9a-fA-F-]{36}",a.id):
            with a.trace.open("a",encoding="ascii") as f: print(f"D5_PEER_ERROR id={a.id} mode={a.mode} type={type(e).__name__}",file=f)
        return 2
if __name__=="__main__": raise SystemExit(main())
