#!/bin/sh
# Start an integrated zsh for this window only.
set -eu

usage() {
    cat <<'HELP'
Запуск
  ./start.sh [--session ИМЯ] [--log terminal|ai|all|off] [--] [параметры urxvt]

  ./start.sh --session dev-plugin
  ./start.sh --log ai
  ./start.sh --session отладка --log terminal -- -geometry 120x40

Без флагов действуют настройки плагина. Для изменения настроек нажмите F12, затем Tab.
Флаг --session задаёт имя и включает запись all, если не указан --log.
Флаг --log без --session создаёт имя по дате и времени.

  terminal   команды и вывод терминала
  ai         запросы и ответы ИИ
  all        оба вида записи
  off        отключить запись для этого окна

Записи хранятся локально в ~/.local/state/urxvt-ai/sessions/.
Команды, вывод и запросы могут содержать секреты. Маскирование не гарантирует
полной защиты. Для конфиденциальной работы используйте --log off.
HELP
}

invalid() {
    printf '%s\n' "$1" 'Справка по запуску доступна через ./start.sh --help' >&2
    exit 2
}

session=
log=
while [ "$#" -gt 0 ]; do
    case $1 in
        --session)
            case ${2-} in
                -*|*[[:cntrl:]]*) invalid 'Укажите имя сессии после --session.' ;;
                *[![:space:]]*) session=$2 ;;
                *) invalid 'Укажите имя сессии после --session.' ;;
            esac
            shift 2 ;;
        --log)
            case ${2-} in
                terminal|ai|all|off) log=$2 ;;
                *) invalid 'Для --log выберите terminal, ai, all или off.' ;;
            esac
            shift 2 ;;
        --help|-h) usage; exit 0 ;;
        --) shift; break ;;
        *) break ;;
    esac
done

src=$(CDPATH= cd "$(dirname "$0")" && pwd -P)
lib="$HOME/.urxvt/ext/lib/UrxvtAI"
for file in "$HOME/.urxvt/ext/ai-assistant" "$HOME/.config/urxvt-ai/shell.zsh" \
    "$lib/Config.pm" "$lib/Controls.pm" "$lib/Provider.pm" "$lib/Session.pm" "$lib/Recording.pm"; do
    if [ ! -f "$file" ] || [ ! -r "$file" ]; then
        echo "Сначала запустите $src/install.sh" >&2
        exit 1
    fi
done

if [ "$(uname -s)" = Darwin ]; then
    PATH="$PATH:/opt/X11/bin:/opt/homebrew/bin"
    export PATH
    if ! xdpyinfo >/dev/null 2>&1; then
        DISPLAY=$(launchctl getenv DISPLAY || true)
        export DISPLAY
        if ! xdpyinfo >/dev/null 2>&1; then
            echo 'Нет подключения к XQuartz. Проверьте его фоновый запуск в настройках macOS.' >&2
            exit 1
        fi
    fi
    set -- -fn "xft:Menlo:size=13" "$@"
fi
if [ -n "$session$log" ]; then
    URXVT_AI_SESSION=${session:-$(date '+session-%Y%m%d-%H%M%S')}
    URXVT_AI_LOG=${log:-all}
    export URXVT_AI_SESSION URXVT_AI_LOG
fi
exec urxvt -pe ai-assistant -title 'urxvt AI' "$@" -e env \
    "URXVT_AI_ZDOTDIR=${ZDOTDIR-}" "ZDOTDIR=$src/zsh" zsh -i
