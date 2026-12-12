use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Temp qw(tempdir);
use Encode qw(encode);
use JSON::PP qw(decode_json);
use POSIX ();
use Test::More;
use UrxvtAI::Session;

local $ENV{HOME} = tempdir(CLEANUP => 1);
my $home = $ENV{HOME};

sub read_file {
    open my $fh, '<:raw', $_[0] or die $!;
    local $/;
    return scalar <$fh>;
}
sub events {
    return map { decode_json($_) } split /\n/, read_file("$_[0]/events.jsonl");
}

my $off = UrxvtAI::Session->new(home => $home);
$off->output("ignored\n");
$off->event('ai.request', text => 'ignored');
$off->close;
ok(!$off->path && !-e "$home/.local", 'no storage when disabled');

my %args = (home => $home, name => "  ../Демо test / demo  ", terminal => 1,
            secrets => ['literal.priv+key', undef, '']);
my $log = UrxvtAI::Session->new(%args);
my $dir = $log->path;
like($dir, qr{^\Q$home\E/\.local/state/urxvt-ai/sessions/\d{4}-\d\d-\d\d/[^/]+$},
    'name cannot escape the dated directory');
my $second = UrxvtAI::Session->new(%args);
isnt($second->path, $dir, 'reusing a name creates a fresh session');
$second->close;
my $meta = decode_json(read_file("$dir/session.json"));
is($meta->{name}, '../Демо test / demo', 'Unicode name preserved');
ok($meta->{id} && $meta->{timezone} && !$meta->{ended_at}, 'running session metadata');
like($meta->{started_at}, qr/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d.*[+-]\d\d:\d\d$/, 'ISO start with offset');
is((stat $dir)[2] & 0777, 0700, 'private directory');

$log->event('ai.request', text => 'AI disabled');
$log->event('terminal.input', text => 'hidden password input');
$log->event('terminal.command', actor => 'human', command => 'uname', host => 'srv', scope => 'ssh');
my $display = "\e[31mПривет 🌍\e[0m\r\n\0";
my $octets = encode('UTF-8', $display);
$log->output($_) for split //, $octets;
$log->output('literal.priv');
$log->flush;
$log->output("+key\nAuthorization: Bea");
$log->output("rer headerValue\nSECRET_TOKEN=privateToken\nsk-ant-sampleKey\n");
$log->flush;
like(read_file("$dir/events.jsonl"), qr/terminal\.output/, 'periodic flush publishes output');
$log->output('last partial line');
$log->event('terminal.result', actor => 'system', exit => 0);
$log->output(' before switch');
$log->configure(ai => 1, terminal => 0);
is($log->path, $dir, 'configuration changes keep session identity');
$log->output("output disabled\n");
$log->event('terminal.command', command => 'command disabled');
$log->event('ai.request', actor => 'human', chat => 42,
    request => {password => 'nestedPass', messages => [{content => 'literal.priv+key вопрос'}]});
$log->event('ai.response', actor => 'ai', chat => 42, text => 'answer');
$log->close;
$log->close;

my $raw = read_file("$dir/events.jsonl");
unlike($raw, qr/literal\.priv|\+key|headerValue|privateToken|sampleKey|nestedPass|hidden password|disabled|\e|\0/,
    'sensitive data, disabled streams, raw keys and control bytes excluded');
my @events = events($dir);
is_deeply([map { $_->{seq} } @events], [1 .. @events], 'contiguous chronological sequence');
ok(!(grep { !$_->{timestamp} || $_->{session_id} ne $meta->{id} } @events), 'every event linked');
is_deeply([map { $_->{type} } grep { $_->{type} ne 'terminal.output' } @events],
    [qw(session.start terminal.command terminal.result session.settings ai.request ai.response session.end)],
    'lifecycle, streams and settings changes recorded in order');
my $text = join '', map { $_->{text} } grep { $_->{type} eq 'terminal.output' } @events;
like($text, qr/^\Q$display\E\[redacted\]/, 'split UTF-8 and terminal controls round-trip as data');
like($text, qr/last partial line before switch\z/, 'flush unfinished output before events and settings changes');
is_deeply([@{$events[1]}{qw(actor command host scope)}], [qw(human uname srv ssh)], 'context preserved');
is($events[-3]{request}{messages}[0]{content}, '[redacted] вопрос', 'recursive request redaction');
is_deeply([@{$events[-2]}{qw(actor chat text)}], ['ai', 42, 'answer'], 'chat linkage');
my $ended = decode_json(read_file("$dir/session.json"));
ok($ended->{ended_at} && $ended->{settings}{ai} && !$ended->{settings}{terminal}, 'final metadata');
is((stat "$dir/$_")[2] & 0777, 0600, "private $_") for qw(events.jsonl session.json);

my $full = UrxvtAI::Session->new(home => $home, terminal => 1);
my $long = ('0123456789' x 30000) . "終\n" . ("z\n" x 40000) . 'tail';
$full->output($long);
$full->close;
ok(decode_json(read_file($full->path . '/session.json'))->{name}, 'automatic default name');
my @out = grep { $_->{type} eq 'terminal.output' } events($full->path);
is(join('', map { $_->{text} } @out), $long, 'no truncation even for very long lines');

my $extra = UrxvtAI::Session->new(home => $home, secrets => ['split-secret']);
$extra->configure(terminal => 1);
$extra->output(('x' x (131072 - 4096 - 4)) . 'split-secret' . ('y' x (4096 - 8)));
$extra->output("\n--password 'hidden phrase' --normal disk-test\n");
$extra->configure(ai => 1);
$extra->event('ai.response', actor => 'ai', text => 'visible reply');
my $pid = fork;
die $! unless defined $pid;
unless ($pid) {
    $extra->event('terminal.command', command => 'child event');
    $extra->close;
    POSIX::_exit(0);
}
waitpid $pid, 0;
ok(!decode_json(read_file($extra->path . '/session.json'))->{ended_at}, 'child cannot close parent log');
$extra->output('after fork');
$extra->close;
my $extra_raw = read_file($extra->path . '/events.jsonl');
unlike($extra_raw, qr/spli|t-secret|hidden phrase|child event/, 'forced batch boundaries and fork isolation');
like($extra_raw, qr/--normal disk-test/, 'nonsensitive arguments preserved');
like($extra_raw, qr/visible reply.+after fork/s, 'both streams recorded after enabling AI');
my $toggle = UrxvtAI::Session->new(home => $home, ai => 1, terminal => 1);
$toggle->event('terminal.command', command_id => 1, actor => 'ai');
$toggle->configure(terminal => 0);
$toggle->event('terminal.exit', command_id => 1, exit => 0);
$toggle->configure(terminal => 1);
$toggle->output("new output\n");
$toggle->close;
my ($resumed) = grep { $_->{type} eq 'terminal.output' } events($toggle->path);
ok($resumed && !exists $resumed->{command_id} && !exists $resumed->{source},
    'resuming the stream does not attribute new output to a previous command');
done_testing;
