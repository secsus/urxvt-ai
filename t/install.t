use strict;
use warnings;
use Cwd qw(abs_path);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use Test::More;

sub write_file {
    my ($path, $text) = @_;
    open my $out, '>', $path or die "$path: $!";
    print {$out} $text;
    close $out or die "$path: $!";
}

sub read_file {
    my ($path) = @_;
    open my $in, '<', $path or die "$path: $!";
    local $/;
    return scalar <$in>;
}

my $tmp = tempdir(CLEANUP => 1);
my $src = "$tmp/source tree";
my $modules = "$src/lib/UrxvtAI";
my @required = qw(Config Controls Provider Session Recording);
make_path($modules, "$src/prompts", "$src/zsh");
for (qw(install.sh start.sh zsh/.zshenv)) {
    copy("$Bin/../$_", "$src/$_") or die $!;
}
write_file("$modules/$_.pm", "module $_\n") for @required, 'Extra';
write_file("$src/ai-assistant", "test plugin\n");
write_file("$src/shell.zsh", "test integration\n");
write_file("$src/config.example.json", "{}\n");
write_file("$src/prompts/system.txt", "test prompt\n");

# No X server, terminal process or user startup files are used.
write_file("$tmp/xrdb", "#!/bin/sh\ntouch \"\$HOME/xrdb-called\"\n");
write_file("$tmp/uname", "#!/bin/sh\necho \"\${TEST_OS:-Linux}\"\n");
write_file("$tmp/xdpyinfo", "#!/bin/sh\nexit 0\n");
write_file("$tmp/urxvt", <<'MOCK');
#!/bin/sh
printf '%s\0' "${URXVT_AI_SESSION-unset}" "${URXVT_AI_LOG-unset}" "$@"
MOCK
chmod(0700, "$tmp/$_") or die $! for qw(xrdb uname xdpyinfo urxvt);
local %ENV = (PATH => "$tmp:$ENV{PATH}", LC_ALL => 'C.UTF-8');
sub run {
    local $ENV{HOME} = shift;
    my $pid = open my $pipe, '-|';
    die $! unless defined $pid;
    if (!$pid) {
        open STDERR, '>&', \*STDOUT or die $!;
        exec @_ or die $!;
    }
    local $/;
    my $output = <$pipe> // '';
    close $pipe;
    return ($? >> 8, $output);
}

sub install {
    my ($home) = @_;
    my ($rc, $output) = run($home, 'bash', "$src/install.sh");
    die "install.sh failed ($rc) $output" if $rc;
    ok(!-e "$home/xrdb-called", 'no automatic xrdb');
    return $output;
}

my $home = "$tmp/fresh home";
mkdir $home or die $!;
my @sources = qw(ai-assistant shell.zsh config.example.json prompts/system.txt start.sh zsh/.zshenv);
for my $missing ($modules, (map { "$modules/$_.pm" } @required), (map { "$src/$_" } @sources)) {
    rename $missing, "$missing.disabled" or die $!;
    my ($rc, $error) = run($home, 'bash', "$src/install.sh");
    ok($rc && index($error, $missing) >= 0, "reject missing $missing");
    rename "$missing.disabled", $missing or die $!;
}
ok(!-e "$home/.urxvt", 'incomplete package rejected before installation');
my $output = install($home);
like($output, qr/xrdb -merge .*\.Xresources/, 'merge instructions');
like($output, qr/urxvt -pe ai-assistant/, 'launch instructions');
my $resources = "$home/.Xresources";
my $plugin = "$home/.urxvt/ext/ai-assistant";
my $shell = "$home/.config/urxvt-ai/shell.zsh";
my $config = "$home/.config/urxvt-ai/config.json";
my $prompt = "$home/.config/urxvt-ai/prompts/system.txt";
is(read_file($resources), "URxvt.perl-ext-common: default,ai-assistant\n", 'defaults, no new binding');
is(read_file($plugin), "test plugin\n", 'plugin copied');
is(read_file($shell), "test integration\n", 'shell integration copied');
is((stat $plugin)[2] & 0777, 0700, 'private executable plugin');
my $lib = "$home/.urxvt/ext/lib/UrxvtAI";
for my $module (@required, 'Extra') {
    is(read_file("$lib/$module.pm"), "module $module\n", "install $module");
    is((stat "$lib/$module.pm")[2] & 0777, 0600, "private $module");
}
is(read_file($config), "{}\n", 'initial config');
is((stat $config)[2] & 0777, 0600, 'private initial config');
is(read_file($prompt), "test prompt\n", 'initial prompt');

