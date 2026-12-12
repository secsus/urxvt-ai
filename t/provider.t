use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use JSON::PP qw(encode_json decode_json);
use HTTP::Response;
use LWP::UserAgent;
use UrxvtAI::Provider;

my ($wire, $ua);
{
    no warnings 'redefine';
    *LWP::UserAgent::request = sub {
        ($ua, $wire) = @_;
        return HTTP::Response->new(200, 'OK');
    };
}
sub send_mock {
    my ($api, $key) = @_;
    my $body = UrxvtAI::Provider::request($api, 'One command', 'найди файл');
    my $res = UrxvtAI::Provider::post($api, $key, $body, 19);
    die 'unexpected response' unless $res->code == 200;
    return decode_json($wire->content);
}
sub parse { UrxvtAI::Provider::parse(@_) }

my $anthropic = {};
my $body = send_mock($anthropic, 'test-key');
is($wire->uri, 'https://api.anthropic.com/v1/messages', 'legacy default');
ok(!defined($anthropic->{base_url}), 'default URL remains implicit for credential selection');
is($wire->header('x-api-key'), 'test-key', 'Anthropic key');
is($wire->header('anthropic-version'), '2023-06-01', 'Anthropic version');
is_deeply($body, {model => 'claude-sonnet-4-6', max_tokens => 1024, system => 'One command',
    messages => [{role => 'user', content => 'найди файл'}]}, 'legacy request omits optional settings');
$body = send_mock({%$anthropic, effort => 'high', max_tokens => 4096, thinking_budget => 2048});
is_deeply($body->{output_config}, {effort => 'high'}, 'Anthropic effort');
is_deeply($body->{thinking}, {type => 'enabled', budget_tokens => 2048}, 'manual thinking budget');
is(parse($anthropic, {stop_reason => 'end_turn', content => [
    {type => 'thinking', thinking => 'private'}, {type => 'text', text => 'pwd'}
]})->{command}, 'pwd', 'only the answer is proposed');

my $openai = {provider => 'openai', model => 'example', temperature => 0, effort => 'low'};
$body = send_mock($openai, 'test-key');
is($wire->uri, 'https://api.openai.com/v1/chat/completions', 'OpenAI chat URL');
is($wire->header('Authorization'), 'Bearer test-key', 'bearer authentication');
ok(!$wire->header('x-api-key') && $wire->content !~ /test-key/, 'no credential in body or other header');
is($ua->max_redirect, 0, 'no redirects');
is($ua->timeout, 19, 'configured timeout');
is_deeply($body, {model => 'example', reasoning_effort => 'low', temperature => 0,
    max_completion_tokens => 1024, store => JSON::PP::false, messages => [
        {role => 'system', content => 'One command'}, {role => 'user', content => 'найди файл'},
    ]}, 'OpenAI chat request, explicit zero temperature');
my $responses = {%$openai, protocol => 'responses'};
$body = send_mock($responses, 'test-key');
is($wire->uri, 'https://api.openai.com/v1/responses', 'Responses URL');
is_deeply($body, {model => 'example', reasoning => {effort => 'low'}, temperature => 0,
    max_output_tokens => 1024, store => JSON::PP::false, instructions => 'One command',
    input => 'найди файл'}, 'Responses request');
my $reply = {status => 'completed', output => [{type => 'reasoning'},
    {type => 'message', role => 'assistant', content => [{type => 'output_text', text => 'uname'}]}]};
is(parse($responses, $reply)->{command}, 'uname', 'Responses final text');
ok(parse($responses, {%$reply, status => 'incomplete'})->{error}, 'incomplete response rejected');

for my $local ([vllm => 8000], [lmstudio => 1234], [ollama => 11434]) {
    my ($provider, $port) = @$local;
    $body = send_mock({provider => $provider, model => 'org/model:tag'});
    is($wire->uri, "http://127.0.0.1:$port/v1/chat/completions", "$provider default");
    ok(!$wire->header('Authorization') && !$wire->header('x-api-key'), 'no dummy credentials');
    is($body->{model}, 'org/model:tag', 'arbitrary model identifier');
    is($body->{max_tokens}, 1024, 'compatible token limit');
}
my $compatible = {provider => 'compatible', model => 'any', base_url => 'https://gateway.test/proxy/v1/'};
send_mock($compatible, 'test-key');
is($wire->uri, 'https://gateway.test/proxy/v1/chat/completions', 'custom prefix');
my $choice = {finish_reason => 'stop', message => {
    content => "\x60\x60\x60sh\npwd\n\x60\x60\x60", reasoning_content => 'private'}};
is(parse($compatible, {choices => [$choice]})->{command}, 'pwd', 'unwrap one code block');
for my $bad ({choices => [$choice, $choice]}, {choices => [{%$choice, finish_reason => 'length'}]},
             {choices => [undef]}, {error => {message => 'private'}}, undef) {
    ok(parse($openai, $bad)->{error}, 'reject malformed or incomplete chat');
}
for my $msg ({refusal => 'refused'}, {tool_calls => [{}]}, {content => 42}, {content => "pwd\nls"},
             {content => "\e[2J"}, {content => "pw\x{202e}d"}, {content => 'x' x 2049}) {
    my $bad = {%$choice, message => {content => 'pwd', %$msg}};
    ok(parse($openai, {choices => [$bad]})->{error}, 'reject non-command output');
}

for my $bad ({provider => 'unknown'}, {protocol => 'chat'}, {model => []}, {max_tokens => 0},
             {temperature => 2.1}, {temperature => 'NaN'}, {effort => 'invalid'},
             {thinking_budget => 512}, {thinking_budget => 1024}, {allow_insecure_http => 'false'},
             {base_url => 'http://private@host.test'}, {base_url => "https://host.test\n"},
             {base_url => 'file:///private'}, {provider => 'compatible', model => 'custom'}) {
    eval { UrxvtAI::Provider::validate($bad) };
    ok($@ && $@ !~ /private/, 'invalid option rejected without exposing values');
}
my $remote = {%$compatible, base_url => 'http://localhost.example.test/v1'};
my $before = $wire;
eval { send_mock($remote, 'test-key') };
ok($@ =~ /HTTPS/ && $@ !~ /test-key/ && $wire == $before, 'block plaintext remote key before transport');
send_mock({%$remote, allow_insecure_http => JSON::PP::true}, 'test-key');
is($wire->header('Authorization'), 'Bearer test-key', 'explicit opt-in');
send_mock({%$compatible, base_url => 'http://[::1]:9000/v1'}, 'test-key');
is($wire->header('Authorization'), 'Bearer test-key', 'loopback key');
done_testing();
