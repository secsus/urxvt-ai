use strict;
use warnings;
use utf8;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use UrxvtAI::Provider;
use JSON::PP qw(encode_json decode_json);
use POSIX ();

plan skip_all => 'HTTP::Daemon required for HTTP integration tests'
    unless eval { require HTTP::Daemon; require HTTP::Response; 1 };
local %ENV = (PATH => '/usr/bin:/bin', HOME => '/nonexistent');
my $server = HTTP::Daemon->new(LocalAddr => '127.0.0.1', LocalPort => 0) or die $!;
my $url = 'http://127.0.0.1:' . $server->sockport . '/v1';
my @profiles = (
    [anthropic => 'messages', '/v1/messages', {stop_reason => 'end_turn', content => [{type => 'text', text => 'pwd'}]}],
    [openai => 'responses', '/v1/responses', {status => 'completed', output => [
        {type => 'message', content => [{type => 'output_text', text => 'pwd'}]}]}],
    map { [$_, 'chat', '/v1/chat/completions', {choices => [
        {finish_reason => 'stop', message => {role => 'assistant', content => 'pwd'}}]}] }
        qw(openai vllm lmstudio ollama compatible)
);
my $pid = fork;
die $! unless defined $pid;
unless ($pid) {
    alarm 15;
    for my $case (@profiles) {
        my ($provider, $protocol, $path, $reply) = @$case;
        my $c = $server->accept or POSIX::_exit(1);
        my $r = $c->get_request or POSIX::_exit(2);
        my $body = decode_json($r->content);
        my $text = $body->{input} // $body->{messages}[-1]{content};
        my $key = $r->header('x-api-key') || $r->header('Authorization') || '';
        my $expected = $provider eq 'anthropic' ? 'fake' : $provider eq 'openai' ? 'Bearer fake' : '';
        my $correct = $r->method eq 'POST' && $r->uri->path eq $path && $key eq $expected
            && $body->{model} eq 'org/test:1' && $text eq 'проверка';
        $c->send_response(HTTP::Response->new($correct ? 200 : 400, 'Test',
            ['Content-Type' => 'application/json'], encode_json($reply)));
        $c->close;
    }
    POSIX::_exit(0);
}
close $server;
for my $case (@profiles) {
    my ($provider, $protocol) = @$case;
    my $api = {provider => $provider, model => 'org/test:1', base_url => $url, protocol => $protocol};
    my $key = $provider =~ /^(?:openai|anthropic)$/ ? 'fake' : undef;
    my $body = UrxvtAI::Provider::request($api, 'system', 'проверка');
    my $res = UrxvtAI::Provider::post($api, $key, $body, 3);
    is($res->code, 200, "$provider / $protocol: HTTP path, method, UTF-8 and credentials");
    my $parsed = UrxvtAI::Provider::parse($api, eval {decode_json($res->content)});
    is($parsed->{command}, 'pwd', "$provider / $protocol: parsed response");
}
waitpid $pid, 0;
is($?, 0, 'test HTTP server terminated');
done_testing;
