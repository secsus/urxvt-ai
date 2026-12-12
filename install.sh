#!/bin/bash
set -eu
umask 077
: "${HOME:?Не задан HOME}"

src="$(CDPATH= cd "$(dirname "$0")" && pwd)"
ext="$HOME/.urxvt/ext"
config="$HOME/.config/urxvt-ai"
modules="$src/lib/UrxvtAI"

# Refuse an incomplete distribution before touching an existing installation.
for file in "$modules"/{Config,Controls,Provider,Session,Recording}.pm \
            "$src"/{ai-assistant,shell.zsh,config.example.json,prompts/system.txt,start.sh,zsh/.zshenv}; do
    if [[ ! -f "$file" || ! -r "$file" ]]; then
        printf 'Не удалось прочитать обязательный файл %s\n' "$file" >&2
        exit 1
    fi
done

if ! perl -MJSON::PP -MLWP::UserAgent -MHTTP::Request -MLWP::Protocol::https -e 1; then
    echo 'Проверьте модули Perl: JSON::PP LWP::UserAgent HTTP::Request LWP::Protocol::https' >&2
    exit 1
fi

mkdir -p "$ext/lib/UrxvtAI" "$config/prompts" "$HOME/.cache/urxvt-ai"
install -m 600 "$modules"/*.pm "$ext/lib/UrxvtAI/"
install -m 700 "$src/ai-assistant" "$ext/ai-assistant"
install -m 700 "$src/shell.zsh" "$config/shell.zsh"
if [[ ! -e "$config/config.json" ]]; then
    install -m 600 "$src/config.example.json" "$config/config.json"
fi
if [[ ! -e "$config/prompts/system.txt" ]]; then
    install -m 600 "$src/prompts/system.txt" "$config/prompts/system.txt"
fi
chmod 600 "$config/config.json"

resources="$HOME/.Xresources"
if [[ ! -e "$resources" && -f "$HOME/.Xdefaults" ]]; then
    resources="$HOME/.Xdefaults"
fi

# Edit only active URxvt entries. Preserve symlinks and replace the file atomically.
perl - "$resources" <<'PERL'
use strict;
use warnings;
use Cwd qw(abs_path);
use File::Temp qw(tempfile);

my ($path) = @ARGV;
my ($old, $mode) = ('', 0600);
if (-e $path || -l $path) {
    -f $path or die "$path: expected a regular file\n";
    $path = abs_path($path) or die "$path: $!";
    open my $in, '<', $path or die "$path: $!";
    $mode = (stat $in)[2] & 0777;
    local $/;
    $old = <$in> // '';
}

my $found = 0;
my @lines = split /(?<!\\)\n/, $old, -1;
for (@lines) {
    s/^(\h*URxvt\.keysym\.F12\h*:\h*)perl:(ai-assistant:activate\h*\r?)$/$1$2/;
    next unless /^(\h*URxvt[.*]perl-ext-common\h*:\h*)(.*?)(\h*\r?)$/s;
    my ($prefix, $list, $suffix) = ($1, $2, $3);
    $found = 1;
    my $flat = $list =~ s/\\\r?\n//gr;
    if ($flat =~ /^\h*(?:ai-assistant)?\h*$/) {
        $list = 'default,ai-assistant';
    } elsif ($flat !~ /(?:^|,)\h*ai-assistant\h*(?:,|$)/) {
        $list .= ',' unless $list =~ /,\h*$/;
        $list .= 'ai-assistant';
    }
    $_ = "$prefix$list$suffix";
}
my $new = join "\n", @lines;
unless ($found) {
    $new .= "\n" if length($new) && $new !~ /\n$/;
    $new .= "URxvt.perl-ext-common: default,ai-assistant\n";
}
exit if $new eq $old;

my ($out, $tmp) = tempfile("$path.XXXXXX", UNLINK => 1);
print {$out} $new or die "$tmp: $!";
close $out or die "$tmp: $!";
chmod $mode, $tmp or die "$tmp: $!";
rename $tmp, $path or die "$path: $!";
PERL

echo 'Плагин установлен. Для запуска с интеграцией zsh выполните'
printf '  %q\n' "$src/start.sh"
echo 'Для обычного запуска urxvt примените настройки X11 и откройте терминал'
printf '  xrdb -merge %q\n' "$resources"
echo '  urxvt -pe ai-assistant'
