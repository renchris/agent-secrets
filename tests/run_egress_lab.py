#!/usr/bin/env python3
"""Loopback lab for the run_*.bats files: servers, a pseudo-terminal, and egress-proxy clients.

Everything binds or dials 127.0.0.1 only. Every subcommand has its own deadline, so nothing here can hang
a suite. Not shipped (tests/ is export-ignored).

  bound SECS CMD...            run CMD, exit with its code; after SECS kill it and exit 124
  serve PORTFILE HITS [NAME]   HTTP/1.1 keep-alive server; logs "NAME METHOD TARGET Host" per request
  get URL                      fetch URL honoring the proxy environment; prints the body, "HTTP nnn" or "ERR"
  rules PROXY.pl               stdin rows "want|rule|target"; prints each row the proxy judges differently
  relay PROXY.pl SCENARIO      one connection-handling scenario (functions named relay_*)
  tty STEP... -- CMD...        run CMD as a shell's foreground job on a pty (steps: see cmd_tty)
"""
import fcntl, hashlib, http.server, os, pty, re, select, signal, socket, struct, subprocess, sys, tempfile
import termios, threading, time, urllib.error, urllib.request

LIMIT = 40  # seconds, for every scenario


def die(msg):
    print(msg, flush=True)
    os._exit(1)


# ---- processes ------------------------------------------------------------------------------------
def cmd_bound(secs, *cmd):
    p = subprocess.Popen(cmd, start_new_session=True)
    try:
        rc = p.wait(float(secs))
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        p.wait()
        print("lab: still running after %s s" % secs, file=sys.stderr)
        return 124
    return rc if rc >= 0 else 128 - rc


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def server_bind(self):  # the stock one asks DNS for this machine's name
        socket.socket.bind(self.socket, self.server_address)
        self.server_address = self.socket.getsockname()
        self.server_name, self.server_port = self.server_address


def http_server(name, note):
    class H(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def do_GET(self):
            note("%s %s %s %s" % (name, self.command, self.path, self.headers.get("Host")))
            body = ("from:" + name).encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *a):
            pass

    return Server(("127.0.0.1", 0), H)


def cmd_serve(portfile, hits, name="up"):
    def note(line):
        with open(hits, "a") as f:
            f.write(line + "\n")

    s = http_server(name, note)
    signal.alarm(120)  # never outlives a stuck test for long
    with open(portfile + ".tmp", "w") as f:
        f.write(str(s.server_address[1]))
    os.rename(portfile + ".tmp", portfile)
    s.serve_forever()


def cmd_get(url):
    try:
        print(urllib.request.urlopen(url, timeout=15).read().decode())
    except urllib.error.HTTPError as e:
        print("HTTP %d" % e.code)
    except (urllib.error.URLError, OSError) as e:
        print("ERR %s" % e)


# ---- the proxy, driven directly --------------------------------------------------------------------
class Proxy:
    def __init__(self, script, rules):
        self.dir = tempfile.mkdtemp(prefix="agsec-lab.", dir=os.environ.get("BATS_TEST_TMPDIR"))
        self.allow = self.dir + "/allow"
        self.rules(rules)
        self.p = subprocess.Popen(["/usr/bin/perl", script, self.dir + "/port", self.allow],
                                  stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL)
        self.port = None
        end = time.time() + 20
        while time.time() < end and not self.port:
            try:
                self.port = int(open(self.dir + "/port").read() or 0)
            except OSError:
                pass
            time.sleep(0.02)
        if not self.port:
            die("the proxy did not start")

    def rules(self, text):
        with open(self.allow, "w") as f:
            f.write(text + "\n")

    def dial(self):
        s = socket.create_connection(("127.0.0.1", self.port), 15)
        s.settimeout(15)
        return s

    def connect(self, target):
        s = self.dial()
        s.sendall(("CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n" % (target, target)).encode())
        return s, read_head(s)

    def tunnel(self, port):
        s, head = self.connect("127.0.0.1:%d" % port)
        if " 200 " not in head:
            die("no tunnel: %r" % head)
        return s

    def stop(self):
        for kill in (os.killpg, os.kill):
            try:
                kill(self.p.pid, signal.SIGKILL)
            except OSError:
                pass


def read_head(s):
    b = b""
    while b"\r\n\r\n" not in b:
        c = s.recv(1)
        if not c:
            break
        b += c
    return b.decode("latin-1")


def read_all(s):
    out = []
    while True:
        c = s.recv(65536)
        if not c:
            return b"".join(out)
        out.append(c)


