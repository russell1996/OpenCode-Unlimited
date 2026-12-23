# Дизайн: `tor on|off|rotate|status` в opencode-unlimited

Дата: 2026-12-23 · Статус: одобрен пользователем (вариант A)

## Контекст и подтверждённые факты

1. В предыдущей версии инструмента был режим `tor on|off|rotate|status` (коммит `c448fa8`, `lib/tor.js` 409 строк). Он удалён в `cd18869` (22.12): режим гонял **весь** трафик сервиса opencode через тор, и «при включении всё ломалось».
2. Живые проверки 23.12 (эта сессия):
   - tor 0.4.9.11 установлен (`~/.local/bin/tor`), bootstrap ~10 c.
   - `opencode.ai` **доступен через тор**: `/zen/v1/models` и `/config.json` → 200, exit `185.220.101.104`.
   - Реальный запрос `/zen/v1/chat/completions` (free-модель, `max_tokens=1`) через тор → **429 FreeUsageLimitError**: пул free-квоты публичного выхода уже израсходован (exit-ноды тора общие для всей сети). Это и есть причина «всё сломалось»: не сеть, а сгоревший exit.
   - Free-модели идут через `https://opencode.ai/zen/v1/...`; список моделей — `models.opencode.ai`.
3. Инфраструктура, которую переиспользуем: `lib/proxy-bridge.js` (HTTP→SOCKS5 бридж, порт 8899), `applyProxy`/`restartService`/`setServiceEnv` (env сервиса), `getEgressIp` (curl, работает и с `socks5h://`), ledger в `lib/egress.js`, паттерн `Cmd-Warp` в PS1.
4. Текущее состояние машины: direct, `lastIp 5.34.82.32`, `ipMode "manual"`, proxy пуст.

## Цель

Команда, которая включает тор для free-моделей opencode.ai и выключает его обратно, так что:

- **включено** → запросы к `opencode.ai` идут через тор, весь остальной трафик opencode (свой провайдер `alem`/qwen3 и т.п.) — direct, как сейчас;
- **выключено** → состояние идентично текущему прямому режиму: ни бриджа, ни тор-процессов, запущенных инструментом, ни proxy-env у сервиса.

Дополнительная ценность: `tor rotate` даёт новый egress-IP для free-моделей **без перезагрузки роутера** (NEWNYM).

Ручное управление — из **VS Code**: расширение (status bar + команды), которое вызывает те же CLI-команды.

## Не цели (YAGNI)

- Автоустановка tor (детект бинаря + подсказка `sudo pacman -S tor` / `apt install tor` / `brew install tor`).
- Комбо WARP+Tor, изоляция цепей per-model (IsolateSOCKSAuth), GeoIP exit'ов, фоновая авто-ротация на 429 (watcher'а в проекте нет).
- Tor Browser как managed-режим (только детект на 9150).
- Windows-специфичная установка tor (только детект `tor.exe` + подсказка `scoop install tor`).

## Команды

```
opencode-unlimited tor on [--tries N] [--model M]
opencode-unlimited tor off
opencode-unlimited tor rotate [--tries N]
opencode-unlimited tor status
```

- `N` — максимум попыток выходов, по умолчанию 10.
- `M` — модель для проб-запроса. По умолчанию: `cfg.model`, если он заканчивается на `-free`, иначе `deepseek-v4.1-flash-free`.
- Slash-команды в чате (`/opencode-unlimited:tor ...`) — как у всех остальных команд.
- PS1-зеркало `Cmd-Tor` с теми же подкомандами (требование проекта: CLI-фичи зеркалятся в PS1).
- Строки в `help`, строки в таблице команд README, секция «How Tor mode works».

## Требования

### R1. Split-маршрутизация (главное отличие от старого режима)

Бридж в тор-режиме рутит по целевому хосту:

