use strict;
use warnings;
use utf8;
use FindBin;
use File::Temp qw(tempdir);
use Encode qw(encode decode);
use JSON::PP qw(encode_json decode_json);
use Test::More;
use HTTP::Response;
use LWP::UserAgent;

# Load in a per-extension package, as urxvt does. No live display or API.
{
    package urxvt;
    sub OVERLAY_RSTYLE { 0 }
    package TestOverlay;
    sub set { $_[0][$_[2]] = $_[3] }
    package TestTerminal;
    do "$FindBin::Bin/../ai-assistant" or die $@ || $!;
    sub env { +{HOME => $ENV{HOME}, ANTHROPIC_API_KEY => $ENV{ANTHROPIC_API_KEY}} }
    sub bind_action { $_[0]{bound} = $_[1]; 1 }
    sub ncol { $_[0]{cols} || 80 }
    sub nrow { 24 }
    sub special_encode { $_[1] }
    sub overlay { bless [], 'TestOverlay' }
    sub locale_encode { Encode::encode('UTF-8', $_[1]) }
    sub locale_decode { Encode::decode('UTF-8', $_[1]) }
    sub tt_write_user_input { push @{$_[0]{sent}}, $_[1] }
    sub enable { $_[0]{hook} = $_[2] }
    sub disable { delete $_[0]{hook} }
}

local $ENV{HOME} = tempdir(CLEANUP => 1);
local $ENV{ANTHROPIC_API_KEY} = 'private-test-token';
local $ENV{OPENAI_API_KEY};
my $t = bless {sent => []}, 'TestTerminal';
$t->on_init;
is($t->{bound}, 'F12', 'fresh default');
ok(!$t->on_key_press({}, 97, 'a'), 'outside the prompt, ordinary keys pass through');
$t->on_action('activate');
like($t->{overlay}[0], qr/^\[AI .*\]> _$/, 'visible activation');
$t->on_key_press({}, 1, encode('UTF-8', 'покажи!'));
$t->on_key_press({}, 0xff08, "\x7f");
$t->on_tt_paste(encode('UTF-8', "\nфайлы"));
is($t->{input}, 'покажи файлы', 'Unicode, backspace and single-line paste');
$t->on_key_press({state => 4}, 99, "\x03");
ok(!$t->{mode}, 'Ctrl+C cancels');
$t->on_user_command('ai-assistant:activate');
is($t->{mode}, 'input', 'legacy Xresources');
$t->deactivate;

my $cfg = "$t->{dir}/config.json";
File::Path::make_path("$t->{dir}/prompts");
sub put {
    my ($file, $data) = @_;
    open my $fh, '>:raw', $file or die $!;
    print $fh $data;
    close $fh or die $!;
}
for my $broken ('{', '[]', '{"behavior":{"auto_execute":"false"}}') {
    put($cfg, $broken);
    $t->activate;
    like($t->{message}, qr/Invalid config/, 'bad config fails closed');
    $t->deactivate;
}
put($cfg, TestTerminal::read_text("$FindBin::Bin/../config.example.json"));
put("$t->{dir}/prompts/system.txt", '{os} {user_prompt} {previous_output} {command_history}');
$t->activate;
$t->{task} = 'покажи # и {command_history}';
my $request = $t->build_request;
is($request->{model}, 'claude-sonnet-4-6', 'current template model');
unlike($request->{system}, qr/покажи|\|\||\{command_history\}/, 'no task interpolation or stray code in system role');
like($request->{messages}[0]{content}, qr/\Q$t->{task}\E/, 'original user text preserved');
{
    local $t->{task} = q{explain --password 'two words' --token demo-token --api-key "demo-key" --normal report};
    my $prompt = $t->build_request->{messages}[0]{content};
    unlike($prompt, qr/two words|demo-token|demo-key/, 'sensitive arguments never reach the model');
    like($prompt, qr/--normal report/, 'keep nonsecret arguments');
    my $userinfo = 'example:placeholder';
    unlike($t->redact("https://$userinfo\@demo.test/path"), qr/placeholder/, 'URL credentials hidden');
    unlike($t->redact('github_pat_' . 'example'), qr/example/, 'token in free text hidden');
}