def upstream(fn, rcvbuf=0):
    """A raw TCP server on loopback; fn(conn) runs in a thread per connection."""
    ls = socket.socket()
    if rcvbuf:
        ls.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, rcvbuf)
    ls.bind(("127.0.0.1", 0))
    ls.listen(64)

    def one(c):
        try:
            fn(c)
        except OSError:
            pass
        c.close()

    def loop():
        while True:
            c, _ = ls.accept()
            c.settimeout(30)
            threading.Thread(target=one, args=(c,), daemon=True).start()

    threading.Thread(target=loop, daemon=True).start()
    return ls.getsockname()[1]


def cmd_rules(script):
    port = upstream(lambda c: None)
    px = Proxy(script, "")
    bad = 0
    try:
        for row in sys.stdin.read().splitlines():
            if not row.strip():
                continue
            want, rule, target = [x.replace("PORT", str(port)) for x in row.split("|")]
            px.rules(rule.replace("\\n", "\n").replace("\\r", "\r").replace("\\t", "\t"))
            s, head = px.connect(target)
            s.close()
            got = {"200": "allow", "403": "deny"}.get((head.split(" ") + ["", ""])[1], repr(head[:40]))
            if got != want:
                bad = 1
                print("rule %r, target %r: want %s, got %s" % (rule, target, want, got))
    finally:
        px.stop()
    return bad


BIG = os.urandom(1 << 20) * 24  # 24 MB: far past every socket buffer on the path


def sha(b):
    return hashlib.sha256(b).hexdigest()


def relay_download(px):
    "A large response, read slowly at first, arrives whole."
    s = px.tunnel(upstream(lambda c: c.sendall(BIG)))
    time.sleep(1)
    got = read_all(s)
    return None if sha(got) == sha(BIG) else "got %d of %d bytes" % (len(got), len(BIG))


def relay_upload(px):
    "A large request body to a server that starts reading late arrives whole."
    def serve(c):
        time.sleep(1)
        h, n = hashlib.sha256(), 0
        while n < len(BIG):
            b = c.recv(65536)
            if not b:
                break
            h.update(b)
            n += len(b)
        c.sendall(h.hexdigest().encode())

    s = px.tunnel(upstream(serve))
    s.sendall(BIG)
    got = read_all(s).decode()
    return None if got == sha(BIG) else "server saw a different body (%r)" % got[:12]


def relay_full_duplex(px):
    "Both ends send a lot at once; the server reads only after it has written."
    def serve(c):
        c.sendall(BIG)
        n = 0
        while n < len(BIG):
            b = c.recv(65536)
            if not b:
                break
            n += len(b)
        c.sendall(b"%010d" % n)

    port = upstream(serve, rcvbuf=16384)

    def talk(s):
        got = []

        def send():
            try:
                s.sendall(BIG)
            except OSError:
                pass
        t = threading.Thread(target=send, daemon=True)
        t.start()
        try:
            got.append(read_all(s))
        except OSError as e:
            return "stalled: %s" % e
        return None if got[0] == BIG + b"%010d" % len(BIG) else "got %d bytes" % len(got[0])

    direct = socket.create_connection(("127.0.0.1", port), 15)
    if talk(direct) is not None:
        return "the lab's own direct connection failed"
    s = px.tunnel(port)
    s.settimeout(8)
    return talk(s)


def relay_half_close(px):
    "The client says it is done sending; the server's answer must still come back."
    def serve(c):
        body = read_all(c)
        time.sleep(0.3)
        c.sendall(b"answer to " + body)

    s = px.tunnel(upstream(serve))
    s.sendall(b"question")
    s.shutdown(socket.SHUT_WR)
    got = read_all(s)
    return None if got == b"answer to question" else "got %r" % got


def relay_slow(px):
    "A request head that trickles in and a server that thinks for 3 s both work, and block nobody else."
    def serve(c):
        read_head(c)
        time.sleep(3)
        c.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")

    port = upstream(serve)
    silent = [px.dial() for _ in range(5)]  # connected, never say a word
    s = px.dial()
    head = b"GET http://127.0.0.1:%d/ HTTP/1.1\r\nHost: x\r\n\r\n" % port
    for i in range(0, len(head), 8):
        s.sendall(head[i:i + 8])
        time.sleep(0.05)
    t = time.time()
    quick, answer = px.connect("denied.invalid:443")
    if " 403 " not in answer or time.time() - t > 2:
        return "another client waited %.1f s for %r" % (time.time() - t, answer)
    got = read_all(s)
    del silent
    return None if got.endswith(b"\r\n\r\nok") else "got %r" % got


