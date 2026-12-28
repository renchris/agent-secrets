#!/usr/bin/env bats
# tests/egress_edges.bats — edge cases of the egress allowlist proxy (lib/egress-proxy.pl).
# These pin CURRENT behaviour, which fails closed: a host spelling the matcher does not recognise is
# refused, never let through. Reading the status line:
#   200  the allowlist passed and the upstream answered
#   502  the allowlist passed, the connect failed (the `.invalid` names here never resolve, RFC 6761):
#        this is how a test proves a name was ADMITTED without any real network
#   403  the allowlist refused the host (or host:port)
#   405  the request line did not parse as a proxy request at all (refused before any rule is read)
# Loopback only. The proxy + upstream lifecycle lives in tests/egress-harness.sh (foreground, self-cleaning).
load test_helper

# Bounded (agsec_bounded, tests/test_helper.bash) and fed no stdin: a wedged probe fails with exit 124
# in seconds rather than stalling a TTY-less gate. The harness's own waits are each 60s at most.
HARNESS() { agsec_bounded 150 bash "$BATS_TEST_DIRNAME/egress-harness.sh" "$@" </dev/null; }

# The real curl (tests/mocks/curl shadows it on the suite's PATH); empty when there is none.
_real_curl() {
  local c
  for c in $(type -ap curl); do case "$c" in */tests/mocks/*) ;; *) printf '%s\n' "$c"; return 0 ;; esac; done
}

# _probe RULES MODE ARG… — write RULES (one per line) to an allowfile, run one harness probe.
_probe() {
  [ -x /usr/bin/perl ] || skip "no /usr/bin/perl"
  local allow="$AGENT_SECRETS_HOME/egress.allow.test"
  printf '%s\n' "$1" >"$allow"; shift
  run HARNESS "$allow" "$@"
}

# ---- host case, trailing dots, IDN -------------------------------------------------------------

@test "host case: rule and request match case-insensitively (ASCII)" {
  _probe 'LocalHost' connect 'LOCALHOST:UPPORT'
  [[ "$output" == *" 200 "* ]] || return 1
  _probe 'localhost' line 'GET HTTP://LOCALHOST:UPPORT/x HTTP/1.1'   # scheme and host, plain-HTTP form
  [[ "$output" == *" 200 "* ]] || return 1
  _probe 'localhost' line 'connect localhost:UPPORT HTTP/1.1'        # the method too
  [[ "$output" == *" 200 "* ]] || return 1
}

@test "trailing dot: an absolute FQDN names the same host, in a rule and in a request" {
  _probe 'localhost' connect 'localhost.:UPPORT'
  [[ "$output" == *" 200 "* ]] || return 1
  _probe 'localhost.' connect 'localhost:UPPORT'
  [[ "$output" == *" 200 "* ]] || return 1
  _probe '*.example.invalid' connect 'a.example.invalid.:443'        # admitted: the name does not resolve
  [[ "$output" == *" 502 "* ]] || return 1
  _probe 'localhost' connect 'localhost..:UPPORT'                    # one dot, not any number
  [[ "$output" == *" 403 "* ]] || return 1
}

@test "wildcard: *.suffix admits subdomains and the bare suffix, never a look-alike" {
  _probe '*.example.invalid' connect 'a.example.invalid:443'
  [[ "$output" == *" 502 "* ]] || return 1                    # admitted (name never resolves)
  _probe '*.example.invalid' connect 'a.b.example.invalid:443'
  [[ "$output" == *" 502 "* ]] || return 1
  _probe '*.example.invalid' connect 'example.invalid:443'    # the apex is admitted too
  [[ "$output" == *" 502 "* ]] || return 1
  _probe '*.example.invalid' connect 'evilexample.invalid:443'
  [[ "$output" == *" 403 "* ]] || return 1
  _probe '*.example.invalid' connect 'example.invalid.evil.invalid:443'
  [[ "$output" == *" 403 "* ]] || return 1
}

@test "IDN: a punycode rule admits the punycode wire form, case-insensitively" {
  _probe 'xn--bcher-kva.invalid' connect 'xn--bcher-kva.invalid:443'
  [[ "$output" == *" 502 "* ]] || return 1
  _probe 'XN--BCHER-KVA.invalid' connect 'xn--bcher-kva.invalid:443'
  [[ "$output" == *" 502 "* ]] || return 1
}

@test "IDN: a Unicode rule never matches the punycode a client actually sends (no IDNA mapping)" {
  # Fail-closed: `bücher.invalid` in egress.allow can never admit `xn--bcher-kva.invalid`, which is what
  # curl/browsers put in CONNECT. Only a byte-identical UTF-8 request line matches it.
  _probe 'bücher.invalid' connect 'xn--bcher-kva.invalid:443'
  [[ "$output" == *" 403 "* ]] || return 1
  _probe 'bücher.invalid' connect 'bücher.invalid:443'
  [[ "$output" == *" 502 "* ]] || return 1
  # lc() folds ASCII only: a non-ASCII capital in the rule does not fold to the request's lower case.
  _probe 'BÜCHER.invalid' connect 'bücher.invalid:443'
  [[ "$output" == *" 403 "* ]] || return 1
}

@test "IDN: a homograph (Cyrillic а) of an allowlisted name is refused" {
  _probe 'example.invalid' connect $'ex\xd0\xb0mple.invalid:443'
  [[ "$output" == *" 403 "* ]] || return 1
}

# ---- IPv4 / IPv6 literals ----------------------------------------------------------------------

@test "IPv4: a literal rule admits only that exact literal, not a name that resolves to it" {
  _probe '127.0.0.1' connect '127.0.0.1:UPPORT'
  [[ "$output" == *" 200 "* ]] || return 1
  _probe '127.0.0.1' connect 'localhost:UPPORT'
  [[ "$output" == *" 403 "* ]] || return 1
  _probe 'localhost' connect '127.0.0.1:UPPORT'               # nor the reverse
  [[ "$output" == *" 403 "* ]] || return 1
}

@test "IPv4: alternate encodings of an allowlisted address are refused (string match, no inet_aton)" {
  local a
  for a in 2130706433 127.1 0x7f.0.0.1 0177.0.0.1 127.000.000.001; do
    _probe '127.0.0.1' connect "$a:UPPORT"
    [[ "$output" == *" 403 "* ]] || { echo "$a: $output"; return 1; }
  done
}

@test "IPv6: a bracketed literal never parses, so it is refused whatever the rule says" {
  # Fail-closed, but IPv6 literals cannot be allowlisted at all: the CONNECT pattern takes the host as
  # [^:]+, so `[::1]:port` is not a proxy request (405), and the plain-HTTP form reads the host as `[`.
  local r
  for r in '[::1]' '::1' '[::1]:UPPORT'; do
    _probe "$r" connect '[::1]:UPPORT'
    [[ "$output" == *" 405 "* ]] || { echo "rule $r: $output"; return 1; }
  done
  _probe '[::1]' line 'GET http://[::1]:UPPORT/ HTTP/1.1'
  [[ "$output" == *" 403 "* ]] || return 1
  _probe '::ffff:127.0.0.1' connect '[::ffff:127.0.0.1]:UPPORT'
  [[ "$output" == *" 405 "* ]] || return 1
}

# ---- ports -------------------------------------------------------------------------------------

@test "ports: a rule without a port admits any port; a malformed authority is not a proxy request" {
  _probe 'localhost' connect 'localhost:UPPORT'
  [[ "$output" == *" 200 "* ]] || return 1
  _probe 'localhost' connect 'localhost:99999'                # admitted; there is no such port
  [[ "$output" == *" 502 "* ]] || return 1
  _probe 'localhost' connect 'localhost:1'                    # admitted; nothing listens there
  [[ "$output" == *" 502 "* ]] || return 1
  _probe 'localhost' line 'GET http://localhost:1/ HTTP/1.1'
  [[ "$output" == *" 502 "* ]] || return 1
  _probe 'localhost' connect 'localhost'                      # no port
  [[ "$output" == *" 405 "* ]] || return 1
  _probe 'localhost' connect 'localhost:UPPORT:9'             # two ports
  [[ "$output" == *" 405 "* ]] || return 1
  _probe 'localhost' connect 'localhost:https'                # a service name, not a number
  [[ "$output" == *" 405 "* ]] || return 1
}

@test "ports: a host:port rule compares numerically (leading zeros) and pins the plain-HTTP default 80" {
  _probe 'localhost:UPPORT' connect 'localhost:0UPPORT'
  [[ "$output" == *" 200 "* ]] || return 1
  _probe 'localhost:443' line 'GET http://localhost/ HTTP/1.1'   # implicit :80 is not :443
  [[ "$output" == *" 403 "* ]] || return 1
  _probe $'localhost:1\nlocalhost:UPPORT' connect 'localhost:UPPORT'   # any matching rule wins
  [[ "$output" == *" 200 "* ]] || return 1
}

@test "authority confusion: the host the proxy checks is the host it connects to" {
  # userinfo before the host is part of the host string, so it never matches a rule…
  _probe 'localhost' connect 'evil.invalid@localhost:UPPORT'
  [[ "$output" == *" 403 "* ]] || return 1
  _probe 'localhost' line 'GET http://evil.invalid@localhost:UPPORT/ HTTP/1.1'
  [[ "$output" == *" 403 "* ]] || return 1
  # …and `host:port@other`, whose host RFC 3986 would call `other`, is refused: its target is no path (CR-02).
  _probe 'localhost' line 'GET http://localhost:UPPORT@evil.invalid/ HTTP/1.1'
  [[ "$output" == *" 400 "* ]] || return 1
}

# ---- redirects to non-listed hosts -------------------------------------------------------------
# The upstream answers /r?<url> with a 302 to <url>. Each redirect points back at the SAME upstream
# under a name or port the allowlist does not carry, so a 200 would mean the second hop got through.

@test "redirect: a plain-HTTP hop to an unlisted host is refused by the proxy (403)" {
  _probe '127.0.0.1:UPPORT' curl -sS -o /dev/null -w '%{http_code}' -L 'http://127.0.0.1:UPPORT/r?http://localhost:UPPORT/final'
  [ "$status" -eq 0 ]
  [ "$output" = 403 ] || { echo "got: $output"; return 1; }
}

@test "redirect: a hop to the allowlisted host on an unlisted port is refused (403)" {
  _probe '127.0.0.1:UPPORT' curl -sS -o /dev/null -w '%{http_code}' -L 'http://127.0.0.1:UPPORT/r?http://127.0.0.1:1/final'
  [ "$status" -eq 0 ]
  [ "$output" = 403 ] || { echo "got: $output"; return 1; }
}

@test "redirect: an HTTPS hop to an unlisted host fails at CONNECT (403), before any TLS" {
  _probe '127.0.0.1:UPPORT' curl -sS -o /dev/null -w '%{http_code}' -L 'http://127.0.0.1:UPPORT/r?https://evil.invalid/x'
  [ "$status" -eq 56 ]                                       # curl: CONNECT tunnel failed
  [[ "$output" == *"403"* ]] || return 1
}

@test "redirect: a hop that stays on the allowlisted host:port is followed (control)" {
  _probe '127.0.0.1:UPPORT' curl -sS -w ' %{http_code}' -L 'http://127.0.0.1:UPPORT/r?http://127.0.0.1:UPPORT/final'
  [ "$status" -eq 0 ]
  [ "$output" = "upstream-ok /final 200" ] || { echo "got: $output"; return 1; }
}

@test "redirect: end to end, a run child following a redirect off the allowlist is refused" {
  [ -x /usr/bin/perl ] || skip "no /usr/bin/perl"
  local curl; curl="$(_real_curl)"; [ -n "$curl" ] || skip "no curl"
  setup_store
  printf '127.0.0.1:UPPORT\n' >"$AGENT_SECRETS_HOME/allow.src"
  # run's own proxy is under test: no ambient proxy to defer to, and --noproxy '' because run keeps
  # loopback off the proxy by design (NO_PROXY=127.0.0.1,localhost).
  run agsec_bounded 150 env -u HTTPS_PROXY -u https_proxy -u AGENT_SECRETS_NO_EGRESS bash "$BATS_TEST_DIRNAME/egress-harness.sh" \
    "$AGENT_SECRETS_HOME/allow.src" exec "$(agsec_config_dir)/egress.allow" \
    bash "$REPO_ROOT/bin/agent-secrets" run -- "$curl" --noproxy '' --max-time 60 -sS -o /dev/null -w 'code=%{http_code}' \
    -L 'http://127.0.0.1:UPPORT/r?http://localhost:UPPORT/final' </dev/null
  [ "$status" -eq 0 ]
  [[ "$output" == *"egress allowlist active"* ]] || return 1   # run's proxy, not the exec fallback
  [[ "$output" == *"code=403"* ]] || return 1
}