my ($wire, $response);
{
    no warnings 'redefine';
    local *LWP::UserAgent::request = sub { $wire = $_[1]; $response };
    my $command = q{printf '%s' '#1'};
    my $reply = sub {
        my ($cmd, $stop) = @_;
        $response = HTTP::Response->new(200, 'OK', [], encode_json({
            content => [{type => 'text', text => $cmd}], stop_reason => $stop // 'end_turn'
        }));
        return $t->call_model($request);
    };
    is($reply->($command)->{command}, $command, 'HTTP 200, quoted # and quotes preserved');
    is($wire->method, 'POST', 'POST');
    is($wire->uri, 'https://api.anthropic.com/v1/messages', 'Anthropic endpoint');
    is($wire->header('x-api-key'), $ENV{ANTHROPIC_API_KEY}, 'key sent in header');
    is_deeply(decode_json($wire->content), $request, 'UTF-8 request');
    unlike($wire->content, qr/private-test-token/, 'no key in payload');
    is($reply->("\x60\x60\x60sh\npwd\n\x60\x60\x60")->{command}, 'pwd', 'one fenced command');
    for my $bad ("pwd\nwhoami", "\e[2Jpwd", "pw\x{202e}d", '', "x" x 2049) {
        ok($reply->($bad)->{error}, 'reject unsafe or malformed response');
    }
    ok($reply->('partial', 'max_tokens')->{error}, 'reject truncated answer');
    $response = HTTP::Response->new(200, 'OK', [], 'not JSON');
    ok($t->call_model($request)->{error}, 'invalid JSON');
    $response = HTTP::Response->new(429, 'error', [], 'private-test-token');
    like($t->call_model($request)->{error}, qr/^HTTP 429\. Rate limit/, 'rate limit');
}

$t->propose('rm -rf /example');
is_deeply($t->{sent}, [], 'no execution on model response');
$t->on_key_press({}, 0xff1b, "\e");
is_deeply($t->{sent}, [], 'Esc discards command');
sub suggest {
    my ($cmd) = @_;
    $t->activate;
    $t->{task} = 'test';
    $t->propose($cmd);
    $t->on_key_press({}, 0xff0d, "\r");
}
suggest('pwd');
is_deeply($t->{sent}, ['pwd'], 'no shell integration means insert only');
my $local = 'ai-assistant;ready;0;Darwin;arm64;mac;user;/local;local';
my $remote = 'ai-assistant;ready;0;Linux;x86_64;server;user;/remote;ssh';
$t->on_osc_seq_perl($local);
$t->on_osc_seq_perl('ai-assistant;busy');
ok(!$t->{shell}, 'forget local context while a program is running');
$t->on_osc_seq_perl($remote);
is($t->system_info->{cwd}, '/remote', 'remote cwd');
suggest('false');
is($t->{sent}[-1], "false\r", 'explicit confirmation on empty zsh line');
$t->on_osc_seq_perl('ai-assistant;busy');
ok(!$t->{hook}, 'output is private by default');
$t->on_osc_seq_perl($remote =~ s/ready;0/ready;7/r);
like($t->history_text, qr/server, exit 7/, 'failed status recorded');
$t->on_osc_seq_perl($local);
is($t->system_info->{host}, 'mac', 'local metadata restored');
$t->on_tt_write("x");
suggest('ls');
is($t->{sent}[-1], 'ls', 'do not submit a partially edited shell line');
put($cfg, '{"behavior":{"auto_execute":false}}');
$t->on_osc_seq_perl($local);
suggest('id');
is($t->{sent}[-1], 'id', 'auto_execute false means insert only');
put($cfg, '{"behavior":{"auto_execute":true,"share_output":true,"log_analysis_lines":2}}');
$t->on_osc_seq_perl($local);
suggest('example');
$t->on_osc_seq_perl('ai-assistant;busy');
$t->{hook}->($t, "first\nok\npassword=hunter2\n");
$t->on_tt_write("private");
ok(!$t->{hook}, 'interactive input stops capture');
$t->on_osc_seq_perl($local);
like($t->history_text, qr/ok\n\[redacted\]/, 'opt-in limited and redacted output');
unlike($t->history_text, qr/hunter2|first|private/, 'no interactive input or old lines');
unlike($t->redact('private-test-token sk-ant-foobar'), qr/private|sk-ant/, 'redact keys');
ok(!-e "$ENV{HOME}/.cache/urxvt-ai/session.log", 'no legacy log when logging is off');
suggest("x$_") for 1..22;
is(scalar @{$t->{history}}, 20, 'history stores 20 commands');
$t->special('clear');
is($t->history_text, '', 'ai:clear clears history');
$t->deactivate;
$t->{cols} = 5;
my $sent = @{$t->{sent}};
suggest('x' x 140);
is(scalar @{$t->{sent}}, $sent, 'cannot approve invisible command suffix');

