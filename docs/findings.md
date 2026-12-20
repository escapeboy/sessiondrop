# SessionDrop — находки от фаза 0 (проучване на живо)

Измерено на Devbox (Debian 12, потребител `dev`, uid 1000) на 19.12.2026.
Версии: **Claude Code 2.1.319**, **tmux 3.3a**. Всички тестови сесии са с име `sessiondrop-e2e-*`, модел Haiku 5.5, `CLAUDE_CONFIG_DIR=~/.claude-alt`. Чужди сесии не са получавали нищо; настройките на машината не са променяни (вж. „Чистота“ най-долу).

Помощни скриптове, с които се възпроизвежда всичко по-долу: `scripts/phase0/e2e.sh` (пуска/чете/поставя/праща само към `sessiondrop-e2e-*`, иначе отказва с код 9) и `scripts/phase0/sockproxy.py` (прокси, което записва трафика на Unix socket).

Документация, прочетена преди измерването: https://code.claude.com/docs/en/cross-session-messaging (свалена 19.12.2026).

---

## 0.1 Откриване на сесиите

### Източници

| # | Източник | Съществува на 2.1.319? | Какво дава |
|---|---|---|---|
| 1 | Inbox socket-и | да | `<dir>/<pid>.sock`, права `0600`, директория `0700`. Името е pid-ът на процеса `claude`. |
| 2 | Процеси `claude` | да | pid, `cwd` (`/proc/<pid>/cwd`), tty, начален час (`/proc/<pid>/stat` поле 22), `CLAUDE_CONFIG_DIR` (`/proc/<pid>/environ`), аргументи |
| 3 | tmux `list-panes -a` | да | `pane_id`, `pane_tty`, сесия, прозорец |
| 4a | `<config>/sessions/<pid>.json` | да | най-богатият източник, вж. по-долу |
| 4b | `~/.claude/jobs/<id>/` | да, но безполезен | съдържа само `tmp/`; няма метаданни за сесия |

**Път на socket-а (разлика спрямо спецификацията).** Измерено и потвърдено в кода на 2.1.319: основният път е `$XDG_RUNTIME_DIR/cc-socks/<pid>.sock`, ако `XDG_RUNTIME_DIR` е зададен, иначе `$TMPDIR` (или `/tmp`) + `/cc-socks/<pid>.sock`. `/tmp/cc-socks-<uid>/` е само резервен път, когато основният е отхвърлен (чужд собственик, споделена директория) или е по-дълъг от 103 байта. На Devbox:

```
$ ls /run/user/1000/cc-socks/        # интерактивни сесии от SSH (има XDG_RUNTIME_DIR)
1115245.sock  1656558.sock  21562.sock
$ ls /tmp/cc-socks/                   # SDK агенти, пуснати без XDG_RUNTIME_DIR
1450758.sock  1646907.sock  ...  3090.sock   # 3090: жива сесия, пусната от `claude remote-control`
```

Поправка след независимата проверка: в първия вариант 3090 беше записан като мъртъв. Той е жив. Името на процеса му е `2.1.319` (пуснат е директно от `~/.local/share/claude/versions/2.1.319 --print --sdk-url …`), затова `pgrep -x claude` не го намира. **Живостта се определя само по `pid` + `procStart` от `sessions/<pid>.json`, никога по името на процеса.** Проверено за всички файлове на 19.12.2026 11:37: 9 живи, 1 мъртъв (`~/.claude/sessions/511841.json`).

Изводът: адаптерът не гадае директорията, а чете `messagingSocketPath` от `sessions/<pid>.json`.

**Config директории.** Всяка config директория има своя `sessions/`. На Devbox има живи сесии в `~/.claude` (по подразбиране), `~/.claude-pricex1`, `~/.claude-alt`, `-c4`, `-c5`. Списъкът с директории = `~/.claude*/sessions/` (glob в домашната папка) ∪ стойностите на `CLAUDE_CONFIG_DIR` от `/proc/<pid>/environ` на процесите, чийто изпълним файл е под `~/.local/share/claude/versions/` (за директории извън домашната папка).

Възпроизвеждане:

```sh
# жива сесия = pid съществува и procStart съвпада (името на процеса не се гледа)
for f in ~/.claude*/sessions/*.json; do p=$(jq -r .pid $f); s=$(jq -r .procStart $f)
  if [ -r /proc/$p/stat ] && [ "$(awk '{print $22}' /proc/$p/stat)" = "$s" ]; then
    echo "LIVE $f comm=$(cat /proc/$p/comm) entry=$(jq -r .entrypoint $f) tmux=$(jq -r .tmux $f)"
  else echo "DEAD $f"; fi; done
tmux list-panes -a -F '#{session_name}:#{window_index}.#{pane_index} #{pane_id} tty=#{pane_tty} pid=#{pane_pid}'
```

