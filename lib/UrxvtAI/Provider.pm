package UrxvtAI::Provider;
use strict;
use warnings;
use JSON::PP qw(encode_json);

my %base = (
    anthropic  => 'https://api.anthropic.com/v1',
    openai     => 'https://api.openai.com/v1',
    compatible => undef,  # No implicit destination for a custom service.
    vllm       => 'http://127.0.0.1:8000/v1',
    lmstudio   => 'http://127.0.0.1:1234/v1',
    ollama     => 'http://127.0.0.1:11434/v1',
);
my %path = (messages => 'messages', chat => 'chat/completions', responses => 'responses');

sub validate {
    my ($api) = @_;
    die "Invalid API settings\n" unless ref($api) eq 'HASH';
    my $provider = $api->{provider} //= 'anthropic';
    die "Unknown provider\n" unless exists $base{$provider};
    my $claude = $provider eq 'anthropic';
    my $protocol = $api->{protocol} //= $claude ? 'messages' : 'chat';
    die "Invalid protocol for provider\n"
        unless $claude ? $protocol eq 'messages' : $protocol =~ /\A(?:chat|responses)\z/;

    $api->{model} //= 'claude-sonnet-4-6' if $claude;
    my $model = $api->{model};
    die "Invalid model\n" unless defined $model && !ref($model) && $model =~ /\S/
        && $model !~ /[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/;
    my $limit = $api->{max_tokens} //= 1024;
    die "Invalid max_tokens\n" if ref($limit) || $limit !~ /\A[1-9][0-9]{0,6}\z/;
    if (defined(my $t = $api->{temperature})) {
        die "Invalid temperature\n" if ref($t) || $t !~ /\A[0-9]+(?:\.[0-9]+)?(?:e[+-]?[0-9]+)?\z/i
            || $t > ($claude ? 1 : 2);
    }
    if (defined(my $effort = $api->{effort})) {
        die "Invalid effort\n" unless $effort =~ /\A(?:low|medium|high|xhigh|max)\z/
            || (!$claude && $effort =~ /\A(?:none|minimal)\z/);
    }
    if (defined(my $budget = $api->{thinking_budget})) {
        die "thinking_budget requires Anthropic and 1024 <= budget < max_tokens\n"
            unless $claude && !ref($budget) && $budget =~ /\A[1-9][0-9]{3,6}\z/
            && $budget >= 1024 && $budget < $limit;
        die "Omit temperature or use 1 with thinking_budget\n"
            if defined $api->{temperature} && $api->{temperature} != 1;
    }

    # Config::key_env distinguishes explicit endpoints from provider defaults.
    my $url = $api->{base_url} // $base{$provider};
    die "Invalid or missing base_url\n" unless defined $url
        && $url =~ m{\Ahttps?://(?:[a-z0-9_][a-z0-9_.-]*|\[[0-9a-f:.]+\])(?::([0-9]{1,5}))?(?:/[^\s\\?#\p{Cc}]*)?\z}i
        && (!defined($1) || ($1 > 0 && $1 <= 65535));
    die "allow_insecure_http must be boolean\n"
        if exists $api->{allow_insecure_http} && !JSON::PP::is_bool($api->{allow_insecure_http});
    return $api;
}

sub request {
    my ($api, $system, $user) = @_;
    validate($api);
    my $body = {model => "$api->{model}"};
    $body->{temperature} = 0 + $api->{temperature} if defined $api->{temperature};
    $body->{store} = JSON::PP::false if $api->{provider} eq 'openai';
    my $limit = 0 + $api->{max_tokens};
    my $effort = $api->{effort};
    my $message = {role => 'user', content => $user};
    if ($api->{protocol} eq 'messages') {
        $body->{system} = $system;
        $body->{messages} = [$message];
        $body->{max_tokens} = $limit;
        $body->{output_config} = {effort => $effort} if defined $effort;
        $body->{thinking} = {type => 'enabled', budget_tokens => 0 + $api->{thinking_budget}}
            if defined $api->{thinking_budget};
    } elsif ($api->{protocol} eq 'responses') {
        $body->{instructions} = $system;
        $body->{input} = $user;
        $body->{max_output_tokens} = $limit;
        $body->{reasoning} = {effort => $effort} if defined $effort;
    } else {
        $body->{messages} = [{role => 'system', content => $system}, $message];
        $body->{$api->{provider} eq 'openai' ? 'max_completion_tokens' : 'max_tokens'} = $limit;
        $body->{reasoning_effort} = $effort if defined $effort;
    }
    return $body;
}

sub post {
    my ($api, $key, $body, $timeout) = @_;
    validate($api);
    my $url = $api->{base_url} // $base{$api->{provider}};
    $url =~ s{/+\z}{};
    $url .= "/$path{$api->{protocol}}";
    my $auth = defined($key) && length($key);
    if ($auth) {
        die "Invalid API key\n" if ref($key) || $key !~ /\A[\x21-\x7e]+\z/;
        die "API key requires HTTPS, loopback or allow_insecure_http\n"
            if $url =~ m{\Ahttp://}i && !$api->{allow_insecure_http}
            && $url !~ m{\Ahttp://(?:localhost|127\.0\.0\.1|\[::1\])(?::[0-9]+)?/}i;
    }
    require LWP::UserAgent;
    require HTTP::Request;
    my %tls = (verify_hostname => 1);
    $tls{SSL_ca_file} = '/etc/ssl/cert.pem'
        if $^O eq 'darwin' && -r '/etc/ssl/cert.pem' && !$ENV{PERL_LWP_SSL_CA_FILE};
    my $ua = LWP::UserAgent->new(
        timeout => $timeout // 30, max_redirect => 0, max_size => 1024 * 1024, ssl_opts => \%tls,
        # A loopback request must not go through an ambient HTTP proxy.
        ($url =~ m{\Ahttp://}i ? (env_proxy => 0) : ()),
    );
    my $req = HTTP::Request->new('POST', $url);
    if ($api->{protocol} eq 'messages') {
        $req->header('anthropic-version' => '2023-06-01');
        $req->header('x-api-key' => $key) if $auth;
    } elsif ($auth) {
        $req->header(Authorization => "Bearer $key");
    }
    $req->content_type('application/json');
    $req->content(encode_json($body));
    return $ua->request($req);
}

# Ignore reasoning only. Never turn tool calls, refusals or partial results into commands.
sub _one_block {
    my ($items, $type, $ignored) = @_;
    return unless ref($items) eq 'ARRAY';
    my $found;
    for my $item (@$items) {
        return unless ref($item) eq 'HASH' && defined $item->{type};
        next if $ignored && $item->{type} =~ $ignored;
        return if $found || $item->{type} ne $type;
        $found = $item;
    }
    return $found;
}

sub _text {
    my ($api, $data) = @_;
    return unless ref($data) eq 'HASH' && !defined $data->{error};
    if (($api->{provider} // 'anthropic') eq 'anthropic') {
        return unless ($data->{stop_reason} // '') eq 'end_turn';
        my $part = _one_block($data->{content}, 'text', qr/\A(?:redacted_)?thinking\z/) or return;
        return $part->{text};
    }
    if (($api->{protocol} // '') eq 'responses') {
        return unless ($data->{status} // '') eq 'completed' && !defined $data->{incomplete_details};
        my $msg = _one_block($data->{output}, 'message', qr/\Areasoning\z/) or return;
        return unless ($msg->{role} // 'assistant') eq 'assistant' && ($msg->{status} // 'completed') eq 'completed';
        my $part = _one_block($msg->{content}, 'output_text') or return;
        return $part->{text};
    }
    my $choices = $data->{choices};
    return unless ref($choices) eq 'ARRAY' && @$choices == 1 && ref($choices->[0]) eq 'HASH'
        && ($choices->[0]{finish_reason} // '') eq 'stop';
    my $msg = $choices->[0]{message};
    return unless ref($msg) eq 'HASH' && ($msg->{role} // 'assistant') eq 'assistant'
        && !$msg->{refusal} && !$msg->{function_call};
    return if defined $msg->{tool_calls} && (ref($msg->{tool_calls}) ne 'ARRAY' || @{$msg->{tool_calls}});
    return $msg->{content} unless ref($msg->{content});
    my $part = _one_block($msg->{content}, 'text') or return;
    return $part->{text};
}

sub parse {
    my ($api, $data) = @_;
    my $cmd = _text($api, $data);
    return {error => 'Invalid or incomplete API response'}
        unless defined $cmd && !ref($cmd) && encode_json([$cmd]) =~ /^\["/;
    $cmd =~ s/\A[ \r\n]+|[ \r\n]+\z//g;
    $cmd =~ s/\A\x60{3}(?:bash|sh|zsh|shell)?\r?\n([^\r\n]+)\r?\n\x60{3}\z/$1/i;
    return {error => 'Expected one printable command'}
        if !length($cmd) || length($cmd) > 2048 || $cmd =~ /[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]|\x60{3}/;
    return {command => $cmd};
}

1;