- хост совпадает с `torHosts` (суффикс-матчинг; по умолчанию `["opencode.ai"]`, накрывает `opencode.ai` и `models.opencode.ai`) → через тор (socks5h);
- любой другой хост (включая `llm.alem.ai`, IP-адреса, localhost) → **direct TCP**.

`--tor-hosts` — новый флаг `proxy-bridge.js`. Без флага поведение бриджа не меняется (байт-в-байт). Хелпер `shouldUseTor(host, hosts)` экспортируется для тестов.

### R2. Invariant «выключено = как сейчас»

`tor off` идемпотентен и завершается успешно из любого состояния (бриджа нет, тор мёртв, конфиг наполовину):

1. стоп бриджа;
2. стоп **managed** тора (только если процесс запущен инструментом — по pidfile+meta; системный тор на 9050 и Tor Browser на 9150 **не трогаем**);
3. снятие proxy-env с сервиса (`HTTP_PROXY`/`HTTPS_PROXY`/`ALL_PROXY` → пусто, `NO_PROXY=localhost,127.0.0.1`);
4. `restartService`;
5. `cfg.proxy=""`, `cfg.ipMode="manual"`, `cfg.torExit=""`, сохранение;
6. проверка direct egress (trace без прокси) и вывод `ok("tor off, direct egress")`.

После `tor off` машина находится в том же сетевом состоянии, что и до `tor on`.

### R3. Hunt до переключения сервиса

`tor on` никогда не трогает сервис, пока не найден чистый exit:

1. `detectRunning`: managed (pidfile+meta) → adopts; system (9050) → adopts; browser (9150) → adopts.
2. Если тор не найден: `findTorBinary` (PATH, `TOR_BIN`/`TOR_PATH`) → если нет: `bad` + подсказка по установке, выход (без побочного состояния). Есть бинарь → `startManaged`:
   - torrc в `~/.config/opencode/unlimited-torrc` (как в `c448fa8`): `SocksPort 127.0.0.1:<free, pref 19050>`, `ControlPort 127.0.0.1:<free, pref 19051>`, `CookieAuthentication 1`, `DataDirectory ~/.config/opencode/tor-data` (mode 0700), лог `unlimited-tor.log`;
   - meta `unlimited-tor.json` `{socksPort, controlPort, startedAt}`, pidfile, detached spawn;
   - **managed** помечается в `cfg.torMode`, чтобы `off` знал, кого останавливать.
