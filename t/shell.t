use strict;
use warnings;
use FindBin;
use IPC::Open2;
use Test::More;

my ($zsh) = grep { -x } map { "$_/zsh" } split /:/, $ENV{PATH};
plan skip_all => 'zsh is not installed' unless $zsh;

# Exercise real interactive hook dispatch over pipes without startup files.
local %ENV = (
    HOME => '/nonexistent', PATH => '/usr/bin:/bin', SHELL => '/bin/sh', TERM => 'dumb',
    PS1 => '', PS2 => '', PROMPT_EOL_MARK => '', LC_ALL => 'C.UTF-8',
    INTEGRATION => "$FindBin::Bin/../shell.zsh",
);
my $pid = open2(my $out, my $in, $zsh, '-dfis');
print {$in} <<'ZSH';
unsetopt prompt_sp
other_hook() { return 0 }
precmd_functions=(other_hook)
HOST=$'host;\a\033\n'
USER=$'us\ter'
PWD='/путь с пробелами;100%'
source "$INTEGRATION"
source "$INTEGRATION"
(: private-command; exit 42)
true
exit 0
ZSH
close $in;
my $stream = do { local $/; <$out> };
waitpid $pid, 0;
is($?, 0, 'isolated zsh exited normally');

my $osc = "\e]777;ai-assistant;";
my $busy = "${osc}busy\a";
my @codes = $stream =~ /\Q$osc\Eready;(\d+);/g;
is_deeply(\@codes, [0, 0, 42, 0], 'one ready per prompt with the original status');
my $context = qr/[^;\a]+;[^;\a]+;host\?\?\?\?;us\?er;\/путь с пробелами\?100%;local/;
my $ready = qr/\Q$osc\Eready;\d+;$context\a/;
like($stream, qr/\A(?:$ready\Q$busy\E){4}\z/,
    'safe UTF-8 prompt metadata, no commands on redirected stdout');

# Give zsh a real output tty while feeding commands over a pipe, with no
# terminal echo, user startup files, network connection or persistent log.
SKIP: {
    skip 'requires script(1) for a pseudo-terminal', 6 unless -x '/usr/bin/script';
    my $long = ': ' . ('x' x 253) . ('ёж' x 80); # split a UTF-8 code point
    $ENV{ZSH_BIN} = $zsh;
    $ENV{INPUT} = <<'ZSH';
unsetopt prompt_sp
PROMPT='theme> '
source "$INTEGRATION"
LONG_COMMAND
SSH_CONNECTION=simulated
: --token example
URXVT_AI_COMMANDS=0
: private-command
unset SSH_CONNECTION
URXVT_AI_PROMPT=0
exit 0
ZSH
    $ENV{INPUT} =~ s/LONG_COMMAND/$long/;
    my $pipeline = q{printf '%s' "$INPUT" | "$ZSH_BIN" -dfis};
    my @args = $^O eq 'linux' ? ('-qec', $pipeline, '/dev/null')
                              : ('-q', '/dev/null', '/bin/sh', '-c', $pipeline);
    my $child = open2(my $tty, my $stdin, '/usr/bin/script', @args);
    close $stdin;
    my $data = do { local $/; <$tty> };
    waitpid $child, 0;
    is($?, 0, 'zsh ran inside a pseudo-terminal');
    my @frames = $data =~ /\Q$osc\Ecommand;([^\a]*)\a/g;
    my @expected = map { unpack('H*', $_) =~ /.{1,512}/g }
        ($long, 'SSH_CONNECTION=simulated', '[redacted]', 'URXVT_AI_COMMANDS=0');
    is_deeply(\@frames, \@expected, 'chunk bytes, redact credentials and respect opt-out');
    like($data, qr/\Q$expected[2]\E\a\Q$busy\E/, 'busy immediately follows the final chunk');
    my @locations = $data =~ /;(local|ssh)\a/g;
    is_deeply(\@locations, [qw(local local ssh ssh ssh ssh local local)], 'SSH entry and return');
    like($data, qr/;ssh\a\[SSH\] theme> /, 'SSH badge preserves the prompt');
    like($data, qr/;local\a\[local\] theme> .*;local\atheme> /s, 'restore local badge and allow opt-out');
}
done_testing;
