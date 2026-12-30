#!/usr/bin/env python3
"""Local HTTP bridge for Madium.

Madium's server certificate has an empty subject field, which Wine's
certificate verifier rejects, so the app cannot talk to the real server
directly under Wine.  This listens on 127.0.0.1:18443 as a plain HTTP
server and forwards each request to the real server over verified TLS.
The app is patched to use http://127.0.0.1:18443 instead of
https://165.245.199.89, and responses have their URLs rewritten back to
the bridge so downloads, login, patching and updates all still come from
the real server.  Using plain HTTP locally means no certificate or
certificate-store setup is needed in the Wine prefix.
"""
import asyncio
import ssl

LISTEN = ("127.0.0.1", 18443)
UPSTREAM = ("165.245.199.89", 443)
OLD_HOST = b"165.245.199.89"
NEW_AUTHORITY = b"127.0.0.1:18443"
OLD_ORIGIN = b"https://165.245.199.89"
NEW_ORIGIN = b"http://127.0.0.1:18443"
REWRITE_TYPES = (b"json", b"text", b"html", b"javascript", b"xml", b"plain")


def read_head(reader):
    return reader.readuntil(b"\r\n\r\n")


def rewrite_head(head):
    out = []
    for line in head.split(b"\r\n"):
        low = line.lower()
        if low.startswith(b"host:"):
            out.append(b"Host: " + OLD_HOST)
        elif low.startswith(b"accept-encoding:"):
            # Keep upstream responses uncompressed so response rewriting is safe.
            continue
        elif low.startswith((b"origin:", b"referer:")):
            out.append(line.replace(NEW_ORIGIN, OLD_ORIGIN)
                        .replace(NEW_AUTHORITY, OLD_HOST))
        else:
            out.append(line)
    return b"\r\n".join(out)


async def read_body(reader, head, decode_chunked=False, until_eof=False):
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
            if not decode_chunked:
                parts.append(size_line)
            if size == 0:
                # Consume optional trailers up to the terminating blank line.
                while True:
                    line = await reader.readuntil(b"\r\n")
                    if line == b"\r\n":
                        break
                    if not decode_chunked:
                        parts.append(line)
                break
            data = await reader.readexactly(size)
            await reader.readexactly(2)  # trailing CRLF
            if decode_chunked:
                parts.append(data)
            else:
                parts.append(data + b"\r\n")
        return b"".join(parts)
    if clen is not None:
        return await reader.readexactly(clen)
    if until_eof:
        return await reader.read()
    return b""


async def pipe_request(cr, cw):
    try:
        head = await read_head(cr)
    except (asyncio.IncompleteReadError, ConnectionError):
        return False
    request_line = head.split(b"\r\n", 1)[0]
    method = request_line.split(b" ", 1)[0].upper()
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
    status = rhead.split(b"\r\n", 1)[0]
    no_body = method == b"HEAD" or any(
        code in status for code in (b" 204 ", b" 304 "))
    rbody = b"" if no_body else await read_body(
        ur, rhead, decode_chunked=True, until_eof=True)
    ctype = b""
    for line in rhead.split(b"\r\n"):
        if line.lower().startswith(b"content-type:"):
            ctype = line.lower()
    if not no_body and (any(t in ctype for t in REWRITE_TYPES) or not ctype):
        rbody = rbody.replace(OLD_ORIGIN, NEW_ORIGIN)
        rbody = rbody.replace(OLD_HOST, NEW_AUTHORITY)
    # Rewrite URLs in headers (Location, Content-Location, etc.) regardless
    # of the body type.
    rhead = rhead.replace(OLD_ORIGIN, NEW_ORIGIN)
    rhead = rhead.replace(OLD_HOST, NEW_AUTHORITY)
    if not no_body:
        hlines = []
        for line in rhead.split(b"\r\n"):
            low = line.lower()
            if low.startswith(b"content-length:") or low.startswith(b"transfer-encoding:"):
                continue
            hlines.append(line)
        # Rebuild the head with a fresh Content-Length for the decoded body.
        rhead = b"\r\n".join(hlines)
        rhead = rhead[:-4] + b"\r\nContent-Length: " + str(len(rbody)).encode() + b"\r\n\r\n"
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
    server = await asyncio.start_server(handle, LISTEN[0], LISTEN[1])
    print("bridge listening on", LISTEN, flush=True)
    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    asyncio.run(main())