### `sessions/<pid>.json` (редактиран пример)

```json
{"pid":1115245,"sessionId":"f3435492-…","cwd":"/home/dev/src/webshop","startedAt":1797672357757,
 "procStart":"557481","version":"2.1.319","peerProtocol":1,
 "peerFeatures":["notify_idle","reply_across_default_dirs","artifact_yield"],
 "kind":"interactive","entrypoint":"cli","pidDomain":"linux:<boot-id>:pid:[4026531836]",
 "tmux":"webshop:@2.%3","messagingSocketPath":"/run/user/1000/cc-socks/1115245.sock",
 "name":"webshop-cf","nameSource":"derived","status":"busy","updatedAt":1797674097904,
 "statusUpdatedAt":1797674097904,"bridgeSessionId":"session_…"}
```

До всеки `.json` стои `<pid>.<sha256>.key`. Това е inbox ключът на сесията (вж. 0.2). **Helper-ът не го чете.**

Полета и как се ползват:

| Поле | Значение (измерено) | Употреба в адаптера |
|---|---|---|
| `pid`, `procStart` | `procStart` = поле 22 на `/proc/<pid>/stat` | сесията е жива само ако pid съществува **и** `procStart` съвпада; иначе файлът е остатък |
| `cwd` | работна директория | `cwd`, `project` |
| `name`, `nameSource` | `user` при `--name`/`/rename`, `derived` при автоматично име (`webshop-cf`) | показвано име: `user` → `name`; `derived` → tmux сесия → последна папка |
| `kind`, `entrypoint` | `claude -p` и SDK агентите са с `kind:"interactive"`, но `entrypoint:"sdk-cli"` | `mode: headless` ⇔ `entrypoint == "sdk-cli"`; `kind` не е надежден |
| `tmux` | `"<сесия>:@<window_id>.%<pane_id>"` или `null` | цел за ниво T; при липса — съвпадение по tty |
| `messagingSocketPath` | път до socket-а | цел за ниво S |
| `status` | `idle`, `busy`, `waiting`, `shell` (наблюдавано) | `state`; `shell` → `busy` |
| `waitingFor` | `"permission prompt"`, `"dialog open"` | показва се; при `waiting` ниво T е забранено (вж. 0.3) |
| `version` | версия на Claude Code | `ccVersion`, тест за съвместимост |

Остатъци: в `~/.claude/sessions/` има файл на мъртъв процес (`511841.json`, от предишно зареждане, различен `pidDomain`).

Сесии от Remote Control: `claude remote-control` (pid 1056, без собствен `sessions/*.json`) пуска дъщерни сесии (напр. 3090) с `entrypoint: sdk-cli`, `tmux: null`, процес с име `2.1.319`. Тях ги води собственикът от claude.ai, затова адаптерът ги показва като `mode: interactive` (подтип `remote`), не като фонови: правилото е „родителският процес е `claude remote-control`“. Режимът им на разрешения идва от родителя (`--permission-mode bypassPermissions` при 1056).

При нормален изход (`/exit`, затваряне на tmux) Claude Code изтрива и `.json`, и socket-а — проверено с 6 тестови сесии. Процесът може да живее още 25–30 s след това (SessionEnd hooks; наблюдение на проверителя), т.е. за кратко има процес без `.json`.

`status` следва реалното състояние със закъснение около 1 s (измерено на всяка секунда: `idle busy busy … busy idle`). **Изключение:** докато сесията още се зарежда (MCP сървъри, hooks; на Devbox 20–80 s), `status` е `idle`, а ходът не започва; съобщение, пристигнало тогава, се обработва след края на зареждането.

---

## 0.2 Socket

### Формат (документация + код + наблюдение)

Документирано: JSON по ред; незадължителен първи ред `{"type":"auth","token":…}` на Linux/macOS; връзка без пълен ред за 30 s се затваря; около 1 000 000 знака лимит.

От кода на 2.1.319 (низове в бинара, функцията за входящи `user` съобщения) и от debug журнала (`--debug-file`, ред `[uds-messaging] Inject messages`):

```
{"type":"user","message":{"role":"user","content":"<текст>"}}
```

Незадължителни полета: `priority` (`now` | `next` | `later`, по подразбиране `next`), `msg_id`, `uuid`, `from`, `session_id` (ако е зададен и не съвпада със сесията, съобщението се изхвърля), `file_attachments` (зад feature flag `tengu_send_file`; не се ползва).

**Наблюдаван реален обмен** между `sessiondrop-e2e-tx` и `sessiondrop-e2e-rx` (`SendMessage`), уловен с прокси пред socket-а на rx (`--messaging-socket-path`, после `mv` + `sockproxy.py`). Запис: `docs/raw/peer-exchange.jsonl` (токенът е заменен с `<redacted>`):

