"""`dragonctl forward`: a fixed local port forward into the tailnet, through dragond's SOCKS5 proxy.

In userspace mode dragond gives apps no network interface; the only way in is its local Socket Secure version 5
(SOCKS5) proxy. Most tools (Home Assistant clients, curl scripts, bots with a plain base URL) cannot speak SOCKS5, so
this listens on a loopback port and forwards every connection to ONE tailnet host and port. It is not an open proxy:
the target is fixed at start, and the listener refuses a non-loopback address unless asked.

Pure standard library, so it runs wherever dragonctl does (Python 3.8 or newer).
"""

import asyncio
import ipaddress
import struct

DEFAULT_SOCKS = "127.0.0.1:1056"
CONNECT_TIMEOUT = 10.0
MAX_CONNECTIONS = 256
SOCKS_REPLIES = {1: "general failure", 2: "not allowed by the proxy", 3: "network unreachable", 4: "host unreachable",
                 5: "connection refused", 6: "TTL expired", 7: "command not supported", 8: "address type not supported"}


class ForwardError(Exception):
    pass


def split_hostport(text, what, port_zero_ok=False):
    """'host:port' or '[v6]:port' -> (host, int port)."""
    host, sep, port = text.rpartition(":")
    if not sep or not host or not port.isdigit() or not (0 if port_zero_ok else 1) <= int(port) < 65536:
        raise ForwardError("%s must look like host:port, got %r" % (what, text))
    if host.startswith("[") and host.endswith("]"):
        host = host[1:-1]
    return host, int(port)


def is_loopback(host):
    if host == "localhost":
        return True
    try:
        return ipaddress.ip_address(host).is_loopback
    except ValueError:
        return False


async def socks5_connect(socks, target_host, target_port):
    """Open a SOCKS5 CONNECT to target through the proxy; returns (reader, writer) already tunnelled."""
    host = target_host.encode("idna")
    if not 0 < len(host) < 256:
        raise ForwardError("target host name is too long")
    reader, writer = await asyncio.wait_for(asyncio.open_connection(*socks), CONNECT_TIMEOUT)
    try:
        writer.write(b"\x05\x01\x00")
        if await asyncio.wait_for(reader.readexactly(2), CONNECT_TIMEOUT) != b"\x05\x00":
            raise ForwardError("the SOCKS5 proxy wants authentication, which dragond's does not")
        writer.write(b"\x05\x01\x00\x03" + bytes([len(host)]) + host + struct.pack(">H", target_port))
        ver, rep, _, atyp = await asyncio.wait_for(reader.readexactly(4), CONNECT_TIMEOUT)
        if ver != 5:
            raise ForwardError("not a SOCKS5 proxy")
        if rep != 0:
            raise ForwardError("%s:%d: %s" % (target_host, target_port, SOCKS_REPLIES.get(rep, "SOCKS5 error %d" % rep)))
        skip = {1: 4, 4: 16}.get(atyp)
        if skip is None and atyp == 3:
            skip = (await reader.readexactly(1))[0]
        if skip is None:
            raise ForwardError("unexpected SOCKS5 reply")
        await asyncio.wait_for(reader.readexactly(skip + 2), CONNECT_TIMEOUT)
    except BaseException:
        writer.close()
        raise
    return reader, writer


async def _pipe(src, dst):
    try:
        while True:
            chunk = await src.read(65536)
            if not chunk:
                break
            dst.write(chunk)
            await dst.drain()
    except (ConnectionError, OSError, asyncio.IncompleteReadError):
        pass
    finally:
        try:
            if dst.can_write_eof():
                dst.write_eof()
        except (OSError, RuntimeError):
            pass


class Forwarder:
    def __init__(self, listen, target, socks=DEFAULT_SOCKS, allow_nonloopback=False, log=None, direct=False):
        self.listen = split_hostport(listen, "the listen address", True)
        self.target = split_hostport(target, "the target")
        self.socks = split_hostport(socks, "--socks")
        if not allow_nonloopback and not is_loopback(self.listen[0]):
            raise ForwardError("refusing to listen on %s: anything that can reach it gets into the tailnet. "
                               "Use 127.0.0.1, or pass --allow-nonloopback" % self.listen[0])
        self.direct = direct   # dial TARGET straight, not through SOCKS5: a tailnet address on this host -> a loopback service
        self.log = log or (lambda msg: None)
        self.active = 0
        self.server = None

    async def _handle(self, reader, writer):
        if self.active >= MAX_CONNECTIONS:
            writer.close()
            return
        self.active += 1
        up = None
        try:
            try:
                if self.direct:
                    up = await asyncio.wait_for(asyncio.open_connection(*self.target), CONNECT_TIMEOUT)
                else:
                    up = await socks5_connect(self.socks, *self.target)
            except (ForwardError, OSError, asyncio.TimeoutError, asyncio.IncompleteReadError) as e:
                self.log("connect to %s:%d failed: %s" % (self.target[0], self.target[1], e or type(e).__name__))
                return
            await asyncio.gather(_pipe(reader, up[1]), _pipe(up[0], writer))
        finally:
            self.active -= 1
            for w in (writer, up[1] if up else None):
                if w is not None:
                    w.close()

    async def start(self):
        self.server = await asyncio.start_server(self._handle, *self.listen)
        return self.server.sockets[0].getsockname()[1]

    async def serve_forever(self):
        await self.start()
        self.log("forwarding %s:%d -> %s:%d %s" % (self.listen + self.target + (("directly",) if self.direct else ("through SOCKS5 %s:%d" % self.socks,))))
        async with self.server:
            await self.server.serve_forever()


def run(listen, target, socks=DEFAULT_SOCKS, allow_nonloopback=False, log=print, direct=False):
    f = Forwarder(listen, target, socks, allow_nonloopback, log, direct)
    try:
        asyncio.run(f.serve_forever())
    except KeyboardInterrupt:
        pass
    except OSError as e:
        raise ForwardError("cannot listen on %s: %s" % (listen, e.strerror or e))
