#!/usr/bin/env bash
# tests/egress-harness.sh — a richer, self-cleaning egress-proxy harness for egress_edges.bats.
# Starts the allowlist proxy AND a throwaway loopback HTTP upstream, runs ONE probe, prints its result,
# then tears both down on EXIT. Foreground under bats `run` (no lingering background process).
# Not shipped (tests/ is export-ignored). Loopback only: no real network.
#
#   usage: egress-harness.sh <allowfile> connect <authority>     print the proxy's CONNECT status line
#          egress-harness.sh <allowfile> line <request-line>     send a raw request line (+ a blank line),
#                                                                print the proxy's status line
#          egress-harness.sh <allowfile> curl <curl-args…>       run curl through the proxy (proxy env
#                                                                set, NO_PROXY cleared) and print its output
#          egress-harness.sh <allowfile> exec <dest> <cmd…>      start NO proxy: write the allowfile to
#                                                                <dest> and run <cmd> (e.g. `agent-secrets
#                                                                run`, which starts its own proxy from it)
#
# Every literal UPPORT — in the allowfile, the authority, the request line or a curl argument — is
# replaced with the upstream's real port. The upstream answers a request for `/r?<url>` with
# `302 Location: <url>` and anything else with `200` and the body `upstream-ok <path>`, so a redirect
# test can point back at the SAME upstream under a name the allowlist does not carry: a 200 then means
# the proxy wrongly let the second hop through, and a 403 means it refused it.
set -uo pipefail
REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
allow="$1"; mode="$2"; shift 2
proxy_pid=""; up_pid=""; tmp="$(mktemp -d)"
cleanup() {
  # Reaped in here: the bash 3.2 of macOS otherwise prints "Terminated: 15" and the whole command of each one
  # on stderr, behind the probe's result, where a test that compares the whole output reads it.
  {
    [ -n "$up_pid" ] && kill "$up_pid"
    if [ -n "$proxy_pid" ]; then pkill -P "$proxy_pid"; kill "$proxy_pid"; fi
    wait $up_pid $proxy_pid
  } 2>/dev/null
  rm -rf "$tmp"
}
trap cleanup EXIT

_wait_port() {  # $1=file → echo the port once written (≤60s: perl can take seconds to start under load)
  local f="$1" p="" n=0
  while [ "$n" -lt 600 ]; do p="$(cat "$f" 2>/dev/null || true)"; [ -n "$p" ] && break; sleep 0.1; n=$((n + 1)); done
  printf '%s' "$p"
}

# Serial loopback HTTP upstream (one request per connection), bounded by alarm so it can never outlive
# a wedged test.
/usr/bin/perl -MIO::Socket::INET -e '
  alarm 120;
  my $s = IO::Socket::INET->new(LocalAddr=>"127.0.0.1", LocalPort=>0, Listen=>16, ReuseAddr=>1) or die;
  open(my $f, ">", $ARGV[0]); print $f $s->sockport; close $f;
  while (my $c = $s->accept) {
    my $head = "";
    while ($head !~ /\r?\n\r?\n/) { my $n = sysread($c, $head, 4096, length $head); last unless $n; }
    my ($path) = $head =~ m{^\S+\s+(\S+)};
    $path //= "";
    if ($path =~ m{^/r\?(.+)$}) {
      print $c "HTTP/1.1 302 Found\r\nLocation: $1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    } else {
      my $b = "upstream-ok $path";
      print $c "HTTP/1.1 200 OK\r\nContent-Length: " . length($b) . "\r\nConnection: close\r\n\r\n$b";
    }
    close $c;
  }' "$tmp/upport" >/dev/null 2>&1 &
up_pid=$!
up_port="$(_wait_port "$tmp/upport")"
[ -n "$up_port" ] || { echo "UPSTREAM-START-FAILED"; exit 1; }

sed "s/UPPORT/$up_port/g" "$allow" >"$tmp/allow"
if [ "$mode" = exec ]; then
  dest="$1"; shift
  cp "$tmp/allow" "$dest"
  args=()
  for a in "$@"; do args+=("${a//UPPORT/$up_port}"); done
  "${args[@]}"
  exit
fi
/usr/bin/perl "$REPO_ROOT/lib/egress-proxy.pl" "$tmp/pport" "$tmp/allow" >/dev/null 2>&1 &
proxy_pid=$!
port="$(_wait_port "$tmp/pport")"
[ -n "$port" ] || { echo "PROXY-START-FAILED"; exit 1; }

# The suite's PATH puts tests/mocks/curl first; the curl probes need the real one.
real_curl=""
for c in $(type -ap curl); do case "$c" in */tests/mocks/*) ;; *) real_curl="$c"; break ;; esac; done

# One raw request head to the proxy; print the status line it answers with.
_raw() {
  /usr/bin/perl -MIO::Socket::INET -e '
    my ($pp, $req) = @ARGV;
    alarm 60;   # Timeout below bounds only the connect; this bounds the read of the answer too
    my $s = IO::Socket::INET->new(PeerAddr=>"127.0.0.1", PeerPort=>$pp, Proto=>"tcp", Timeout=>60) or exit 3;
    print $s $req;
    my $l = <$s>; $l //= ""; $l =~ s/\r?\n$//; print $l;' "$port" "$1"
}

case "$mode" in
  connect)
    a="${1//UPPORT/$up_port}"
    _raw "CONNECT $a HTTP/1.1"$'\r\n'"Host: $a"$'\r\n\r\n' ;;
  line)
    _raw "${1//UPPORT/$up_port}"$'\r\n'"Host: x"$'\r\n\r\n' ;;
  curl)
    [ -n "$real_curl" ] || { echo "NO-REAL-CURL"; exit 1; }
    args=()
    for a in "$@"; do args+=("${a//UPPORT/$up_port}"); done
    env -u NO_PROXY -u no_proxy -u ALL_PROXY -u all_proxy \
      HTTP_PROXY="http://127.0.0.1:$port" http_proxy="http://127.0.0.1:$port" \
      HTTPS_PROXY="http://127.0.0.1:$port" https_proxy="http://127.0.0.1:$port" \
      "$real_curl" --noproxy '' --max-time 60 "${args[@]}" ;;
  *) echo "egress-harness: unknown mode $mode" >&2; exit 2 ;;
esac