write_file($config, "custom config\n");
chmod 0644, $config or die $!;
write_file($prompt, "custom prompt\n");
write_file("$home/.zshrc", "user shell setup\n");
write_file("$src/shell.zsh", "updated integration\n");
write_file("$modules/Config.pm", "updated module\n");
rename "$src/shell.zsh", "$src/shell.disabled" or die $!;
my ($failed) = run($home, 'bash', "$src/install.sh");
ok($failed, 'incomplete update fails');
is(read_file("$lib/Config.pm"), "module Config\n", 'incomplete update leaves installed modules in place');
rename "$src/shell.disabled", "$src/shell.zsh" or die $!;
write_file($resources, "! URxvt.perl-ext-common: old\nURxvt.perl-ext-common: ai-assistant\nURxvt.keysym.F12: perl:ai-assistant:activate\n");
my $migrated = "! URxvt.perl-ext-common: old\nURxvt.perl-ext-common: default,ai-assistant\nURxvt.keysym.F12: ai-assistant:activate\n";
for (1..2) {
    install($home);
    is(read_file($resources), $migrated, "legacy settings migrated once (run $_)");
}
is(read_file($config), "custom config\n", 'keep user config');
is((stat $config)[2] & 0777, 0600, 'protect existing config');
is(read_file($prompt), "custom prompt\n", 'keep user prompt');
is(read_file($shell), "updated integration\n", 'update shell integration');
is(read_file("$lib/Config.pm"), "updated module\n", 'update installed modules');
is(read_file("$home/.zshrc"), "user shell setup\n", 'leave shell startup alone');

my $other = "$tmp/other home";
mkdir $other or die $!;
my $custom = "URxvt.keysym.F12: custom:activate\nURxvt.keysym.F11: perl:ai-assistant:activate\n";
write_file("$other/dotfile", $custom . "URxvt*perl-ext-common: default,matcher\n");
symlink 'dotfile', "$other/.Xdefaults" or die $!;
for (1..2) {
    install($other);
    is(read_file("$other/.Xdefaults"), $custom . "URxvt*perl-ext-common: default,matcher,ai-assistant\n",
       "preserve wildcard, extensions and custom bindings (run $_)");
}
ok(!-e "$other/.Xresources", 'respect .Xdefaults');
ok(-l "$other/.Xdefaults", 'preserve symlink to X resources');

my @start = ('sh', "$src/start.sh");
my ($rc, $help) = run($tmp, @start, '--help');
ok(!$rc && $help =~ /F12.*Tab/ && $help =~ /--log off/ && $help =~ /секреты/,
    'help and privacy information work before installation');
for my $bad (['--log'], ['--log', 'unknown'], ['--session'], ['--session', ' '],
             ['--session', '--log', 'off'], ['--session', "bad\nname"]) {
    my ($status, $text) = run($home, @start, @$bad);
    ok($status == 2 && $text =~ /--help/, 'reject invalid launch arguments');
}

my $wrapper = abs_path("$src/zsh");
my @base = ('-pe', 'ai-assistant', '-title', 'urxvt AI');
my @shell = ('-e', 'env', 'URXVT_AI_ZDOTDIR=', "ZDOTDIR=$wrapper", 'zsh', '-i');
sub launch {
    my ($status, $text) = run($home, @start, @_);
    die "start.sh failed ($status) $text" if $status;
    return [split /\0/, $text];
}
is_deeply(launch(), ['unset', 'unset', @base, @shell], 'no flags leave logging to config');
is_deeply(launch('--session', 'dev-plugin', '-geometry', '120x40'),
    ['dev-plugin', 'all', @base, '-geometry', '120x40', @shell], 'named session defaults to all');
for my $mode (qw(terminal ai all off)) {
    is_deeply(launch('--session', 'Проект 1', '--log', $mode, '--', '-title', 'two words'),
        ['Проект 1', $mode, @base, '-title', 'two words', @shell], "explicit $mode, preserve arguments");
}
my $auto = launch('--log', 'ai');
like(shift @$auto, qr/^session-\d{8}-\d{6}$/, 'automatic name');
is_deeply($auto, ['ai', @base, @shell], 'log without a name');
{
    local $ENV{TEST_OS} = 'Darwin';
    is_deeply(launch('--log', 'off', '--session', 'local', '-fg', 'white'),
        ['local', 'off', @base, '-fn', 'xft:Menlo:size=13', '-fg', 'white', @shell],
        'reversed options and custom arguments on macOS');
}

SKIP: {
    skip 'zsh unavailable', 1 unless grep { -x "$_/zsh" } split /:/, $ENV{PATH};
    local $ENV{URXVT_AI_SESSION} = 'private';
    local $ENV{URXVT_AI_LOG} = 'all';
    local $ENV{URXVT_AI_ZDOTDIR} = "$home/custom rc";
    mkdir $ENV{URXVT_AI_ZDOTDIR} or die $!;
    write_file("$ENV{URXVT_AI_ZDOTDIR}/.zshenv",
        'print -r -- "${URXVT_AI_SESSION-unset} ${URXVT_AI_LOG-unset}"');
    write_file($shell, 'print -r -- "integration"');
    is_deeply([run($home, 'zsh', '-dfc', 'source "$1"', 'zsh', "$wrapper/.zshenv")],
        [0, "unset unset\nintegration\n"], 'clear recording flags before custom zsh startup');
}
done_testing();