# The settings, permissions and logger are per terminal. No API calls.
$t->{cols} = 90;
put($cfg, TestTerminal::read_text("$FindBin::Bin/../config.example.json"));
$t->on_start;
my $panel = sub {
    $t->deactivate if $t->{mode};
    $t->activate;
    $t->{input} = 'ai:' . $_[0];
    $t->submit;
};
$panel->('settings');
is($t->{mode}, 'settings', 'open window preferences');
$t->settings_key(0xff0d, "\r");
is($t->{menu_source}, 'models', 'enter opens model selector');
ok((grep { /claude-haiku/ } @{$t->{overlay}}), 'second model in same profile');
$panel->('model openai');
is($t->{config}{api}{protocol}, 'responses', 'switch protocol at runtime');
is($t->get_api_key, undef, 'OpenAI does not inherit Anthropic credential');
$panel->('effort high');
$t->{task} = 'test';
is($t->build_request->{reasoning}{effort}, 'high', 'per-chat reasoning effort');
$panel->('model lmstudio local/тест:2');
is($t->{config}{api}{model}, 'local/тест:2', 'custom model id');
is($t->get_api_key, undef, 'local model without cloud credential');
$panel->('temp 0.35');
is($t->{config}{api}{temperature}, 0.35, 'set temperature');
$panel->('temp 9');
is($t->{config}{api}{temperature}, 0.35, 'invalid options leave working profile intact');
$panel->('model default');
$panel->('budget 2048');
is($t->{config}{api}{thinking_budget}, 2048, 'Claude thinking budget');
$panel->('budget auto');
ok(!exists $t->{config}{api}{thinking_budget}, 'omit optional parameters');
$panel->('session dev-plugin terminal');
my $dir = $t->{log}->path;
{
    my $sample = decode_json(TestTerminal::read_text($cfg));
    for my $key (qw(first-demo-key second-demo-key)) {
        $sample->{profiles}{lmstudio}{api_key} = $key;
        put($cfg, encode_json($sample));
        $panel->('log');
    }
    $t->record_output("first-demo-key second-demo-key\n");
    $t->{log}->flush;
    unlike(TestTerminal::read_text("$dir/events.jsonl"), qr/demo-key/,
        'active recording masks both old and new keys after reload');
}
like($dir, qr/dev-plugin/, 'named terminal session');
is($t->log_mode, 'terminal', 'terminal independent from AI');
$t->record('ai.request', prompt => 'never-log-this');
$t->on_osc_seq_perl($local);
$panel->('access full');
is($t->{access}, 'confirm', 'full access is not enabled by opening warning');
$t->on_key_press({}, 0xff0d, "\r");
is($t->{access}, 'full', 'grant for the active session');
my $other = bless {}, 'TestTerminal';
$other->on_init;
is($other->{access}, 'confirm', 'isolated permissions');
is($other->log_mode, 'off', 'isolated logs');

sub preexec {
    for my $part (@_) {
        $t->on_osc_seq_perl('ai-assistant;command;' . unpack('H*', $part));
    }
    $t->on_osc_seq_perl('ai-assistant;busy');
}
$t->activate;
$t->{task} = 'test';
$t->propose('pwd');
is($t->{sent}[-1], "pwd\r", 'full access submits immediately');
preexec('pwd');
$t->record_output("data\n" x 1500 . "tail-end\n");
$t->on_osc_seq_perl($local);
preexec('ssh -p 2022 user@server');
is($t->{access}, 'confirm', 'revoke auto-run at SSH boundary');
like($t->connection_label, qr/^SSH\? user\@server/, 'pending connection badge');
$t->on_osc_seq_perl($remote);
is($t->connection_label, 'SSH server', 'explicit SSH context');
my $cmd = encode('UTF-8', 'echo привет');
preexec(substr($cmd, 0, 6), substr($cmd, 6));
$t->on_osc_seq_perl($remote);
preexec('exit');
$t->on_osc_seq_perl($local);
is($t->connection_label, 'local mac', 'SSH return restores local');
$panel->('chat alpha on');
is($t->log_mode, 'all', 'new chat may opt in');
$t->record('ai.request', actor => 'human', prompt => 'question');
$t->record('ai.response', actor => 'ai', body => {text => 'answer'});
$panel->('chat beta off');
$t->record('ai.request', prompt => 'not-saved');
is($t->log_mode, 'terminal', 'chat opt-out preserves terminal logging');
is($t->{log}->path, $dir, 'continuous terminal journal');
$panel->('log off');
ok(!$t->{log}, 'stop recording');
my $data = TestTerminal::read_text("$dir/events.jsonl");
my @records = map { decode_json($_) } split /\n/, $data;
my @submitted = grep { $_->{type} eq 'terminal.command' } @records;
is($submitted[0]{actor}, 'ai', 'model author');
is($submitted[2]{actor}, 'human', 'human author');
is($submitted[2]{command}, 'echo привет', 'chunked UTF-8 command');
is_deeply([map { $_->{type} } grep { $_->{type} =~ /terminal\.ssh\./ } @records],
    [qw(terminal.ssh.attempt terminal.ssh.enter terminal.ssh.leave)], 'SSH chronology');
