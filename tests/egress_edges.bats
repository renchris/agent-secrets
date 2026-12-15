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

HARNESS() { bash "$BATS_TEST_DIRNAME/egress-harness.sh" "$@"; }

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

@test "trailing dot: an absolute FQDN is not normalised, so it is refused either way round" {
  # Fail-closed, but a usability gap: `host.` and `host` name the same DNS host, and a client that
  # sends the absolute form (or a rule written with the dot) is refused.
  _probe 'localhost' connect 'localhost.:UPPORT'
  [[ "$output" == *" 403 "* ]] || return 1
  _probe 'localhost.' connect 'localhost:UPPORT'
  [[ "$output" == *" 403 "* ]] || return 1
  _probe '*.example.invalid' connect 'a.example.invalid.:443'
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
