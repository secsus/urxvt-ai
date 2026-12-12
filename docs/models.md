# Модели и параметры запросов

Вызовите `ai:config` или откройте `~/.config/urxvt-ai/config.json`. Образец без секретов находится в [config.example.json](../config.example.json). Плагин перечитывает файл при открытии панели. После смены клавиши активации откройте новое окно.

Блок `api` задаёт основной профиль `default`. Остальные профили описываются в `profiles`. Значение `default_profile` выбирает стартовый профиль. Имена профилей могут содержать латинские буквы, цифры, точки, дефисы и подчёркивания. Поле `model` задаёт идентификатор, `models` добавляет варианты в меню. Можно завести отдельные профили для одной модели с разными настройками.

## Пример собственного сервера

Добавьте объект в `profiles` и подставьте свои адрес и названия моделей.

```json
{
  "lab": {
    "provider": "compatible",
    "base_url": "https://llm.example.org/v1",
    "api_key_env": "LAB_LLM_KEY",
    "model": "org/model-a",
    "models": ["org/model-a", "org/model-b"],
    "max_tokens": 4096,
    "temperature": 0.2
  }
}
```

Выберите `ai:model lab org/model-b` или откройте `ai:models`. Для сервера без ключа удалите `api_key_env`. Параметр `base_url` заканчивается на префиксе API. Суффикс из таблицы плагин добавит сам.

| provider | Адрес по умолчанию | Протокол и путь |
| --- | --- | --- |
| `anthropic` | `https://api.anthropic.com/v1` | `messages` → `/messages` |
| `openai` | `https://api.openai.com/v1` | `chat` → `/chat/completions` или `responses` → `/responses`. В образце выбран `responses` |
| `vllm` | `http://127.0.0.1:8000/v1` | `chat` |
| `lmstudio` | `http://127.0.0.1:1234/v1` | `chat` |
| `ollama` | `http://127.0.0.1:11434/v1` | `chat` |
| `compatible` | Укажите `base_url` | `chat` или `responses` |

Для локального сервера укажите точное имя загруженной модели. `local-model` — пример. В панели можно задать произвольный ID, например `ai:model lmstudio имя-модели`. Плагин не устанавливает серверы, не загружает веса и не проверяет при старте наличие всех перечисленных моделей.

## Глубина и температура

| Ввод в панели | Параметр профиля | Действие |
| --- | --- | --- |
| `ai:effort high` | `effort` | Уровень рассуждения. В зависимости от протокола передаётся в `output_config.effort`, `reasoning.effort` или `reasoning_effort` |
| `ai:temp 0.3` | `temperature` | Температура. Принимаются значения 0–1 для Anthropic и 0–2 для остальных |
| `ai:tokens 4096` | `max_tokens` | Общий лимит ответа. Адаптер подставляет имя поля для выбранного API |
| `ai:budget 2048` | `thinking_budget` | Бюджет расширенного размышления Anthropic. От 1024 до общего лимита минус 1 |

`ai:temp auto`, `ai:effort auto` и `ai:budget auto` убирают параметр из запроса. `ai:tokens auto` возвращает лимит профиля. Для ручного бюджета Anthropic сначала задайте `ai:temp auto` и достаточный `ai:tokens`. Уровни `low`, `medium`, `high` и дополнительные значения зависят от модели. Совместимость с Chat Completions сама по себе не гарантирует поддержки рассуждения. При HTTP 400 отключите неподдерживаемые параметры. В журнал можно записать только то, что вернул API.

Документация провайдеров — [Anthropic](https://platform.claude.com/docs/en/build-with-claude/effort), [OpenAI](https://developers.openai.com/api/docs/models/gpt-5-mini), [vLLM](https://docs.vllm.ai/en/latest/serving/openai_compatible_server/), [LM Studio](https://lmstudio.ai/docs/developer/openai-compat).

## Ключи

Ключи разделены по профилям. Для стандартных адресов Anthropic и OpenAI используются `ANTHROPIC_API_KEY` и `OPENAI_API_KEY`. При собственном `base_url` укажите `api_key_env` явно, если ключ нужен. Облачные ключи из окружения автоматически в локальные профили не переносятся.

Порядок поиска — выбранная переменная окружения, затем поле `api_key` личного файла и программа `api_key_command`. Её первая строка должна содержать ключ. Задавайте переменные до запуска urxvt. Не добавляйте секреты в проект. Передача ключа по незашифрованному HTTP вне loopback блокируется. Используйте HTTPS. Параметр `allow_insecure_http` отключает это ограничение при явном включении.
