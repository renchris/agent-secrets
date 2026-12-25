#!/usr/bin/perl
# lib/run-supervisor.pl — start CMD, stay beside it until it ends, stop the egress proxy, exit with CMD's code.
# lib/store.sh execs this for a `run` with an allowlist, so it keeps run's own pid, terminal and proxy child.
#
#   perl run-supervisor.pl <proxy-pid> CMD [ARG...]
#
# Perl, not a bash `wait` loop: bash without job control never learns that a child was stopped. The signals
# handled here stay blocked except inside sigsuspend, so none is lost between a check and the wait.
use strict;
use warnings;
use Errno;
use POSIX qw(:signal_h :sys_wait_h);

my ($proxy, @cmd) = @ARGV;
die "usage: run-supervisor.pl <proxy-pid> CMD [ARG...]\n" unless @cmd && $proxy =~ /^[1-9][0-9]*\z/;
$0 = 'agent-secrets run';   # the command line belongs to the child's own ps entry

# TERM, HUP, USR1 and USR2 are forwarded. INT and QUIT are not: the terminal already sent them to the whole foreground
# group, and a second INT makes TUIs like claude quit; catching them only keeps this process alive. A signal
# the caller ignored (nohup) stays ignored, here and in the child, as when run becomes the child itself.
my @forward = qw(TERM HUP USR1 USR2);
my %got;
my $mask = POSIX::SigSet->new(SIGTERM, SIGHUP, SIGUSR1, SIGUSR2, SIGINT, SIGQUIT, SIGCHLD, SIGCONT, SIGALRM);
my $before = POSIX::SigSet->new;
sigprocmask(SIG_BLOCK, $mask, $before);
my @caught = grep { ($SIG{$_} || '') ne 'IGNORE' } @forward, qw(INT QUIT);
push @caught, qw(CHLD CONT ALRM);
for my $s (@caught) { $SIG{$s} = sub { $got{$s} = 1 }; }

my $pid = fork;
if (!defined $pid) { warn "agent-secrets: can't start a process: $!\n"; stop_proxy(); exit 1; }
if (!$pid) {
  $SIG{$_} = 'DEFAULT' for @caught;
  sigprocmask(SIG_SETMASK, $before);
  exec { $cmd[0] } @cmd or do { print STDERR "agent-secrets: can't run $cmd[0]: $!\n"; POSIX::_exit(127); };
}

# The proxy leads its own process group; the negative pid takes its per-connection children too.
# Once only: a proxy that was waited for has given its number back, and the system may hand it to another process.
sub stop_proxy { return unless $proxy; kill('TERM', -$proxy) || kill('TERM', $proxy); $proxy = 0; }

my $wait = POSIX::SigSet->new;
my ($timer, $stopped) = (0, 0);
while (1) {
  # Continued. fg continues the whole group, the child too, so give that a moment to arrive: a stop reported
  # after it is a new one. Only a child still in the stop already seen (CONT sent to run alone) needs its own.
  my $continued = delete $got{CONT};
  select(undef, undef, undef, 0.05) if $continued;
  for my $s (@forward) {
    next unless delete $got{$s};
    kill $s, $pid;
    # Only TERM asks for an end: a child that ignores it is killed, not waited on forever. A server that
    # reloads on HUP must live on.
    if ($s eq 'TERM' && !$timer) { $timer = 1; alarm 10; }
  }
  kill 'KILL', $pid if delete $got{ALRM};
  while ((my $w = waitpid(-1, WNOHANG | WUNTRACED)) > 0) {
    if ($w == $proxy && !kill(0, $w)) { kill('TERM', -$proxy); $proxy = 0; }   # it ended; so do its connections
    next if $w != $pid;
    # $? reads a stop as "exited 0", but only an ended child is gone once it was waited for.
    if (kill(0, $pid) || $!{EPERM}) {      # it stopped itself: hand the terminal back
      ($stopped, $continued) = (1, 0);
      kill 'STOP', $$;
      next;
    }
    my $status = $?;
    stop_proxy();
    exit($status & 127 ? 128 + ($status & 127) : $status >> 8);
  }
  if ($continued) { kill 'CONT', $pid if $stopped; $stopped = 0; }
  sigsuspend($wait);
}
