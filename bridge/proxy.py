#!/usr/bin/env python3
"""Local TLS bridge for Madium.

Madium's server certificate has an empty subject field, which Wine's
certificate verifier rejects.  This listens on 127.0.0.1:8443 with a
certificate Wine trusts and forwards each request to the real server,
rewriting the host in request headers and in response bodies so the app
keeps talking to the real thing.

Certs are expected next to this file: srv.pem, srv.key.
"""
import asyncio
import ssl
from pathlib import Path

CERT_DIR = Path(__file__).resolve().parent
LISTEN = ("127.0.0.1", 8443)
UPSTREAM = ("165.245.199.89", 443)
OLD = b"165.245.199.89"
NEW = b"127.0.0.1:8443"
REWRITE_TYPES = (b"json", b"text", b"html", b"javascript", b"xml", b"plain")


def read_head(reader):
    return reader.readuntil(b"\r\n\r\n")


def rewrite_head(head):
    out = []
    for line in head.split(b"\r\n"):
        low = line.lower()
        if low.startswith(b"host:"):
            out.append(b"Host: 165.245.199.89")
        elif low.startswith((b"origin:", b"referer:")):
            out.append(line.replace(NEW, OLD))
        else:
            out.append(line)
    return b"\r\n".join(out)


async def read_body(reader, head):
    clen = None
    chunked = False
    for line in head.split(b"\r\n"):
        low = line.lower()
        if low.startswith(b"content-length:"):
            clen = int(line.split(b":", 1)[1])
        elif low.startswith(b"transfer-encoding:") and b"chunked" in low:
            chunked = True
    if chunked:
        parts = []
        while True:
            size_line = await reader.readuntil(b"\r\n")
            size = int(size_line.split(b";")[0], 16)
            parts.append(size_line)
            if size == 0:
                parts.append(await reader.readuntil(b"\r\n"))
                break
            parts.append(await reader.readexactly(size + 2))
        return b"".join(parts)
    if clen:
        return await reader.readexactly(clen)
    return b""


async def pipe_request(cr, cw):
    try:
        head = await read_head(cr)
    except (asyncio.IncompleteReadError, ConnectionError):
        return False
    body = await read_body(cr, head)
    try:
        ur, uw = await asyncio.open_connection(
            UPSTREAM[0], UPSTREAM[1],
            ssl=ssl.create_default_context(),
            server_hostname=UPSTREAM[0])
    except Exception as exc:  # noqa: BLE001
        cw.write(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n")
        await cw.drain()
        print("upstream connect failed:", exc, flush=True)
        return False
    uw.write(rewrite_head(head) + body)
    await uw.drain()

    rhead = await read_head(ur)
    rbody = await read_body(ur, rhead)
    ctype = b""
    for line in rhead.split(b"\r\n"):
        if line.lower().startswith(b"content-type:"):
            ctype = line.lower()
    if any(t in ctype for t in REWRITE_TYPES) or not ctype:
        rbody = rbody.replace(OLD, NEW)
        rhead = rhead.replace(OLD, NEW)
        hlines = []
        for line in rhead.split(b"\r\n"):
            if line.lower().startswith(b"content-length:"):
                line = b"Content-Length: " + str(len(rbody)).encode()
            hlines.append(line)
        rhead = b"\r\n".join(hlines)
    cw.write(rhead + rbody)
    await cw.drain()
    uw.close()
    return b"connection: close" not in rhead.lower()


async def handle(cr, cw):
    try:
        while await pipe_request(cr, cw):
            pass
    except Exception as exc:  # noqa: BLE001
        print("bridge error:", repr(exc), flush=True)
    finally:
        cw.close()


async def main():
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(str(CERT_DIR / "srv.pem"), str(CERT_DIR / "srv.key"))
    ctx.set_alpn_protocols(["http/1.1"])
    server = await asyncio.start_server(handle, LISTEN[0], LISTEN[1], ssl=ctx)
    print("bridge listening on", LISTEN, flush=True)
    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    asyncio.run(main())