```
{"type":"auth","token":"<redacted>"}
{"msgV":1,"msg_id":"3ebfa974-…","type":"user","message":{"role":"user","content":
 "<cross-session-message from=\"uds:/run/user/1000/cc-socks/2171607.sock\" from-name=\"sessiondrop-e2e-tx\" from-mode=\"prompting\">\nSESSIONDROP-PEER-PING. …\n</cross-session-message>"},
 "priority":"next","from":"uds:/run/user/1000/cc-socks/2171607.sock"}
```

Изводи:
- Изпращащата сесия чете ключа на получателя от `<pid>.<sha>.key` и праща auth ред. На Linux той не е задължителен; съобщенията на helper-а минават без него.
- Сесията **заявява своя режим** с атрибута `from-mode` в обвивката `<cross-session-message>`. Че bypass сесия приема без задържане само съобщение, заявено като `bypass`, е **от документацията и кода, не е измерено** (не сме пращали подправено `from-mode`, и няма да пращаме). **Helper-ът не заявява режим и не ползва обвивката:** helper-ът не е Claude сесия, а подправено `from-mode` би заобиколило защитата, която собственикът управлява с `crossSessionInbound` (принцип 6, раздел 13 въпрос 1).

Възпроизвеждане (външен процес към тестова сесия):

```sh
scripts/phase0/e2e.sh start sessiondrop-e2e-b                     # auto режим по подразбиране
scripts/phase0/e2e.sh msg sessiondrop-e2e-b "[SessionDrop] Отговори само с думата SESSIONDROP-OK-IDLE."
scripts/phase0/e2e.sh cap sessiondrop-e2e-b
```

### Резултат от външен процес (без auth ред, без обвивка)

| Получател | Резултат | Доказателство |
|---|---|---|
| Интерактивна, в покой (auto режим) | **доставено**, започва нов ход; отговор `SESSIONDROP-OK-IDLE` | debug: `Routed user message to queue (priority=next)` |
| Интерактивна, заета (Bash `sleep 20` на преден план) | **доставено между извикванията**: показва се след края на инструмента, отговорът е в същия ход (`SLEPT2 / SESSIONDROP-OK-BUSY2 / DONE-BUSY2`) | pane-ът и `status` на всяка секунда |
| Интерактивна, с отворен въпрос за разрешение | **чака**; въпросът не се засяга; доставя се след отговора (`SESSIONDROP-OK-WAIT`) | pane |
| Интерактивна, `--dangerously-skip-permissions` | **задържано**: диалог „Held message from another session“, по подразбиране Deny; `status: waiting / permission prompt`; причина „The sender did not attest its permission mode and this session bypasses prompts“ | pane |
| `claude -p` stream-json (режим по подразбиране) | **доставено**, отговор `SESSIONDROP-OK-HEADLESS` в потока | `docs/raw/headless-default.out.jsonl`; командата е по-долу |
| `claude -p` stream-json + `--dangerously-skip-permissions` | **задържано без диалог**: събитие `system/peer_message_hold`; debug `held inbound peer message (cause=no-mode-asserted)`; изтичането след `dialogExpiry` (5 мин) е **от документацията, не е измерено** | `docs/raw/headless-bypass.out.jsonl`, `docs/raw/debug-sessiondrop-e2e-q.txt` |
| Интерактивна bypass, задържано и **одобрено** в диалога („Deliver this message to Claude“) | доставено; текстът пристига със скобите `[SessionDrop] …` (прегледът в диалога ги маха само визуално) | pane, `docs/raw/debug-sessiondrop-e2e-h.txt` |
| Интерактивна bypass + `--settings '{"crossSessionInbound":"accept"}'` | **доставено** (`SESSIONDROP-OK-ACCEPT2`) | pane |
| Сесия в процес на зареждане | съобщението се приема веднага, но ходът започва след края на зареждането (наблюдавано ~80 s) | debug: `Routed …` в 10:15:17, отговор в 10:16:37 |

Headless тест:

```sh
tmux new-session -d -s sessiondrop-e2e-p -c <dir> "tail -f /dev/null | claude -p --input-format stream-json \
  --output-format stream-json --verbose --model haiku --name sessiondrop-e2e-p > out.jsonl"
```

**Какво значи това за собственика днес.** Трите интерактивни сесии на собственика на Devbox вървят с `--dangerously-skip-permissions`. Без `crossSessionInbound: accept` всяко „Изпрати“ към тях ще отвори диалог за одобрение в терминала им; без отговор до 5 мин съобщението се губи (пътят остава в clipboard-а по принцип 3).

---