3. `waitBootstrap` (поллинг `GETINFO status/bootstrap-phase` через control port, ≤60 c; fallback: лог содержит `Bootstrapped 100%`).
4. Цикл охоты ≤N итераций:
   - `exitIp = getEgressIp("socks5h://127.0.0.1:<socks>")` (curl через socks; новая цепь на запрос → виден текущий exit);
   - проб: `curl --socks5-hostname 127.0.0.1:<socks> <GATEWAY>`, где `GATEWAY = "https://opencode.ai/inference/openai/v1/chat/completions"` (существующая константа в bin), тело `{"model": M, "messages": [{"role":"user","content":"ping"}], "max_tokens": 1}`, где M — модель по умолчанию из раздела «Команды». Оба эндпоинта (`GATEWAY`, `/zen/v1/chat/completions`) проверены живьём через тор 23.12: отвечают 429 FreeUsageLimitError на сгоревшем exit;
   - **200** → выход найден, выход из цикла (проб расходует 1 сообщение пула exit'а — это общий пул, не пользовательский);
   - **429/5xx/сетевая ошибка** → `egress.record({ip: exitIp, status: 429})` в ledger, `SIGNAL NEWNYM`, ожидание смены exit (поллинг `exitIp != old`, ≤30 c) → следующая итерация.
5. Провал после N: **авто-откат** — `stopManaged` (если запускали в этом вызове; adopted-тор не трогаем), бридж ещё не стартовал, сервис не тронут (остаётся на direct), вывод:
   `bad("no open tor exit after N attempts (shared exits' free pools are spent)")` + info с вариантами: подождать, `unblock` (смена IP роутером), `proxy pool add <свой socks5>`.
6. Успех: `egress.record({ip: exitIp, status: 200})` → `startBridge` в split-режиме (порт `cfg.bridgePort`, по умолчанию 8899) → `setServiceEnv` (`HTTP(S)_PROXY`/`ALL_PROXY` = `http://127.0.0.1:8899`, `NO_PROXY=localhost,127.0.0.1`) → `restartService` → verify: direct IP не изменился (сравнение с `getEgressIp("")` до переключения) **и** IP через бридж = `exitIp` → save cfg → вывод:
   `ok("tor exit open: <ip> (attempt K/N)")`, `ok("opencode.ai routed through tor, everything else direct")`, info: «новый exit без рестарта: `tor rotate`».

### R4. `tor rotate` без рестарта сервиса

Доступен, когда `ipMode==="tor"` и тор жив (managed/system/browser — любой). Если тор мёртв: `bad("tor not running, run 'tor on' to recover")`. Цепи меняются внутри тора, socks-порт не меняется — для opencode прозрачно, `restartService` **не нужен**:

- цикл ≤N: `NEWNYM` → ожидание смены exit (≤30 c) → `exitIp` → проб (как в R3);
- 200 → `ledger.open`, `cfg.torExit=exitIp`, save, `ok("new tor exit: <ip>")`;
- провал после N → полный `tor off` (R2) + `bad("all new exits spent, rolled back to direct egress")`.

### R5. `tor status`

Вывод (info-строки): тор (running/stopped, managed/system/browser, socks+control порты, pid, bootstrap %), бридж (up/down, режим split/direct), текущий exit через socks + его состояние в ledger (open/refused), direct IP, `cfg.ipMode`, `torHosts`, модель по умолчанию для проба.

Флаг `--json`: одна строка JSON `{"mode","torRunning","torMode","bootstrap","exit","direct","bridgeUp"}` (используется VS Code-расширением; `exit`/`direct` — свежие замеры через curl).

### R6. Состояние и совместимость с миграционным shim

Новые поля в `~/.config/opencode/unlimited.json`: `torSocksPort`, `torControlPort`, `torMode` (`"managed"|"system"|"browser"`), `torHosts` (массив), `torExit`, `torExitAt`.

Существующий shim в `getConfig` (из `cd18869`: `ipMode==="tor"` → manual + `stopBridge` + `applyProxy` + `restartService`) **сохраняется для старых конфигов**. Условие shim'а уточняется до `cfg.ipMode === "tor" && !cfg.torSocksPort`: старый тор-конфиг не содержит `torSocksPort` и мигрирует как сейчас; конфиг с `torSocksPort` и `torControlPort` — валидное новое состояние, не мигрируется. Тесты покрывают оба случая (существующий тест shim'а остаётся зелёным).

### R7. Взаимодействие с остальными командами

- `tor on` при активном пуле прокси (`cfg.proxy` — не-tor socks5/http) → отказ: `bad("proxy pool active, run 'proxy off' first")`.
- `unblock`: если `ipMode==="tor"` — одна строка info в начале: «тор включён — сначала попробуй `tor rotate` (новый exit без перезагрузки роутера)». Ядро `unblock` не меняется.
- `status` (существующая): строка route уже печатает `ipMode` — дополнительно при `ipMode==="tor"` печатает `tor exit: <cfg.torExit>`.
- Повторный `tor on` при живом режиме: `info("tor already on, exit <cfg.torExit>")` + вывод `status`, без повторной охоты (если free-модель отвечает 429 — инструмент подсказывает `tor rotate`). Если конфиг `tor`, но процессы мертвы (ребут): восстановление — detect/start тор, бридж, verify; если проб 429 — охота (R3.4).

### R8. Безопасность (не менять ничего глобального)

