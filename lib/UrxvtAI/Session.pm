package UrxvtAI::Session;
use strict;
use warnings;
use Encode qw(decode);
use Fcntl qw(O_CREAT O_EXCL O_WRONLY);
use File::Path qw(make_path);
use File::Temp qw(tempdir tempfile);
use IO::Handle;
use JSON::PP qw(encode_json);
use POSIX qw(strftime);
use Time::HiRes qw(gettimeofday);

sub _now {
    my ($sec, $us) = gettimeofday;
    my @t = localtime $sec;
    my $zone = strftime('%z', @t);
    $zone =~ s/(\d\d)$/:$1/;
    return strftime('%Y-%m-%dT%H:%M:%S', @t) . sprintf('.%06d', $us) . $zone;
}

sub new {
    my ($class, %arg) = @_;
    my $self = bless {
        pid => $$, home => $arg{home}, pending => '',
        secrets => [],
    }, $class;
    $self->add_secrets($arg{secrets} // []);
    my $name = $self->_clean($arg{name} // '');
    $name =~ s/[\p{Cc}\p{Cf}]/ /g;
    $name =~ s/^\s+|\s+$//g;
    $self->{meta}{name} = length $name ? $name : 'session';
    $self->configure(%arg);
    return $self;
}

sub path { $_[0]{path} }

# Keep earlier credentials masked in buffered output and later scrollback.
sub add_secrets {
    my ($self, $keys) = @_;
    my %seen;
    $self->{secrets} = [sort { length($b) <=> length($a) }
        grep { defined && length && !$seen{$_}++ } (@{$self->{secrets}}, @$keys)];
}

sub _start {
    my ($self) = @_;
    my $m = $self->{meta};
    my $start = $m->{started_at} = _now();
    $m->{timezone} = substr($start, -6);
    $m->{ended_at} = undef;
    my ($date, $time) = split /T/, substr($start, 0, 19);
    $time =~ tr/://d;
    my $slug = lc substr($m->{name}, 0, 48);
    $slug =~ s/[^\p{L}\p{N}]+/-/g;
    $slug =~ s/^-|-$//g;
    $slug ||= 'session';
    die "Missing absolute session home\n" unless ($self->{home} // '') =~ m{^/};
    my $dir = "$self->{home}/.local/state/urxvt-ai/sessions/$date";
    make_path($dir, {mode => 0700});
    my $path = $self->{path} = tempdir("$time-$slug-XXXXXXXX", DIR => $dir);
    ($m->{id} = $path) =~ s{.*/}{};
    sysopen(my $fh, "$path/events.jsonl", O_WRONLY | O_CREAT | O_EXCL, 0600)
        or die "Cannot create session events: $!";
    $fh->autoflush(1);
    $self->{fh} = $fh;
}

sub _metadata {
    my ($self) = @_;
    my ($fh, $tmp) = tempfile(DIR => $self->{path});
    print {$fh} encode_json($self->{meta}), "\n" or die "Cannot write session: $!";
    close $fh or die "Cannot close session file: $!";
    rename $tmp, "$self->{path}/session.json" or die "Cannot update session: $!";
}

sub configure {
    my ($self, %arg) = @_;
    return if $self->{pid} != $$ || $self->{closed};
    my $settings = $self->{meta}{settings} //= {};
    my %next = map { $_ => ($arg{$_} // $settings->{$_}) ? JSON::PP::true : JSON::PP::false }
        qw(ai terminal);
    return unless grep { !!$settings->{$_} != !!$next{$_} } keys %next;
    $self->flush(1);
    delete $self->{output_context} unless $next{terminal};
    my $starting = !$self->{fh};
    $self->_start if $starting;
    $self->{meta}{settings} = \%next;
    $self->_metadata;
    $self->_write($starting ? 'session.start' : 'session.settings', _now(), settings => \%next);
}

sub _clean {
    my ($self, $value) = @_;
    if (ref $value eq 'HASH') {
        return {map { $_ => /(?:password|passwd|secret|token|api[_-]?key|authorization)$/i
            ? '[redacted]' : $self->_clean($value->{$_}) } keys %$value};
    }
    return [map { $self->_clean($_) } @$value] if ref $value eq 'ARRAY';
    return $value if ref $value || !defined $value;
    return redact_text($value, $self->{secrets});
}

# The prompt filter and the on-disk recorder use the same credential patterns.
sub redact_text {
    my ($value, $keys) = @_;
    $value =~ s/\Q$_\E/[redacted]/g for @$keys;
    $value =~ s/(?<!\w)(?:sk-ant-|sk-(?=[\w-]{16})|gh[pousr]_|github_pat_|xox[baprs]-)[\w.-]+/[redacted]/g;
    $value =~ s{(\b[a-z][a-z0-9+.-]*://)[^/\s@]+@}{$1 . '[redacted]@'}gei;
    $value =~ s/(authorization["']?\h*[:=]\h*)[^\r\n]+/$1 . '[redacted]'/gei;
    $value =~ s{
        ((?:password|passwd|secret|token|api[_-]?key|secret_access_key)["']?\h*[:=]\h*
          | \bBearer\h+ | --(?:password|passwd|token|api-key|secret)\h+)
        (?:"[^"\r\n]*"|'[^'\r\n]*'|[^\s\p{Cc}]+)
    }{$1 . '[redacted]'}geix;
    return $value;
}

sub _write {
    my ($self, $type, $time, %attr) = @_;
    my $record = { actor => 'system', %attr, type => $type, timestamp => $time,
        session_id => $self->{meta}{id}, seq => ++$self->{seq} };
    print {$self->{fh}} encode_json($record), "\n" or die "Cannot write session event: $!";
}

sub event {
    my ($self, $type, %attr) = @_;
    return if $self->{pid} != $$ || !$self->{fh};
    my $s = $self->{meta}{settings};
    return unless $s->{ai} || $s->{terminal};
    return if $type =~ /^ai\./ && !$s->{ai} || $type =~ /^terminal\./ && !$s->{terminal};
    return if $type =~ /^terminal\.(?:input|raw_input|key|paste|tt_write)/;
    $self->flush(1);
    # Output text may arrive in many small fragments. Tag a batch with the
    # last event's context, without copying the prompts into the transcript.
    my $ctx = $self->{output_context} //= {};
    for my $key (qw(chat chat_id host connection)) {
        $ctx->{$key} = $attr{$key} if exists $attr{$key};
    }
    if ($type eq 'terminal.command') {
        $ctx->{command_id} = $attr{command_id};
        $ctx->{source} = $attr{actor};
    } elsif ($type eq 'terminal.exit' || $type eq 'terminal.context') {
        delete @$ctx{qw(command_id source)};
    }
    $self->_write($type, _now(), %{$self->_clean(\%attr)});
}

# Batch decoded add_lines text or UTF-8 PTY bytes, never keyboard input.
sub output {
    my ($self, $text) = @_;
    return unless $self->{pid} == $$ && $self->{fh} && $self->{meta}{settings}{terminal} && length $text;
    utf8::encode($text) if utf8::is_utf8($text);
    $self->{since} //= _now();
    $self->{pending} .= $text;
    my $size = length $self->{pending};
    $self->flush if $size >= 131072 || ($size >= 65536 && index($text, "\n") >= 0);
}

sub flush {
    my ($self, $force) = @_;
    return unless $self->{pid} == $$ && length $self->{pending};
    # Keep the unfinished line across timer ticks so split tokens are redacted together.
    my $end = $force ? length $self->{pending} : 1 + rindex($self->{pending}, "\n");
    if (!$end && length($self->{pending}) >= 131072) {
        # Bound buffering on progress bars and full-screen programs without newlines.
        $end = length($self->{pending}) - 4096;
        for my $secret (@{$self->{secrets}}) {
            my $bytes = $secret;
            utf8::encode($bytes) if utf8::is_utf8($bytes);
            my $at = index($self->{pending}, $bytes, $end - length($bytes) + 1);
            $end = $at if $at >= 0 && $at < $end;
        }
        --$end while $end && substr($self->{pending}, $end, 1) =~ /[\x80-\xbf]/;
    }
    return unless $end;
    my $text = decode('UTF-8', substr($self->{pending}, 0, $end, ''));
    $self->_write('terminal.output', $self->{since},
        %{$self->_clean($self->{output_context} || {})}, text => $self->_clean($text));
    $self->{since} = length($self->{pending}) ? _now() : undef;
}

sub close {
    my ($self) = @_;
    return if $self->{pid} != $$ || $self->{closed}++;
    return unless $self->{fh};
    $self->flush(1);
    my $end = $self->{meta}{ended_at} = _now();
    $self->_write('session.end', $end);
    close delete $self->{fh} or die "Cannot close session events: $!";
    $self->_metadata;
}

1;
