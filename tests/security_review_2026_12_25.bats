#!/usr/bin/env bats
# tests/security_review_2026_12_25.bats — regressions for the review of the combined fixes (findings CR-01 on,
# listed in docs/plans/combined-fixes-2026-12-25.md). Each test failed on the tree the review read. Every value
# is a placeholder; the proxy scenarios are in run_egress_lab.py and use loopback only.
load test_helper
load run_helper

relay() { need_lab; run lab relay "$REPO_ROOT/lib/egress-proxy.pl" "$1"; [ "$status" -eq 0 ] || { echo "$output"; return 1; }; }

@test "CR-01 a NUL in a host name cannot reach a host that no rule names" { relay nul_host; }
@test "CR-02 a plain-HTTP target that is neither a path nor a query is refused" { relay target; }
@test "CR-03 headers that name another host, or carry proxy credentials, do not reach the server" { relay hop_headers; }
@test "CR-04 a plain-HTTP body whose end is not certain is refused" { relay framing; }