def relay_aborts(px):
    "200 clients that reset at once leave the proxy serving."
    for _ in range(200):
        s = px.dial()
        s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
        s.close()
    s = px.tunnel(upstream(lambda c: c.sendall(b"alive")))
    got = read_all(s)
    return None if got == b"alive" else "got %r" % got


def relay_keep_alive(px):
    "Two plain-HTTP requests on one proxy connection: each must be judged and routed by its own host."
    hits = []
    srv = [http_server(n, hits.append) for n in ("one", "two")]
    for x in srv:
        threading.Thread(target=x.serve_forever, daemon=True).start()
    one, two = ["127.0.0.1:%d" % x.server_address[1] for x in srv]
    px.rules(one)
    s = px.dial()
    s.sendall(("GET http://%s/a HTTP/1.1\r\nHost: %s\r\n\r\n" % (one, one)).encode())
    head = read_head(s)
    if " 200 " not in head or s.recv(8, socket.MSG_WAITALL) != b"from:one":
        return "the first request failed: %r" % head
    try:
        s.sendall(("GET http://%s/token HTTP/1.1\r\nHost: %s\r\n\r\n" % (two, two)).encode())
        head = read_head(s)
    except OSError:
        head = ""  # closing after one request is a correct answer too: the client redials
    leaked = [h for h in hits if "/token" in h]
    return "the request for denied host %s went to %s" % (two, leaked) if leaked else None


def relay_one_request(px):
    "What the server receives is the first request and its whole body, however the bytes are split; no more."
    got = []

    def serve(c):  # answers after 1 s, and holds the connection open like a server that ignores the close
        c.settimeout(1)
        b = b""
        try:
            while True:
                more = c.recv(65536)
                if not more:
                    break
                b += more
        except OSError:
            pass
        got.append(b)
        c.sendall(b"HTTP/1.1 103 Early Hints\r\n\r\nHTTP/1.1 200 OK\r\nConnection: keep-alive\r\n"
                  b"Content-Length: 2\r\n\r\nok")
        time.sleep(2)

    port = upstream(serve)
    url = b"http://127.0.0.1:%d" % port
    second = b"GET http://denied.invalid/token HTTP/1.1\r\nX-Secret: made-up\r\n\r\n"
    chunks = b"5;x=y\r\nhello\r\nA\r\n0123456789\r\n0\r\nTrailer: t\r\n\r\n"
    good = [(b"", b""), (b"Content-Length: 5\r\n", b"hello"), (b"Transfer-Encoding: chunked\r\n", chunks),
            (b"Content-Length: 200000\r\n", b"z" * 200000)]
    bad = [b"Content-Length: 1\r\nTransfer-Encoding: chunked\r\n", b"Content-Length: 1\r\nContent-Length: 2\r\n",
           b"Content-Length: +1\r\n", b"Content-Length : 1\r\n", b"X: a\r\n Content-Length: 1\r\n",
           b"Transfer-Encoding: gzip, chunked\r\n", b"X: a\rContent-Length: 1\r\n"]
    for headers, body in good:
        for step in (1 << 20, 7):
            if step == 7 and len(body) > 1000:
                continue
            s = px.dial()
            head = b"POST " + url + b"/p HTTP/1.1\r\nHost: h\r\nConnection: keep-alive, X-Hop\r\nX-Hop: 1\r\n" + headers + b"\r\n"
            data = head + body + second
            for i in range(0, len(data), step):
                s.sendall(data[i:i + step])
                if step == 7:
                    time.sleep(0.002)
            first, final = read_head(s), read_head(s)
            if " 103 " not in first or "close" in first:
                return "%r: the interim answer became %r" % (headers, first)
            if "Connection: close" not in final or "keep-alive" in final or s.recv(2, socket.MSG_WAITALL) != b"ok":
                return "%r: the client is not told that the connection closes: %r" % (headers, final)
            s.close()
            want = b"POST /p HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n" % port + headers + b"Connection: close\r\n\r\n" + body
            if got[-1] != want:
                return "%r in steps of %d: the server got %r" % (headers, step, got[-1][:300])
    seen = len(got)
    for headers in bad:
        s = px.dial()
        s.sendall(b"POST " + url + b"/p HTTP/1.1\r\n" + headers + b"\r\n")
        answer = read_head(s)
        if " 400 " not in answer:
            return "%r was not refused: %r" % (headers, answer)
    s = px.dial()
    s.sendall(b"POST " + url + b"/p HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n" + second)
    if " 400 " not in read_head(s):
        return "a malformed chunk was not refused"
    return None if len(got) == seen else "a refused request reached the server"


