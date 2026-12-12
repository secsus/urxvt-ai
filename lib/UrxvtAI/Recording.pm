package UrxvtAI::Recording;
use strict;
use warnings;
use Exporter 'import';
use Encode qw(decode encode);
use UrxvtAI::Config ();
use UrxvtAI::Session ();
our @EXPORT = qw(init_recording set_recording close_recording record log_mode update_title
                 sync_output_hook record_output connection_label);

sub log_mode {
    my ($self) = @_;
    return $self->{log_ai} ? ($self->{log_terminal} ? 'all' : 'ai')
                           : ($self->{log_terminal} ? 'terminal' : 'off');
}

sub connection_label {
    my ($self) = @_;
    my $s = $self->{shell} || $self->{context};
    return 'SSH? ' . $self->{ssh_target} if $self->{ssh_target};
    return 'unknown' unless $s;
    return ($s->{connection} eq 'ssh' ? 'SSH ' : 'local ') . $s->{host};
}

sub update_title {
    my ($self) = @_;
    return unless $self->{term};
    my @markers;
    push @markers, 'REC ' . $self->log_mode . ' ' . $self->{session_name} if $self->{log};
    push @markers, 'FULL' if $self->{access} eq 'full';
    push @markers, $self->connection_label if $self->connection_label =~ /^SSH/;
    push @markers, 'LOG ERROR' if $self->{log_error};
    return unless @markers || $self->{marked};
    $self->{marked} = scalar @markers;
    my $title = join ' | ', 'urxvt AI', @markers;
    $title =~ s/[\p{Cc}\p{Cf}]//g;
    # Do not feed a second OSC into the parser from an OSC callback.
    my $window = $self->parent;
    my $type = $self->XInternAtom('UTF8_STRING');
    for my $name ('_NET_WM_NAME', 'WM_NAME') {
        my $atom = $self->XInternAtom($name);
        if (@markers) {
            $self->{old_titles}{$name} //= [$self->XGetWindowProperty($window, $atom)];
            $self->XChangeProperty($window, $atom, $type, 8, encode('UTF-8', substr($title, 0, 180)));
        } elsif (my $old = delete $self->{old_titles}{$name}) {
            $old->[0] ? $self->XChangeProperty($window, $atom, @$old)
                      : $self->XDeleteProperty($window, $atom);
        }
    }
}

sub init_recording {
    my ($self) = @_;
    my $env = $self->env;
    my $defaults = $self->{config}{logging};
    my $mode = $env->{URXVT_AI_LOG} // ($defaults->{ai}
        ? ($defaults->{terminal} ? 'all' : 'ai') : ($defaults->{terminal} ? 'terminal' : 'off'));
    my $name = decode('UTF-8', $env->{URXVT_AI_SESSION} // 'session');
    $self->{session_name} = $name;
    $self->{secrets} = UrxvtAI::Config::secrets($self->{config}, $env);
    $self->set_recording($mode) if $mode ne 'off';
}

sub sync_output_hook {
    my ($self) = @_;
    my $needed = $self->{log_terminal} || $self->{capture};
    if ($needed && !$self->{watch_output}) {
        $self->{watch_output} = 1;
        $self->enable(add_lines => \&record_output);
    } elsif (!$needed && delete $self->{watch_output}) {
        $self->disable('add_lines');
    }
}

sub _log_failed {
    my ($self) = @_;
    $self->{log_error} = 1;
    $self->close_recording;
    warn "ai-assistant: recording stopped, check permissions and free space\n";
    return;
}

sub close_recording {
    my ($self) = @_;
    $self->{log_timer}->stop if $self->{log_timer};
    delete @$self{qw(log_timer log_ai log_terminal)};
    if (my $log = delete $self->{log}) {
        eval { $log->close; 1 } or $self->{log_error} = 1;
    }
    $self->sync_output_hook;
    $self->update_title;
}

sub set_recording {
    my ($self, $mode) = @_;
    return unless $mode =~ /\A(?:off|ai|terminal|all)\z/;
    delete $self->{log_error};
    if ($mode eq 'off') {
        $self->close_recording;
        return !$self->{log_error};
    }
    my %streams = (ai => $mode ne 'terminal', terminal => $mode ne 'ai');
    eval {
        if ($self->{log}) {
            $self->{log}->configure(%streams);
        } else {
            $self->{log} = UrxvtAI::Session->new(
                home => $self->env->{HOME}, name => $self->{session_name},
                secrets => $self->{secrets}, %streams);
        }
        1;
    } or return _log_failed($self);
    $self->{log_ai} = $streams{ai};
    $self->{log_terminal} = $streams{terminal};
    $self->{session_name} //= 'session';
    $self->sync_output_hook;
    if ($self->{term} && !$self->{log_timer}) {
        $self->{log_timer} = urxvt::timer->new->after(1, 1)->cb(sub {
            eval { $self->{log}->flush; 1 } or _log_failed($self);
        });
    }
    $self->record('session.context', access => $self->{access});
    $self->update_title;
    return !!$self->{log};
}

sub record {
    my ($self, $type, %fields) = @_;
    my $log = $self->{log} or return;
    my $shell = $self->{shell} || $self->{context} || {};
    my $cfg = $self->{config} || {};
    eval {
        $log->event($type, chat => $self->{chat}, chat_id => $self->{chat_id},
            ($type =~ /^ai\./ ? (turn => $self->{turn}, profile => $cfg->{profile},
                model => $cfg->{api}{model}, provider => $cfg->{api}{provider}) : ()),
            host => $shell->{host}, connection => $shell->{connection}, cwd => $shell->{cwd},
            %fields);
        1;
    } or _log_failed($self);
    return;
}

# This hook receives text being drawn, including echoed input. It never reads
# keystrokes. The bounded model context and the on-disk transcript are independent.
sub record_output {
    my ($self, $text) = @_;
    if ($self->{log_terminal}) {
        eval { $self->{log}->output($text); 1 } or _log_failed($self);
    }
    if ($self->{capture}) {
        $self->{tail} .= $text;
        $self->{tail} = substr($self->{tail}, -4096) if length($self->{tail}) > 4096;
    }
    return;
}

1;
