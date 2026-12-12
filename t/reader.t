use strict;
use warnings;
use utf8;
use Encode qw(encode decode);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP qw(decode_json encode_json);
use Test::More;
use lib "$FindBin::Bin/../lib";
use UrxvtAI::Session;

local $ENV{HOME} = tempdir(CLEANUP => 1) . '/home with spaces';
my $reader = "$FindBin::Bin/../sessions";
ok(-x $reader, 'reader is executable');

sub run {
    open my $fh, '-|', $reader, map { encode('UTF-8', $_) } @_ or die $!;
    local $/;
    my $out = <$fh>;
    close $fh or die "reader exited with $?";
    return decode('UTF-8', $out // '');
}

run();
ok(!-e $ENV{HOME}, 'listing empty history creates nothing');
my %opts = (home => $ENV{HOME}, name => 'Разбор сборки', ai => 1);
my $old = UrxvtAI::Session->new(%opts);
$old->event('ai.request', prompt => 'old prompt');
$old->close;
my ($old_id) = $old->path =~ m{([^/]+)$};
my $new = UrxvtAI::Session->new(%opts, terminal => 1);
$new->event('terminal.command', command => 'ssh alice@remote', host => 'local', actor => 'human', command_id => 1);
$new->event('terminal.ssh.attempt', target => 'alice@remote');
$new->event('terminal.ssh.enter', user => 'alice', host => 'remote', origin => 'local');
$new->event('ai.request', chat => 'fix', prompt => 'покажи файлы', body => { hidden => 'private body' });
$new->event('ai.response', chat => 'fix', command => 'ls', body => { hidden => 'private reply' });
$new->event('terminal.command', command => 'ls', host => 'remote', actor => 'ai', command_id => 2);
$new->output("\e[31mline one\e[0m\r\nline two\n\e]52;c;clipboard\a\x{9b}2J\x{202e}end\n");
$new->event('terminal.exit', source => 'ai', command_id => 2, exit => 7);
$new->event('terminal.ssh.leave', host => 'remote', target => 'local');
$new->event('terminal.ssh.end', target => 'alice@remote', exit => 0);
$new->event('terminal.exit', command_id => 3, exit => undef);
$new->event('ai.result', chat => 'fix', exit => undef);
$new->event('ai.response', error => 'request failed');
$new->close;
open my $bad, '>>', $new->path . '/events.jsonl' or die $!;
print $bad '{"unfinished":';
close $bad;

my $list = run();
like($list, qr/\d{4}-\d\d-\d\d.+all.+Разбор сборки/, 'date, mode, name');
like($list, qr/\Q$old_id\E/, 'list includes exact id');
my $timeline = run('Разбор сборки');
like($timeline, qr/line one\nline two\nend\n/, 'multiline output preserved without control codes');
unlike($timeline, qr/old prompt|private|clipboard|\e|\a|\x{9b}|\x{202e}|unfinished/, 'only latest, no raw controls or payload');
like($timeline, qr/human.+ssh alice\@remote.+покажи файлы.+exit 7/s, 'chronological timeline');
like(run($old_id), qr/old prompt/, 'exact id opens older session');
my $commands = run('--commands', 'Разбор сборки');
like($commands, qr/SSH attempt.+SSH enter.+ai.+ls.+exit 7.+SSH leave.+SSH end.+exit 0/s,
    'command sources, exits, SSH transitions');
unlike($commands, qr/line two|покажи файлы|request failed/, 'commands filter');
like($commands, qr/#3 exit unknown/, 'missing terminal exit status');
my $ai = run('Разбор сборки', '--ai');
like($ai, qr/fix.+покажи файлы.+ls.+request failed/s, 'chat timeline and AI errors');
unlike($ai, qr/SSH|line two|exit 7|private/, 'AI filter');
like($ai, qr/\[fix\] AI exit unknown/, 'missing AI exit status');

sub set_start {
    my ($session, $stamp) = @_;
    my $path = $session->path . '/session.json';
    open my $in, '<:raw', $path or die $!;
    my $meta = decode_json(<$in>);
    close $in;
    $meta->{started_at} = $stamp;
    open my $out, '>:raw', $path or die $!;
    print {$out} encode_json($meta), "\n";
    close $out or die $!;
}

set_start($old, '2026-11-01T01:59:59.999999-04:00');
set_start($new, '2026-11-01T01:00:00.000000-05:00');
like(run(), qr/01:00:00.+01:59:59/s, 'clock rollback keeps newest UTC instant first');
like(run($opts{name}), qr/покажи файлы/, 'name lookup uses the same absolute order');
set_start($old, '2026-11-01T11:30:00.000001+05:30');
set_start($new, '2026-11-01T06:00:00.000002Z');
like(run($opts{name}), qr/покажи файлы/, 'compare microseconds after adjusting a half-hour offset');
set_start($old, '2026-11-01T11:30:00.000003+05:30');
like(run($opts{name}), qr/old prompt/, 'one microsecond can change the most recent match');
set_start($old, '2026-11-01T06:00:00');
like(run($old_id), qr/old prompt/, 'older timestamps without offsets remain readable');
done_testing;
