package UrxvtAI::Controls;
use strict;
use warnings;
use utf8;
use Exporter 'import';
use UrxvtAI::Config ();
our @EXPORT = qw(settings_command settings_key settings_lines open_settings prompt_label _rows _models _select _logging
                 grant_access reset_access);

sub prompt_label {
    my ($self) = @_;
    my $profile = $self->{config}{profile};
    my $scope = $self->connection_label;
    my $rec = $self->{log} ? ' REC:' . $self->log_mode : '';
    $rec = ' LOG ERROR' if $self->{log_error};
    my $access = $self->{access} eq 'full' ? ' FULL' : '';
    return "[AI $profile | $scope$rec$access]> ";
}

sub _models {
    my ($self) = @_;
    my $profiles = $self->{config}{profiles};
    my @list;
    for my $name (sort keys %$profiles) {
        my $api = $profiles->{$name};
        my %seen;
        for my $id ($api->{model}, @{$api->{models} || []}) {
            push @list, [$name, $id] unless $seen{$id}++;
        }
    }
    return @list;
}

sub _rows {
    my ($self) = @_;
    my $cfg = $self->{config};
    my $a = $cfg->{api};
    my $access = $self->{access} eq 'full' ? 'FULL' : 'confirm';
    return (
        ['Модель', "$cfg->{profile} / $a->{model}", 'models'],
        ['Глубина', $a->{effort} // 'auto', 'effort'],
        ['Температура', $a->{temperature} // 'auto', 'temp'],
        ['Бюджет размышления', $a->{thinking_budget} // 'auto', 'budget'],
        ['Доступ', $access, $access eq 'FULL' ? 'access confirm' : 'access full'],
        ['Запись терминала', $self->{log_terminal} ? 'ON' : 'off', 'terminal'],
        ['Запросы и ответы ИИ', $self->{log_ai} ? 'ON' : 'off', 'ai'],
        ['Начать запись (all)', $self->{session_name} // 'session', 'session'],
        ['Новый чат', $self->{chat}, 'chat'],
        ['Путь к журналу', $self->log_mode, 'log'],
        ['Редактировать config.json', '', 'config'],
        ['Справка', '', 'help'],
    );
}

sub open_settings {
    my ($self) = @_;
    $self->{mode} = 'settings';
    $self->{menu_idx} = 0;
    $self->{menu_source} = 'settings';
    $self->render;
}

sub settings_lines {
    my ($self, $height) = @_;
    my $models = $self->{menu_source} eq 'models';
    my @rows = $models ? $self->_models : $self->_rows;
    my $index = $self->{menu_idx};
    my $room = $height > 2 ? $height - 2 : 1;
    my $first = $index >= $room ? $index - $room + 1 : 0;
    my @lines;
    push @lines, ($models ? '  AI   МОДЕЛИ' : '  AI   НАСТРОЙКИ') . '   ·   ' . $self->connection_label
        . "   ·   $self->{session_name}" if $height > 1;
    for my $i ($first .. $#rows) {
        last if $i >= $first + $room;
        my ($label, $value) = @{$rows[$i]};
        push @lines, ($i == $index ? '> ' : '  ') . sprintf('%-28s %s', $label, $value);
    }
    push @lines, '  ↑ ↓  навигация      Enter  выбрать      Esc  закрыть' if $height > 2;
    return @lines;
}

sub settings_key {
    my ($self, $sym, $bytes) = @_;
    my $models = $self->{menu_source} eq 'models';
    my @rows = $models ? $self->_models : $self->_rows;
    return $self->deactivate if $sym == 0xff1b || $bytes eq "\x03";
    if ($sym == 0xff52 || $sym == 0xff54 || $sym == 0xff09) {
        $self->{menu_idx} = ($self->{menu_idx} + ($sym == 0xff52 ? -1 : 1)) % @rows;
        return $self->render;
    }
    return unless $sym == 0xff0d || $sym == 0xff8d;
    my $row = $rows[$self->{menu_idx}];
    return $self->special("model $row->[0] $row->[1]") if $models;
    my $target = $row->[2];
    if ($target =~ /^(?:temp|effort|budget|session|chat)$/) {
        $self->{mode} = 'input';
        $self->{input} = "ai:$target ";
        return $self->render;
    }
    if ($target eq 'terminal' || $target eq 'ai') {
        my $next = $self->{"log_$target"} ? 'off' : 'on';
        return $self->special("log $target $next");
    }
    return $self->special($target);
}

sub reset_access {
    my ($self, $reason) = @_;
    return unless $self->{access} eq 'full';
    $self->{access} = 'confirm';
    $self->record('access.changed', mode => 'confirm', reason => $reason);
    $self->update_title;
}

sub grant_access {
    my ($self) = @_;
    return $self->message('[AI] Full access needs an empty integrated zsh prompt')
        unless $self->{shell} && $self->{clean};
    $self->{access} = 'full';
    $self->record('access.changed', actor => 'human', mode => 'full');
    $self->update_title;
    $self->deactivate;
}

sub _select {
    my ($self, $new) = @_;
    my $cfg = $self->{config};
    my $changed = ($new->{profile} // $cfg->{default_profile}) ne $cfg->{profile};
    eval { UrxvtAI::Config::select_profile($cfg, $new); 1 } or do {
        my $reason = $@;
        $reason =~ s/\s+$//;
        return $self->message("[AI] $reason");
    };
    if ($changed) {
        # A different server must not receive the previous server's transcript.
        $self->clear_history;
        $self->reset_access('profile changed');
        ++$self->{chat_id};
    }
    $self->{selection} = $new;
    my $a = $cfg->{api};
    $self->record('ai.settings', actor => 'human',
        map { $_ => $a->{$_} } qw(temperature effort thinking_budget max_tokens));
    my $opts = join '  ', map { "$_=" . ($a->{$_} // 'auto') } qw(effort temperature thinking_budget max_tokens);
    $self->message("[AI] $cfg->{profile} / $a->{model}\n$opts");
}

sub _logging {
    my ($self, $mode) = @_;
    if ($mode =~ /^(terminal|ai) (on|off)$/) {
        my %flags = (ai => $self->{log_ai}, terminal => $self->{log_terminal});
        $flags{$1} = $2 eq 'on';
        $mode = $flags{ai} ? ($flags{terminal} ? 'all' : 'ai') : ($flags{terminal} ? 'terminal' : 'off');
    }
    return $self->message('[AI] ai:log off | terminal | ai | all')
        if length $mode && $mode !~ /^(?:off|terminal|ai|all)$/;
    return $self->message('[AI] Cannot write session log')
        if length($mode) && !$self->set_recording($mode);
    my $path = $self->{log} ? "\n" . $self->{log}->path : '';
    $self->message("[AI] $self->{session_name} / $self->{chat} | REC " . $self->log_mode . $path);
}

sub settings_command {
    my ($self, $input) = @_;
    my ($name, $arg) = split /\s+/, $input, 2;
    return unless defined $name;
    $arg //= '';
    if ($name eq 'settings') {
        $self->open_settings;
    } elsif ($name eq 'help' || $name eq 'about') {
        $self->message(join "\n",
            'urxvt AI   F12 → Tab — настройки',
            'ai:models  |  ai:model ПРОФИЛЬ [МОДЕЛЬ]',
            'ai:effort low/medium/high/auto   ai:temp 0.3',
            'ai:tokens 4096    ai:budget 2048',
            'ai:session ИМЯ [all|terminal|ai|off]   по умолчанию all',
            'ai:log off|terminal|ai|all   ai:log ai on|off',
            'ai:chat ИМЯ [on|off]   ai:access confirm|full',
            'ai:system-info   ai:history   ai:clear   ai:retry',
            'ai:config   ai:prompt   Esc — закрыть');
    } elsif ($name eq 'models') {
        @$self{qw(mode menu_source menu_idx)} = ('settings', 'models', 0);
        $self->render;
    } elsif ($name eq 'model') {
        my ($profile, $id) = split /\s+/, $arg, 2;
        my $selection = length($arg) ? {profile => $profile} : {%{$self->{selection}}};
        $selection->{model} = $id if defined $id;
        $self->_select($selection);
    } elsif ($name =~ /^(?:temp|temperature|effort|budget|tokens)$/) {
        my %keys = (temp => 'temperature', budget => 'thinking_budget', tokens => 'max_tokens');
        my $key = $keys{$name} // $name;
        my %next = %{$self->{selection}};
        if ($name eq 'tokens' && $arg eq 'auto') {
            delete $next{$key};
        } elsif (length $arg) {
            $next{$key} = $arg eq 'auto' ? undef : $arg;
        }
        $self->_select(\%next);
    } elsif ($name eq 'access') {
        if ($arg eq 'full') {
            $self->{mode} = 'authorize';
            $self->{message} = "FULL | " . $self->connection_label
                . "\nКоманды ИИ будут выполняться без проверки, включая удаление файлов."
                . "\nEnter — разрешить для сессии    Esc — отмена";
            $self->render;
        } elsif ($arg eq 'confirm' || !length($arg)) {
            $self->reset_access('user') if length $arg;
            $self->message("[AI] Access: $self->{access}");
        } else {
            $self->message('[AI] ai:access confirm | full');
        }
    } elsif ($name eq 'log') {
        $self->_logging($arg);
    } elsif ($name eq 'session' || $name eq 'chat') {
        my ($label, $mode) = split /\s+/, $arg, 2;
        $mode //= '';
        my $session = $name eq 'session';
        unless (defined $label && $label =~ /\A[\pL\pN_.-]{1,64}\z/
                && ($session ? $mode =~ /\A(?:all|ai|terminal|off)?\z/ : $mode =~ /\A(?:on|off)?\z/)) {
            $self->message('[AI] Use a name without spaces and a valid logging mode');
            return 1;
        }
        $self->clear_history;
        if ($session) {
            $self->reset_access('new session');
            $self->close_recording;
            delete $self->{active_command};
            delete $_->{active} for @{$self->{ssh_stack} || []};
            $self->{session_name} = $label;
            $self->{chat} = 'main';
            $self->{chat_id} = 1;
            $self->{turn} = 0;
            $self->_logging($mode || 'all');
        } else {
            ++$self->{chat_id};
            $self->{chat} = $label;
            $self->_logging(length($mode) ? "ai $mode" : '');
            $self->record('chat.start', actor => 'human');
        }
    } else {
        return;
    }
    return 1;
}

1;