## 0.3 tmux (bracketed paste)

Механизъм: `tmux load-buffer -b <име> -` и `tmux paste-buffer -p -d -b <име> -t <pane>`. Без `send-keys`, без Enter.

| Състояние на сесията | Резултат |
|---|---|
| В покой | текстът е в реда за въвеждане; не е подаден (`status` остава `idle`) |
| Заета | текстът е в реда за въвеждане по време на хода и остава там след края му; не е подаден |
| Отворен въпрос за разрешение (`status: waiting`, `waitingFor: "permission prompt"`) | диалогът не реагира (поставено „4“ не избира опция 4); **текстът се губи** — след затваряне на диалога редът е празен |
| Отворено меню (`/model`; `status: waiting`, `waitingFor: "dialog open"`) | менюто не реагира (буквата `s` в текста не избира „s“); **текстът се губи** |
| Текст с нов ред (`"ред едно\nред две\n"`) | вмъква се като два реда; не е подаден |

**Път до изображение:**

| Какво е поставено (едно поставяне) | Резултат в реда |
|---|---|
| `/…/red.png` | `[Image #1]` — прикачено изображение; моделът казва „Red“ без инструмент |
| `Виж /…/red.png` | остава текст, без прикачване |
| `/…/note.txt /…/red.png` | `[Image #2]/…/note.txt` — изображението е прикачено, **интервалът изчезва, редът се разменя** |
| две поставяния: `/…/red.png`, после `" /…/note.txt"` | `[Image #4] /…/note.txt` — правилно |
| две поставяния: `"/…/note.txt "`, после `/…/red.png` | `/…/note.txt [Image #5]` — правилно |

Изводи: (1) поставяне по време на `waiting` губи текста, затова helper-ът не ползва T, когато `status == "waiting"`; (2) всеки път до изображение се поставя с отделно `paste-buffer`.

---

## 0.4 Идентичност отвътре

Команда, пусната от инструмента Bash на сесията, вижда (интерактивна и `claude -p`):

```
CLAUDECODE=1
CLAUDE_PID=<pid на процеса claude>
CLAUDE_CODE_SESSION_ID=<uuid>
CLAUDE_CODE_MESSAGING_SOCKET=/run/user/1000/cc-socks/<pid>.sock
CLAUDE_CODE_MESSAGING_TOKEN=<таен>
CLAUDE_CODE_ENTRYPOINT=cli | sdk-cli
CLAUDE_CONFIG_DIR=<ако е зададен>
AI_AGENT=claude-code_2-1-319_agent
```

Родителят на shell-а е процесът `claude` (`PPID_COMM=claude`). `TMUX_PANE` се **наследява** от средата, от която е пусната сесията (в `-p` теста беше `%4`, pane-ът на пускащия), затова не се ползва за разпознаване.

`sessiondrop send` разпознава сесията в този ред: `CLAUDE_PID` (+ проверка в `sessions/<pid>.json`) → `CLAUDE_CODE_MESSAGING_SOCKET` → веригата от родители до процес `claude` → `cwd`.

Възпроизвеждане:

```sh
claude -p --model haiku --allowedTools=Bash "Run with Bash and print verbatim: env | grep -E '^(CLAUDE_PID|CLAUDE_CODE_SESSION_ID|CLAUDE_CODE_MESSAGING_SOCKET|CLAUDECODE|CLAUDE_CODE_ENTRYPOINT|TMUX_PANE)=' | sort"
```

---

## 0.5 Четене на файл извън работната директория

| Режим | Файл | Резултат |
|---|---|---|
| auto (по подразбиране в потребителските настройки на Devbox) | извън `cwd` | **пита**: „Allow this read outside the working directories?“ с 4 опции; опции 1 и 2 записват `permissions.blockReadsOutsideWorkingDirectories` в потребителските настройки (тестът избра 3) |
| auto | `<cwd>/.sessiondrop/inbox/…` | не пита; чете |
| bypass (`--dangerously-skip-permissions`, режимът на собственика) | извън `cwd` | не пита; чете |
| default (`--permission-mode default`) | — | не е измерено; собственикът не го ползва |

---

## Чистота

- Тестовите tmux сесии след края: 0 (`tmux ls | grep -c sessiondrop-e2e` → 0).
- `~/.claude/settings.json`, `~/.claude-alt/settings.json`: не са променяни. В auto теста с въпрос за четене е избрана опция 3 („No, ask again“), която не пише настройки; `/model` е затворен с Esc („Kept model as Haiku 5.5“).
- Към чужди сесии не е поставяно и пращано нищо. Описът на чуждите сесии (процеси, `sessions/*.json` без `.key`) е само четене.
- Временният socket `/run/user/1000/sessiondrop-e2e/` и проксито са премахнати.
