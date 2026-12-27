#!/usr/bin/perl
# lib/egress-proxy.pl — minimal allowlist HTTP CONNECT proxy in CORE Perl (no CPAN, corporate-safe,
# long-horizon-stable). Started by lib/egress.sh for `agent-secrets run`; binds an ephemeral loopback
# port and permits an outbound connection ONLY to hosts in the allowfile — everything else gets 403.
#
#   perl egress-proxy.pl <portfile> <allowfile> [<parent-pid>]
#     <portfile>  : the bound port is written here (the parent reads it; race-free vs pre-picking).
#     <allowfile> : one rule per line — `host`, `host:port`, or `*.suffix`; blank / #comment ignored.
#     <parent-pid>: the process whose end is ours too (default: whoever is the parent once we have started).
#
# HONEST CEILING (documented in SECURITY.md): this bounds proxy-HONORING clients (curl/git/most SDKs
# via HTTPS_PROXY). It is NOT a kernel jail — a process that ignores the proxy env or opens a raw
# socket bypasses it. agent-secrets pairs it with the in-store canary precisely for that residual case.
use strict;
use warnings;
use IO::Socket::INET;
use IO::Select;
use Errno;

my ($portfile, $allowfile, $parent) = @ARGV;
die "usage: egress-proxy.pl <portfile> <allowfile> [<parent-pid>]\n" unless defined $portfile && defined $allowfile;
$SIG{CHLD} = 'IGNORE';   # auto-reap forked per-connection children
$SIG{PIPE} = 'IGNORE';

my $server = IO::Socket::INET->new(
  LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 64, ReuseAddr => 1, Proto => 'tcp',
) or die "egress-proxy: cannot bind 127.0.0.1: $!\n";

# Publish the chosen port for the parent, then serve (the socket is already listening, so any
# connection the parent triggers after reading the port is queued, not refused).
open(my $pf, '>', $portfile) or die "egress-proxy: cannot write portfile $portfile: $!\n";
print $pf $server->sockport;
close $pf;

# Become our own process-group leader so the parent's reap (`kill -TERM -PID`) sweeps every forked
# per-connection child too, leaving no orphaned relay processes after `run` exits.
eval { setpgrp(0, 0); 1 } or do { };   # best-effort; harmless where setpgrp is unavailable

sub load_rules {
  my @rules;
  open(my $fh, '<', $allowfile) or return @rules;
  while (my $l = <$fh>) {
    $l =~ s/\r?\n$//;
    $l =~ s/#.*//;                 # strip a whole-line OR inline comment (hostnames never contain #)
    $l =~ s/^\s+|\s+$//g;
    next if $l eq '';
    push @rules, lc $l;
  }
  close $fh;
  return @rules;
}

# A (host, port) is allowed if the host equals a rule's host part (or matches a `*.suffix` wildcard)
# AND the port matches: a rule WITH a `:port` constrains to that port; a rule without one allows any port.
sub host_allowed {
  my ($host, $port) = @_;
  return 0 if $host eq '';     # a target of `.` names nothing
  # Only what a host name can hold (bytes over 0x7f: a name sent as raw UTF-8). The resolver takes a C string and
  # stops at a NUL, so `other.host<NUL>.allowed.suffix` matched `*.allowed.suffix` and reached other.host.
  return 0 if $host =~ /[^A-Za-z0-9._\x80-\xff-]/;
  $host = lc $host;
  for my $r (load_rules()) {
    my ($rh, $rp);
    if ($r =~ /^(.+):(\d+)$/) { ($rh, $rp) = ($1, $2); } else { ($rh, $rp) = ($r, undef); }
    $rh =~ s/\.\z//;                # `host.` is the fully spelled form of `host`
    my $host_ok;
    if ($rh =~ /^\*\.(.+)$/) {
      my $suf = $1;
      $host_ok = ($host eq $suf || $host =~ /\.\Q$suf\E$/);
    } else {
      $host_ok = ($host eq $rh);
    }
    next unless $host_ok;
    return 1 if !defined($rp) || !defined($port) || $rp == $port;
  }
  return 0;
}

sub refuse { my ($c, $code, $msg) = @_; print $c "HTTP/1.1 $code $msg\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"; }