Только loopback-порты (socks/control/бридж 127.0.0.1), `DataDirectory` 0700, cookie-auth на control port, **никаких** системных прокси/реестра/сетевых настроек — только env конкретного opencode-сервиса (как уже делает `applyProxy`).

### R9. PS1-зеркало

`Cmd-Tor` в `bin/opencode-unlimited.ps1` по образцу `Cmd-Warp`: детект `tor.exe` (кандидаты из старого `lib/tor.js`: PATH, `%LOCALAPPDATA%\Tor`, scoop, chocolatey), managed-запуск `Start-Process tor -f <torrc>`, control-протокол через .NET socket (AUTHENTICATE cookie-hex / SIGNAL NEWNYM / GETINFO bootstrap), охота через `curl.exe --socks5-hostname` (curl есть из Windows 10+), бридж — тот же `proxy-bridge.js` через node (хелперы `Start-Bridge`/`Stop-Bridge`/`Apply-Proxy`/`Restart-Service`/`Get-EgressIp` уже есть в PS1). Локально pwsh нет — проверка: только синтаксис-ревью + зеркальность с JS (требование проекта).

### R10. Документация

README: строки `tor on|off|rotate|status` в таблице команд; секция «How Tor mode works» (split-маршрутизация, охота за чистым exit, почему pубличные выходы часто сгоревшие, `rotate` как альтернатива перезагрузке роутера); troubleshooting-строка «free models 429 through tor → `tor rotate`, затем `tor off` + `unblock`/`proxy pool`».

### R11. VS Code-расширение (ручка)

Каталог `vscode/` в репо, CommonJS, **без npm-зависимостей и без build-шага**:

- `package.json` — манифест расширения: 4 команды `OpenCode Unlimited: Tor On|Off|Rotate|Status` (id `opencodeUnlimited.torOn` и т.д.), настройка `opencodeUnlimited.cliPath` (путь к CLI, по умолчанию `opencode-unlimited` из PATH), `engines.vscode ^1.75.0`, категория «Other».
- `extension.js` (~150 строк):
  - OutputChannel «OpenCode Unlimited»;
  - статус-бар item (лево): каждые 30 с + после каждой команды запускает `tor status --json` и рисует:
    - `mode !== "tor"` → `$(circle-large-outline) tor: off`;
    - `mode === "tor" && torRunning && exit` → `$(lock) TOR: on  <exit>` (зелёный; tooltip: direct IP, тор-режим, bootstrap);
    - `mode === "tor"` но тор/бридж мёртв → `$(warning) tor: broken — on to recover`;
  - клик по item → QuickPick (On / Off / Rotate / Status);
  - команды: `child_process.spawn` CLI c подкомандой, стрим stdout в OutputChannel (открывается при запуске команды), по завершении — перезапрос статуса; защита от параллельного запуска (флаг busy → «already running»).
- `README.md` в `vscode/`: сборка `npx --yes @vscode/vsce package` (артефакт `.vsix` в корне `vscode/`, gitignored) и установка «Developer: Install from VSIX» / `code --install-extension <vsix>`.
- Тесты в suite: синтаксис `node --check vscode/extension.js` + `JSON.parse` манифеста + проверка, что все 4 команды в манифесте зарегистрированы в `extension.js` (grep по id). Живьём: F5/установка vsix — в live-верификации.

## Архитектура

| Единица | Что делает | Зависимости |
|---|---|---|
| `lib/tor.js` (новый файл, код из `c448fa8` с адаптацией) | findTorBinary, detectRunning, startManaged, stopManaged, waitBootstrap, sendNewnym, controlCommand, findFreePort | node:net, fs, child_process |
| `lib/proxy-bridge.js` (расширение) | `--tor-hosts` → `shouldUseTor(host,hosts)`; matched → dialUpstream (socks5h/http), unmatched → direct `net.connect`; без флага — как сейчас | существующий код |
| `cmdTor` в `bin/opencode-unlimited` | оркестрация: hunt (`planNextStep` — чистая функция), бридж, env, verify, ledger, статус | lib/tor.js, egress.js, существующие хелперы |
| `Cmd-Tor` в `.ps1` | зеркало cmdTor | curl.exe, node, .NET socket |
| `vscode/extension.js` + манифест | статус-бар + 4 команды → CLI `tor ...` | vscode API, child_process |