def relay_host_header(px):
    "The server is told the host that was judged, not another one the client put in its Host header."
    got = []

    def serve(c):
        got.append(read_head(c))
        c.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")

    port = upstream(serve)
    for hosts in (b"Host: other.invalid\r\n", b"Host: 127.0.0.1\r\nHOST: other.invalid\r\n", b""):
        s = px.dial()
        s.sendall(b"GET http://127.0.0.1:%d/ HTTP/1.1\r\n%s\r\n" % (port, hosts))
        read_all(s)
        seen = [x.lower() for x in got[-1].split("\r\n") if x.lower().startswith("host:")]
        if seen != ["host: 127.0.0.1:%d" % port]:
            return "with %r the server saw %r" % (hosts, seen)
    return None


def _raw(px, request):
    """Send one raw request, return (status code, what a waiting reader got)."""
    s = px.dial()
    s.sendall(request)
    answer = read_all(s)
    s.close()
    return answer.split(b" ")[1:2], answer


def _recorder(got):
    def serve(c):
        got.append(read_head(c))
        c.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
    return upstream(serve)


def relay_nul_host(px):
    "A NUL ends the name for the resolver, not for the rule: 127.0.0.1<NUL>.allowed.invalid must reach nothing."
    got = []
    port = _recorder(got)
    px.rules("*.allowed.invalid")
    for req in (b"CONNECT 127.0.0.1\0.allowed.invalid:%d HTTP/1.1\r\n\r\nGET / HTTP/1.1\r\n\r\n",
                b"GET http://127.0.0.1\0.allowed.invalid:%d/ HTTP/1.1\r\n\r\n"):
        code, answer = _raw(px, req % port)
        if code != [b"403"] or got:
            return "%r was let through: %r" % (req, answer[:60])
    return None


def relay_target(px):
    "The server gets a path. What is neither a path nor a query is refused before any connection."
    got = []
    port = _recorder(got)
    for tail in (b"@denied.invalid/", b":1@denied.invalid/", b"/a\0b"):
        code, answer = _raw(px, b"GET http://127.0.0.1:%d%s HTTP/1.1\r\n\r\n" % (port, tail))
        if code != [b"400"] or got:
            return "target %r: %r, the server saw %r" % (tail, answer[:60], got)
    for tail, want in ((b"", "/"), (b"?q=1", "/?q=1"), (b"/p@x:1?q", "/p@x:1?q")):
        _raw(px, b"GET http://127.0.0.1:%d%s HTTP/1.1\r\n\r\n" % (port, tail))
        if not got or got[-1].split(" ")[1] != want:
            return "target %r became %r" % (tail, got[-1:])
    return None


def relay_hop_headers(px):
    "Headers that name another host, or that carry a proxy's credentials, stop here; the others pass."
    got = []
    port = _recorder(got)
    stop = ("Forwarded: host=denied.invalid", "X-Forwarded-Host: denied.invalid", "X-Forwarded-Server: denied.invalid",
            "X-Host: denied.invalid", "X-Original-Host: denied.invalid", "X-HTTP-Host-Override: denied.invalid",
            "Proxy-Authorization: Basic cGxhY2Vob2xkZXI=")
    head = "GET http://127.0.0.1:%d/ HTTP/1.1\r\nAuthorization: placeholder\r\n%s\r\n\r\n" % (port, "\r\n".join(stop))
    _raw(px, head.encode())
    lines = got[-1].split("\r\n")
    left = [x for x in stop if x in lines]
    if left or "Authorization: placeholder" not in lines:
        return "the server got %r" % lines
    return None


def relay_framing(px):
    "A body whose end a server could see elsewhere is refused: a chunk without its CRLF, chunks in HTTP/1.0."
    got = []
    port = _recorder(got)
    url = b"POST http://127.0.0.1:%d/ HTTP/" % port
    te = b"\r\nTransfer-Encoding: chunked\r\n\r\n"
    for req in (b"1.1" + te + b"1\r\nAXX0\r\n\r\n", b"1.1" + te + b"1\r\nA\n0\r\n\r\n", b"1.0" + te + b"1\r\nA\r\n0\r\n\r\n",
                b"9.x\r\n\r\n", b"1.1 HTTP/1.1 x\r\n\r\n"):
        code, answer = _raw(px, url + req)
        if code not in ([b"400"], [b"405"]) or got:
            return "%r was let through: %r" % (req, answer[:60])
    return None


