#!/usr/bin/env bats
# tests/run_relay.bats — lib/egress-proxy.pl on its own: which targets a rule matches, and what happens to
# the bytes of slow, large, half-closed and reused connections. Loopback only; see run_egress_lab.py.
load test_helper
load run_helper

setup() { need_lab; REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"; PX="$REPO_ROOT/lib/egress-proxy.pl"; }
teardown() { :; }

relay() { run lab relay "$PX" "$1"; [ "$status" -eq 0 ] || { echo "$output"; return 1; }; }
# Rows are want|rule|target; PORT is a live loopback server's port, \n and \t are the characters.
rules() { run lab rules "$PX"; [ "$status" -eq 0 ] && [ -z "$output" ] || { echo "$output"; return 1; }; }

@test "allow rules match the host they name: any case, ports, wildcards, comments, spaces" {
  rules <<'ROWS'
allow|localhost|localhost:PORT
allow|LocalHost|localhost:PORT
allow|localhost|LOCALHOST:PORT
allow|LOCALHOST:PORT|localhost:PORT
allow|localhost:PORT|localhost:PORT
allow| \tlocalhost \t|localhost:PORT
allow|localhost # why it is here|localhost:PORT
allow|localhost#why|localhost:PORT
allow|localhost\r\n127.0.0.9\r|localhost:PORT
allow|# header\n\nother.invalid\nlocalhost|localhost:PORT
allow|localhost:1\nlocalhost:PORT|localhost:PORT
allow|*.0.0.1|127.0.0.1:PORT
allow|*.0.0.1:PORT|127.0.0.1:PORT
allow|*.127.0.0.1|127.0.0.1:PORT
ROWS
}

@test "allow rules match nothing else: lookalike names, other ports, commented rules, IPv6" {
  rules <<'ROWS'
deny||localhost:PORT
deny|#localhost|localhost:PORT
deny|  # localhost|localhost:PORT
deny|localhost|127.0.0.1:PORT
deny|127.0.0.1|localhost:PORT
deny|localhost:1|localhost:PORT
deny|localhost:PORT|localhost:1
deny|localhost|localhost.evil.invalid:443
deny|localhost|evil-localhost:443
deny|127.0.0.1|127x0.0.1:443
deny|127.0.0.1|1127.0.0.1:443
deny|*.0.0.1|127.0.0.1.invalid:443
deny|*.27.0.0.1|127.0.0.1:PORT
deny|*.example.invalid|badexample.invalid:443
deny|*.example.invalid|example.invalid.evil.invalid:443
deny|*.example.invalid:443|api.example.invalid:80
deny|.*|localhost:PORT
deny|local.*|localhost:PORT
deny|localhost|localhost@evil.invalid:443
deny|::1|127.0.0.1:PORT
ROWS
}

@test "a 24 MB response read slowly arrives whole" { relay download; }
@test "a 24 MB request to a server that reads late arrives whole" { relay upload; }
@test "a trickled request and a slow answer both work, and silent clients block nobody" { relay slow; }
@test "200 connections that reset at once leave the proxy serving" { relay aborts; }

@test "RE-01 a second request on a reused proxy connection is judged by its own host" {
  relay keep_alive
}

@test "RE-01 one plain-HTTP request passes per connection, whole, and an unclear one is refused" {
  relay one_request
}

@test "the server is told the host the allowlist judged, whatever the Host header says" {
  relay host_header
}

@test "RE-02 a client that finishes sending still gets the answer" {
  relay half_close
}

@test "RE-03 both ends sending at once does not stall" {
  relay full_duplex
}

@test "RE-04 a trailing dot in a rule or a target names the same host" {
  rules <<'ROWS'
allow|localhost.|localhost:PORT
allow|localhost|localhost.:PORT
allow|*.0.0.1.|127.0.0.1:PORT
deny|localhost|localhost..:PORT
deny|localhost|localhost.evil.invalid.:443
deny|localhost.:1|localhost.:PORT
ROWS
}
