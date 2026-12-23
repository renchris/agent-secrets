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

# TERM and HUP are forwarded. INT and QUIT are not: the terminal already sent them to the whole foreground
# group, and a second INT makes TUIs like claude quit; catching them only keeps this process alive. A signal
# the caller ignored (nohup) stays ignored, here and in the child, as when run becomes the child itself.
my @forward = qw(TERM HUP);
my %got;
my $mask = POSIX::SigSet->new(SIGTERM, SIGHUP, SIGINT, SIGQUIT, SIGCHLD, SIGCONT, SIGALRM);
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
sub stop_proxy { kill('TERM', -$proxy) || kill('TERM', $proxy); }

my $wait = POSIX::SigSet->new;
my $timer = 0;
while (1) {
  # CONT first: `kill -CONT` or fg woke this process, and a child stopped with it must not be left behind
  # (nor be reported below as still stopped).
  if (delete $got{CONT}) { kill 'CONT', $pid; }
  for my $s (@forward) {
    next unless delete $got{$s};
    kill $s, $pid;
    if (!$timer) { $timer = 1; alarm 10; }   # a child that ignores it is killed, not waited on forever
  }
  kill 'KILL', $pid if delete $got{ALRM};
  while ((my $w = waitpid(-1, WNOHANG | WUNTRACED)) > 0) {
    next if $w != $pid;
    # $? reads a stop as "exited 0", but only an ended child is gone once it was waited for.
    if (kill(0, $pid) || $!{EPERM}) { kill 'STOP', $$; next; }   # it stopped itself: hand the terminal back
    my $status = $?;
    stop_proxy();
    exit($status & 127 ? 128 + ($status & 127) : $status >> 8);
  }
  sigsuspend($wait);
}