like($data, qr/tail-end/, 'journal retains complete output');
like($data, qr/question/, 'logged prompt');
like($data, qr/answer/, 'logged reply');
unlike($data, qr/never-log-this|not-saved/, 'unlogged chats stay private');
is($records[-1]{type}, 'session.end', 'recording closed');

my @exits = grep { $_->{type} eq 'terminal.exit' } @records;
is_deeply([map { [@{$_}{qw(command_id host exit)}] } @exits], [
    [$submitted[0]{command_id}, 'mac', 0],
    [$submitted[2]{command_id}, 'server', 0],
    [$submitted[3]{command_id}, 'server', undef],
    [$submitted[1]{command_id}, 'mac', 0],
], 'SSH exit closes the remote command before reporting the local client status');

for my $change ('clear', 'model openai', 'reload') {
    $t->deactivate;
    $t->on_tt_write('x');  # Force insert-only, leaving a staged command.
    suggest('pwd');
    ok($t->{staged}, "staged before $change");
    if ($change eq 'reload') {
        my $updated = decode_json(TestTerminal::read_text($cfg));
        $updated->{profiles}{openai}{base_url} = 'https://example.invalid/v1';
        put($cfg, encode_json($updated));
        $t->activate;
    } else {
        $panel->($change);
    }
    preexec('pwd');
    is($t->{active_command}{actor}, 'human', "$change detaches staged AI command");
    $t->on_osc_seq_perl($local);
}

for my $change ('history', 'chat next on', 'model default', 'clear') {
    $panel->('session return all');
    my $path = $t->{log}->path;
    $t->deactivate;
    ++$t->{turn};
    suggest('ssh server');
    preexec('ssh server');
    $t->on_osc_seq_perl($remote);
    $panel->($change);
    $t->deactivate;
    ++$t->{turn};
    suggest('exit');
    preexec('exit');
    $t->on_osc_seq_perl($local =~ s/ready;0/ready;7/r);
    $panel->('log off');
    my @events = map { decode_json($_) } split /\n/, TestTerminal::read_text("$path/events.jsonl");
    my @results = grep { $_->{type} eq 'ai.result' } @events;
    my @expected = ([2, 'server', undef]);
    push @expected, [1, 'mac', 7] if $change eq 'history';
    is_deeply([map { [@{$_}{qw(turn host exit)}] } @results], \@expected,
        "$change reports the local SSH result only if its AI turn still belongs to this chat");
    my @done = grep { $_->{type} eq 'terminal.exit' } @events;
    is_deeply([map { [@{$_}{qw(host chat_id exit)}] } @done],
        [['server', $t->{chat_id}, undef], ['mac', 1, 7]],
        "$change keeps the local SSH status associated with its original chat");
}

$panel->('session background terminal');
my $background = $t->{log}->path;
$t->deactivate;
preexec('sleep 1');
$panel->('chat next');
$t->deactivate;
$t->on_osc_seq_perl($local);
$t->record_output("new prompt\n");
$panel->('log off');
my @background = map { decode_json($_) } split /\n/, TestTerminal::read_text("$background/events.jsonl");
is_deeply([map { [$_->{type}, $_->{chat_id}] }
    grep { $_->{type} =~ /^terminal\.(?:exit|output)$/ } @background],
    [['terminal.exit', 1], ['terminal.output', 2]],
    'a pending command exits in its original chat and the next prompt belongs to the current chat');
done_testing;