Поток `tor on`: `findTor → detect/start → bootstrap → [exitIp → probe → 200? | NEWNYM]×N → (ok: bridge+env+restart+verify+save) | (fail: rollback+report)`.

## Обработка ошибок

- нет tor-бинаря → `bad` + подсказка, без побочного состояния;
- bootstrap >60 s → `bad("tor bootstrap timed out")` + откат (если запускали — стоп managed);
- probe 429/5xx → rotate (см. R3.4); сетевые ошибки проба считаются как 429 (exit может быть мёртвым);
- порт 8899 занят чужим процессом → `bad` (не убиваем чужие pid; `startBridge` уже умеет перезапускать **свой** бридж);
- любой провал после начала изменений → состояние возвращается к direct (R2);
- общие тайм-ауты: bootstrap 60 s, смена exit 30 s, probe 60 s (тор медленный), всего на `on` ≈3 мин.

## Тесты (suite.test.js, сейчас 26)

1. `shouldUseTor`: `opencode.ai`/`models.opencode.ai` → true; `llm.alem.ai`, `1.2.3.4`, `127.0.0.1` → false.
2. Split-бридж end-to-end (паттерн тестов 320/352): фейковый socks5-сервер + прямой HTTP-сервер на loopback; CONNECT к `opencode.ai` доходит до socks-сервера, запрос к другому хосту — до direct-сервера; leftover-байты сохраняются.
3. `planNextStep`: 200→`ok`; 429→`newnym`; 5xx→`newnym`; попытка ≥ N→`rollback`.
4. `findTorBinary`: `TOR_BIN` → фейковый бинарь; `findFreePort`: занятый предпочтительный порт → другой.
5. `controlCommand`/`sendNewnym` против фейкового control-сервера: «250 OK» → true; «551»/нет порта → false.
6. Миграция: старый тор-конфиг (без `torSocksPort`) → `manual` (существующий тест) + новый (с полями) → не трогаем.
7. `tor off` из мёртвого состояния (cfg tor, процессов нет) → конфиг и env чистые, без краха.

Цель: 33 теста, все зелёные.

## Живая верификация (после реализации, на этой машине)

1. `npm test` зелёный.
2. `tor on` — реальный hunt (может занять 1–3 мин; честный исход, если все выходы сгорели — R3.5); при успехе: `tor status` показывает exit, direct IP остаётся `5.34.82.32`, free-модель отвечает через тор (проверить реальной сессией, с согласованием пользователя — рестарт сервиса затрагивает живые сессии).
3. `tor rotate` → новый exit, без рестарта сервиса.
4. `tor off` → direct IP прежний, бриджа нет, managed-тора нет, сессии работают как до эксперимента.
5. Сборка `vscode/*.vsix` (`npx @vscode/vsce package`), установка в VS Code пользователя, проверка status bar (off → on → exit IP → off).
6. Коммиты + push в `russell1996/OpenCode-Unlimited` (практика пользователя: изменения заливать в GitHub).

## Версия

Minor-бамп `1.0.2 → 1.1.0` в `package.json` и в константе `TOOL_VERSION` (bin/opencode-unlimited, строка 16); если версия дублируется в PS1 — туда тоже.

## Структура каталога после фичи

- `lib/tor.js` (новый)
- `lib/proxy-bridge.js` (расширен: `--tor-hosts`, `shouldUseTor`, `dialDirect`)
- `vscode/package.json`, `vscode/extension.js`, `vscode/README.md` (новые)
- изменения: `bin/opencode-unlimited`, `bin/opencode-unlimited.ps1`, `test/suite.test.js`, `README.md`, `package.json`