def cmd_relay(script, name):
    px = Proxy(script, "127.0.0.1")
    result = ["still running after %d s" % LIMIT]

    def work():
        try:
            result[0] = globals()["relay_" + name](px)
        except Exception as e:  # noqa: BLE001  (a scenario failure is a result to print)
            result[0] = "%s: %s" % (type(e).__name__, e)

    t = threading.Thread(target=work, daemon=True)
    t.start()
    t.join(LIMIT)
    px.stop()
    if result[0]:
        die("%s: %s" % (name, result[0]))
    print("ok", flush=True)
    os._exit(0)


# ---- a terminal ------------------------------------------------------------------------------------
def cmd_tty(*argv):
    """CMD runs as the foreground job of a one-job shell on a 37x111 pty. Steps, in order:
    expect:TEXT  send:KEYS (\\xNN escapes)  size:RxC  stopped (the job stopped)  fg (continue it)
    idle:FILE (FILE stops growing, or "[still running]" is printed)
    Prints what the terminal showed, then EXIT n, or TIMEOUT and what it was waiting for."""
    cut = argv.index("--")
    steps, cmd = argv[:cut], argv[cut + 1:]
    ev_r, ev_w = os.pipe()    # shell → us: S stopped, X<code> exited
    fg_r, fg_w = os.pipe()    # us → shell: continue the job
    pid, fd = pty.fork()
    if pid == 0:
        signal.signal(signal.SIGTTOU, signal.SIG_IGN)
        fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", 37, 111, 0, 0))
        job = os.fork()
        if job == 0:
            os.setpgid(0, 0)
            os.tcsetpgrp(0, os.getpid())
            for s in (signal.SIGTTOU, signal.SIGPIPE):
                signal.signal(s, signal.SIG_DFL)
            for f in (ev_r, ev_w, fg_r, fg_w):
                os.close(f)
            os.execvp(cmd[0], cmd)
        while True:
            _, st = os.waitpid(job, os.WUNTRACED)
            if os.WIFSTOPPED(st):
                os.tcsetpgrp(0, os.getpid())
                os.write(ev_w, b"S")
                os.read(fg_r, 1)
                os.tcsetpgrp(0, job)
                os.killpg(job, signal.SIGCONT)
                continue
            code = os.WEXITSTATUS(st) if os.WIFEXITED(st) else 128 + os.WTERMSIG(st)
            os.write(ev_w, b"X%d;" % code)
            os.read(fg_r, 1)  # keep the terminal open until its output is read
            os._exit(0)
    out, ev, end = "", "", time.time() + LIMIT

    def pump(done, what):
        nonlocal out, ev
        while not done():
            if time.time() > end:
                print("%s\nTIMEOUT waiting for %s" % (out.replace("\r", ""), what))
                # The job's own group, then the shell: nothing is left behind.
                try:
                    os.killpg(os.tcgetpgrp(fd), signal.SIGKILL)
                except OSError:
                    pass
                os.kill(pid, signal.SIGKILL)
                sys.exit(1)
            r, _, _ = select.select([fd, ev_r], [], [], 0.2)
            if ev_r in r:
                ev += os.read(ev_r, 64).decode()
            if fd in r:
                out += os.read(fd, 65536).decode("utf-8", "replace")

    seen = 0
    for step in steps:
        op, _, arg = step.partition(":")
        if op == "expect":
            pump(lambda: arg in out[seen:] or "X" in ev, step)
            if arg not in out[seen:]:
                break  # it exited first; the output below says so
            seen = out.index(arg, seen) + len(arg)
        elif op == "send":
            os.write(fd, arg.encode().decode("unicode_escape").encode("latin-1"))
        elif op == "size":
            r, c = arg.split("x")
            fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", int(r), int(c), 0, 0))
        elif op == "stopped":
            pump(lambda: "S" in ev or "X" in ev, step)
            if "S" in ev:
                out += "[stopped]"
                ev = ev.replace("S", "", 1)
        elif op == "idle":
            time.sleep(0.5)
            size = os.path.getsize(arg)
            time.sleep(1)
            out += "[idle]" if os.path.getsize(arg) == size else "[still running]"
        elif op == "fg":
            os.write(fg_w, b"c")
        else:
            die("unknown step " + step)
    pump(lambda: re.search(r"X\d+;", ev), "the exit")
    while select.select([fd], [], [], 0.3)[0]:
        try:
            out += os.read(fd, 65536).decode("utf-8", "replace")
        except OSError:
            break
    os.write(fg_w, b"q")
    print("%s\nEXIT %s" % (out.replace("\r", ""), re.search(r"X(\d+);", ev).group(1)))
    return 0


if __name__ == "__main__":
    sys.exit(globals()["cmd_" + sys.argv[1]](*sys.argv[2:]))