# Copy bytes both ways until both sides have ended. An end of input from one side is passed on as just that
# (shutdown of the other's writing half): a client may finish sending and still wait for its answer. Each
# direction has its own buffer and neither socket ever blocks: a write that waited for one peer would stop
# this process reading from it, and two ends that both send before they read would wait for each other.
use constant RELAY_BUF => 262144;   # per direction; a full buffer stops the reads that fill it
use constant HALF_IDLE => 600;      # seconds without a byte before a connection with one side ended is dropped
# The optional filters see each chunk of a direction and return what to pass on; undef drops the connection.
sub relay {
  my ($client, $remote, $to_remote, $to_client) = @_;
  $_->blocking(0) for $client, $remote;
  my @dir = ({ from => $client, to => $remote, buf => '', filter => $to_remote },
             { from => $remote, to => $client, buf => '', filter => $to_client });
  RELAY: while (1) {
    for my $d (@dir) {
      next if $d->{done} || !$d->{ended} || length $d->{buf};
      shutdown($d->{to}, 1);
      $d->{done} = 1;
    }
    my $done = grep { $_->{done} } @dir;
    last if $done == 2;
    my $rd = IO::Select->new(map { $_->{from} } grep { !$_->{ended} && length($_->{buf}) < RELAY_BUF } @dir);
    my $wr = IO::Select->new(map { $_->{to} } grep { length $_->{buf} } @dir);
    my ($r, $w) = IO::Select->select($rd, $wr, undef, $done ? HALF_IDLE : undef);
    last if $done && !$r;             # select returned nothing: one side ended long ago, the other is silent
    for my $d (@dir) {
      if (grep { $_ == $d->{to} } @{ $w || [] }) {
        my $n = syswrite($d->{to}, $d->{buf});
        if (defined $n) { substr($d->{buf}, 0, $n, ''); }
        elsif (!_again()) { ($d->{ended}, $d->{buf}) = (1, ''); }   # nobody left to deliver to
      }
      if (grep { $_ == $d->{from} } @{ $r || [] }) {
        my $n = sysread($d->{from}, my $in, 65536);
        $d->{ended} = 1 if defined $n ? $n == 0 : !_again();
        $in = $d->{filter}->($in) if $n && $d->{filter};
        last RELAY if $n && !defined $in;
        $d->{buf} .= $in if $n;
      }
    }
  }
  close $client; close $remote;
}
sub _again { return $!{EAGAIN} || $!{EWOULDBLOCK} || $!{EINTR}; }

# Write ALL of $data to $sock (syswrite may short-write).
sub _write_all {
  my ($sock, $data) = @_;
  my ($off, $len) = (0, length $data);
  while ($off < $len) {
    my $w = syswrite($sock, $data, $len - $off, $off);
    return if !defined $w;
    $off += $w;
  }
}

# --- one plain-HTTP request per connection ---
# A client may reuse a proxy connection for a request to ANOTHER host. The allowlist is judged on the request
# line, so exactly one request may pass: its body is measured and nothing after it is forwarded, and both ends
# are told the connection closes. A request whose end is not certain is refused, never guessed at.

