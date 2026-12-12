package UrxvtAI::Config;
use strict;
use warnings;
use JSON::PP qw(decode_json);
use UrxvtAI::Provider ();

# The original 0.3 api block remains a private profile named "default".
# Profiles never inherit another endpoint's credentials.
sub load {
    my ($file, $selection) = @_;
    my $cfg = {};
    if (-f $file) {
        open my $fh, '<:raw', $file or die "Cannot open config.json\n";
        local $/;
        $cfg = decode_json(<$fh>);
    }
    die unless ref($cfg) eq 'HASH';
    for my $group (qw(api profiles ui behavior logging)) {
        $cfg->{$group} //= {};
        die unless ref($cfg->{$group}) eq 'HASH';
    }
    my $profiles = $cfg->{profiles};
    die if exists $profiles->{default};
    $profiles->{default} = {provider => 'anthropic', %{$cfg->{api}}};
    for my $name (keys %$profiles) {
        my $api = $profiles->{$name};
        die unless $name =~ /\A[a-zA-Z0-9_.-]{1,48}\z/ && ref($api) eq 'HASH';
        die if exists $api->{api_key_env} && ($api->{api_key_env} // '') !~ /\A[A-Za-z_]\w*\z/;
        for (qw(api_key api_key_command)) {
            die if ref $api->{$_};
        }
        $api->{max_tokens} //= 1024;
        if (exists $api->{models}) {
            die unless ref $api->{models} eq 'ARRAY' && @{$api->{models}};
            $api->{model} //= $api->{models}[0];
            die if grep { ref || !defined || !length || /[\p{Cc}\p{Cf}]/ } @{$api->{models}};
        }
        UrxvtAI::Provider::validate($api);
    }
    my $ui = $cfg->{ui};
    $ui->{keybind} //= 'F12';
    die unless $ui->{keybind} =~ /\A(?:F(?:[1-9]|1[0-2])|(?:C-S|C|M)-[a-z])\z/i;
    my $b = $cfg->{behavior};
    $b->{timeout_seconds} //= 30;
    $b->{max_retries} //= 2;
    $b->{log_analysis_lines} //= 10;
    $b->{auto_execute} //= JSON::PP::true;
    die unless $b->{timeout_seconds} =~ /\A[1-9]\d{0,2}\z/
        && $b->{max_retries} =~ /\A\d{1,2}\z/
        && $b->{log_analysis_lines} =~ /\A[1-9]\d?\z/;
    for my $key (qw(auto_execute share_output)) {
        die if exists $b->{$key} && !JSON::PP::is_bool($b->{$key});
    }
    for my $key (qw(ai terminal)) {
        die if exists $cfg->{logging}{$key} && !JSON::PP::is_bool($cfg->{logging}{$key});
    }
    $cfg->{default_profile} //= 'default';
    die unless exists $profiles->{$cfg->{default_profile}};
    select_profile($cfg, $selection || {});
    return $cfg;
}

sub select_profile {
    my ($cfg, $selection) = @_;
    my $name = $selection->{profile} // $cfg->{default_profile};
    my $profile = $cfg->{profiles}{$name} or die "Unknown profile\n";
    my %api = %$profile;
    for my $key (qw(model effort thinking_budget temperature max_tokens)) {
        next unless exists $selection->{$key};
        if (defined $selection->{$key}) {
            $api{$key} = $selection->{$key};
        } else {
            delete $api{$key};
        }
    }
    UrxvtAI::Provider::validate(\%api);
    $cfg->{profile} = $name;
    $cfg->{api} = \%api;
}

sub key_env {
    my ($api) = @_;
    return $api->{api_key_env} if defined $api->{api_key_env};
    # Never forward ambient cloud credentials to a custom URL.
    return if defined $api->{base_url};
    return 'ANTHROPIC_API_KEY' if $api->{provider} eq 'anthropic';
    return 'OPENAI_API_KEY' if $api->{provider} eq 'openai';
    return;
}

sub secrets {
    my ($cfg, $env) = @_;
    my @keys = @$env{qw(ANTHROPIC_API_KEY OPENAI_API_KEY)};
    for my $api (values %{$cfg->{profiles}}) {
        my $var = key_env($api);
        push @keys, $env->{$var} if $var;
        push @keys, $api->{api_key};
    }
    return [grep { defined && length } @keys];
}

1;