# HEADERS, AUTHORITY (the judged host), VERSION -> (headers to send upstream, body filter), or () for headers this
# proxy cannot frame.
sub one_request {
  my ($headers, $authority, $version) = @_;
  my (@keep, @length, @coding);
  my %drop = map { $_ => 1 } qw(connection proxy-connection keep-alive upgrade
    proxy-authorization proxy-authenticate);   # the last two are for a proxy, never for the server behind it
  my @lines = split /\r?\n/, $headers;
  for my $l (@lines) {
    # No folded line, no space before the colon, no stray CR or NUL: servers disagree on what those mean.
    return () unless $l =~ /^([!#\$%&'*+.^_`|~0-9A-Za-z-]+):([^\r\0]*)\z/;
    my ($name, $value) = (lc $1, $2);
    $value =~ s/^[ \t]+|[ \t]+\z//g;
    push @length, $value if $name eq 'content-length';
    push @coding, lc $value if $name eq 'transfer-encoding';
    # Headers that Connection names belong to this hop too. The two that frame the body always stay.
    if ($name eq 'connection') { $drop{ lc $_ } = 1 for split /[ \t]*,[ \t]*/, $value; }
  }
  delete @drop{qw(content-length transfer-encoding)};
  # The client's own Host could name another site on the same server, one the allowlist never judged.
  # So could the headers a front-end server uses to tell the next one which host was asked for.
  $drop{$_} = 1 for qw(host forwarded x-forwarded-host x-forwarded-server x-original-host x-host x-http-host-override);
  return () if @length > 1 || @coding > 1 || (@length && @coding);
  return () if @length && $length[0] !~ /^[0-9]{1,15}\z/;
  return () if @coding && ($coding[0] ne 'chunked' || $version eq '1.0');   # 1.0 has no chunks: a server may see no body
  for my $l (@lines) { push @keep, $l unless $drop{ lc((split /:/, $l, 2)[0]) }; }
  return (join('', map { "$_\r\n" } "Host: $authority", @keep, 'Connection: close') . "\r\n",
          @coding ? chunked_body() : sized_body(@length ? $length[0] : 0));
}

# Pass on the first $left bytes and discard the rest.
sub sized_body {
  my ($left) = @_;
  return sub {
    my $out = substr($_[0], 0, $left);
    $left -= length $out;
    return $out;
  };
}

# Pass on a chunked body up to the end of its trailers and discard the rest.
sub chunked_body {
  my ($pending, $state, $left) = ('', 'size', 0);
  return sub {
    my $out = '';
    return $out if $state eq 'end';
    $pending .= $_[0];
    while (length $pending) {
      if ($state eq 'data') {
        my $part = substr($pending, 0, $left, '');
        $left -= length $part;
        $out .= $part;
        $state = 'data-end' unless $left;
        next;
      }
      if ($state eq 'data-end') {          # the CRLF that closes the chunk, and nothing else
        last if $pending eq "\r";
        return undef unless $pending =~ s/^\r\n//;
        $out .= "\r\n";
        $state = 'size';
        next;
      }
      if ($pending !~ s/^([^\n]*)\r\n//) {  # a whole line is needed
        return undef if length($pending) > 8192 || $pending =~ /\n/;
        last;
      }
      my $line = $1;
      return undef if $line =~ /\r/;
      $out .= "$line\r\n";
      if ($state eq 'size') {
        return undef unless $line =~ /^([0-9A-Fa-f]{1,12})[ \t]*(?:;.*)?\z/;
        $left = hex $1;
        if ($left) { $state = 'data'; } else { $state = 'trailer'; }
      } elsif ($line eq '') {
        $state = 'end';
        last;
      }
    }
    return $out;
  };
}

# Tell the client that this connection ends with the answer: put `Connection: close` in the final response head
# (1xx heads before it pass unchanged). Anything that is not an HTTP/1 head passes as it is.
sub closing_response {
  my ($pending, $passing) = ('', 0);
  return sub {
    return $_[0] if $passing;
    $pending .= $_[0];
    my $out = '';
    while (!$passing) {
      my $start = substr($pending, 0, 7);
      if ($start ne substr('HTTP/1.', 0, length $start) || length($pending) > 65536) { $passing = 1; last; }
      last unless $pending =~ s/^(.*?\r?\n)(\r?\n)//s;
      my ($head, $blank) = ($1, $2);
      if ($head !~ m{^HTTP/1\.\d 1\d\d}) {
        $head =~ s/^(?:Connection|Proxy-Connection|Keep-Alive)[ \t]*:.*\n(?:[ \t].*\n)*//mgi;
        $head .= "Connection: close\r\n";
        $passing = 1;
      }
      $out .= $head . $blank;
    }
    if ($passing) { $out .= $pending; $pending = ''; }
    return $out;
  };
}

# Read the FULL request head (request line + headers up to the blank-line terminator) via sysread
# ONLY, returning (head, leftover-bytes). Mixing buffered `<$client>` readline with relay()'s sysread
# strands any body bytes that arrived coalesced with the head in the PerlIO buffer — relay() reads the
# raw fd and never sees them, so a plain-HTTP POST/PUT body is silently dropped and the upstream hangs
# awaiting Content-Length bytes. Returns () on EOF before a complete head, on a runaway (>64KB) head,
# or when no complete head arrives within 30 s (a silent client would otherwise pin a forked child).
sub read_head {
  my ($client) = @_;
  my $buf = '';
  my $complete = eval {
    local $SIG{ALRM} = sub { die "head timeout\n" };
    alarm 30;
    my $ok = 1;
    while ($buf !~ /\r?\n\r?\n/) {
      my $n = sysread($client, $buf, 8192, length $buf);
      if (!defined $n || $n == 0 || length($buf) > 65536) { $ok = 0; last; }
    }
    alarm 0;
    $ok;
  };
  alarm 0;
  return () unless $complete;
  $buf =~ /^(.*?\r?\n\r?\n)(.*)\z/s;
  return ($1, $2);
}

# Connect to the judged host, or undef. The perl that macOS ships returns a socket for a REFUSED connect when a
# Timeout is given, so the client was told 200 for a server that is down: only a socket with a peer counts. A
# port above 65535 would be cut to 16 bits, which is a port nobody asked for.
sub dial {
  my ($host, $port) = @_;
  return undef if $port > 65535;
  my $s = IO::Socket::INET->new(PeerAddr => $host, PeerPort => $port, Proto => 'tcp', Timeout => 10);
  return defined $s && defined $s->connected ? $s : undef;
}

sub handle {
  my ($client) = @_;
  $client->autoflush(1);
  my ($head, $rest) = read_head($client);
  return unless defined $head;
  my ($line) = split /\r?\n/, $head, 2;      # the request line

  # HTTPS tunnel: CONNECT host:port HTTP/x
  if ($line =~ m{^CONNECT\s+([^:\s]+):(\d+)\s+HTTP/}i) {
    my ($host, $rport) = ($1, $2);
    $host =~ s/\.\z//;               # judged AND dialed without it, so it reaches only the host a rule names
    return refuse($client, 403, 'Forbidden') unless host_allowed($host, $rport);
    my $remote = dial($host, $rport)
      or return refuse($client, 502, 'Bad Gateway');
    print $client "HTTP/1.1 200 Connection established\r\n\r\n";
    _write_all($remote, $rest) if length $rest;   # forward any early client data (compliant clients wait for the 200)
    return relay($client, $remote);
  }

  # Plain HTTP proxy: METHOD http://host[:port]/path HTTP/x  (rewritten to origin-form upstream)
  if ($line =~ m{^(\S+)\s+http://([^/:\s]+)(?::(\d+))?(\S*)\s+HTTP/(1\.[01])\s*\z}i) {
    my ($method, $host, $hport, $path, $ver) = ($1, $2, ($3 || 80), $4, $5);
    $host =~ s/\.\z//;
    return refuse($client, 403, 'Forbidden') unless host_allowed($host, $hport);
    # What follows the host is a path or a query. Anything else (`http://allowed:80@other/`) would reach the server
    # as a target that is not one, and a server that forwards requests could read another host in it.
    $path = "/$path" if $path eq '' || $path =~ /^\?/;
    return refuse($client, 400, 'Bad Request') if $path !~ m{^/} || $path =~ /[\x00-\x1f\x7f]/;
    # The headers are everything after the request line. $rest may hold the start of the body, or all of it and
    # the start of another request, so it goes through the body filter like everything read later.
    (my $headers = $head) =~ s/^.*?\r?\n//s;
    $headers =~ s/\r?\n\z//;
    my ($upstream, $body) = one_request($headers, $hport == 80 ? $host : "$host:$hport", $ver);
    return refuse($client, 400, 'Bad Request') unless defined $upstream;
    my $first = $body->($rest);
    return refuse($client, 400, 'Bad Request') unless defined $first;
    my $remote = dial($host, $hport)
      or return refuse($client, 502, 'Bad Gateway');
    $remote->autoflush(1);
    _write_all($remote, "$method $path HTTP/$ver\r\n$upstream$first");
    return relay($client, $remote, $body, closing_response());
  }

  refuse($client, 405, 'Method Not Allowed');   # not a proxy request
}

# Serve only as long as the `run` that started us. Its EXIT trap reaps us on a normal exit, but a SIGKILL
# (OOM, kill -9, a crashed terminal) runs no trap, and as a process-group leader we miss the terminal's
# SIGHUP too, so we would keep serving the allowlist on loopback forever (SR-3). Accept with a 1 s
# timeout and leave once we are reparented: getppid() changes when the parent dies, on every Unix.
# The caller names its pid, because a parent killed while perl was still starting is already gone here.
$parent = getppid() unless defined $parent && $parent =~ /^[1-9][0-9]*\z/;
sub parent_gone { return getppid() != $parent; }
my $listen = IO::Select->new($server);
until (parent_gone()) {
  next unless $listen->can_read(1);
  my $client = $server->accept or next;
  my $pid = fork;
  if (!defined $pid) { close $client; next; }   # fork failed → drop THIS connection, keep the proxy alive
  if ($pid) { close $client; next; }            # parent keeps accepting
  $server->close;          # child
  handle($client);
  exit 0;
}
# Orphaned: sweep our forked relays with us (the same group the parent's reap would have signalled).
$server->close;
$SIG{TERM} = 'IGNORE';
kill 'TERM', -$$ if getpgrp() == $$;
exit 0;
