# Екранни снимки на SessionDrop.app (критерий 3.7)

Всяка снимка е в две теми: `NN-<име>-light.png` и `NN-<име>-dark.png`.

## Как се правят

- От **работещото приложение** на macOS runner (`macos-latest`, arm64), не от макет: `SessionDropApp --replay mac/Fixtures/recorded/example.jsonl --screenshot-states <папка>`. Режимът рисува съдържанието на popover-а и прозореца за настройки (SwiftUI в `NSHostingView` в прозорец с избрана тема) и излиза с код 0; при грешка излиза с ненулев код.
- **Данните са примерни.** Идват от записан поток на helper-а (`mac/Fixtures/recorded/example.jsonl`) с тестови сесии `sessiondrop-e2e-*`. Имената на машини, потребители, пътища и проекти в него са заменени с измислени (`scripts/oss/sanitize.py`): машината е `devbox`, пътищата са `/home/dev/src/…`. Папката за получени в „Настройки“ е примерна (`/Users/dev/Downloads/SessionDrop`). Езикът е този на macOS на runner-а (английски).
- Състоянията, които са само изглед (без отговор на helper-а): „Качване…“ и прогрес (14, 15), „Сваляне…“ (38), избор на ред, влачене над ред, чакащо съдържание, празни и машинни състояния (25–33). Те са задавани директно на модела.
- Втората машина е показана **само като недостижима**: текстът е истинската грешка на `ssh` към несъществуващ псевдоним (`sessiondrop-no-such-host`: „Could not resolve hostname …“), записана на Devbox. Няма измислени машини и измислени сесии.
- Снимките се правят от workflow `bundle` и се качват в клона `ci-screens/<run_id>`. Тези са от run **50531609550** (клон `ci-screens/50531609550`, commit на кода `4d146ad`).

## Файлове

| Файл | Какво показва | Раздел от design.md |
|---|---|---|
| `01-sessions-default` | design §10.1: idle, busy, waiting, collapsed Фонови (2) | §10.1 |
| `02-sessions-two-machines` | design §10.2: devbox, and a second machine that cannot be reached (real ssh failure) | §10.2 |
| `03-background-expanded` | design §10.3: numbers 1…3 | §10.3 |
| `04-search-active` | design §10.4: search \ | §10.4 |
| `05-search-empty` | design §10.4: no matches | §10.4 |
| `06-row-states` | design §10.5: idle, busy, waiting with waitingFor, and unknown (background group) | §10.5 |
| `07-level-words` | design §10.6: думите за нивата, които записаният поток дава (в реда за въвеждане, като съобщение); „само clipboard“ се вижда в `20-result-clipboard` | §10.6 |
| `08-level-held` | design §10.7: чака одобрение, може да чака одобрение, сесията чака отговор | §10.7 |
| `09-selected-row-keyboard` | design §10.8: ред, избран с клавиатурата (първият) | §10.8 |
| `10-note-field` | design §10.9: полето за бележка е отворено на реда, за който е натиснато „Изпрати“ | §10.9 |
| `11-drag-over-row` | design §10.10: Пусни: Постави | §10.10 |
| `12-drag-over-row-option` | design §10.10: Пусни: Изпрати (⌥) | §10.10 |
| `13-pending-bar` | design §10.11: files | §10.11 |
| `13b-pending-bar-image` | design §10.11: image | §10.11 |
| `13c-pending-bar-text` | design §10.11: text | §10.11 |
| `14-upload-progress` | design §10.12 (view state, no helper data) | §10.12 |
| `15-upload-small` | design §10.12 (view state, no helper data) | §10.12 |
| `16-result-paste` | recorded a-paste-text | §10.13 |
| `17-result-sent` | recorded a-send | §10.13 |
| `18-result-held-expected` | recorded c-send-held (headless session started with --dangerously-skip-permissions) | §10.13 |
| `19-result-held-unknown` | recorded u-send-held (claude -p without permission flags: inbound unknown) | §10.13 |
| `20-result-clipboard` | recorded x-recv + x-deliver-c (session caught before it has any delivery level) | §10.13 |
| `21-result-error` | recorded a-deliver-gone (the session ended after the list was drawn) | §10.14 |
| `22-result-partial` | recorded a-recv (ok) and a-recv-bad (real sha256 mismatch from the helper) | §10.14 |
| `23-result-folder` | folder drop, real code path | §10.14 |
| `24-result-clipboard-empty` | empty clipboard, real code path | §10.14 |
| `25-no-machines` | design §4 | §10.15 |
| `26-connecting` | design §4 | §10.15 |
| `27-no-connection-no-cache` | design §4: the real ssh failure of the missing alias | §10.15 |
| `28-no-connection-stale` | design §4: cached rows, age 3 min | §10.15 |
| `29-no-helper` | design §4 | §10.15 |
| `30-helper-old` | design §4 | §10.15 |
| `31-installing-helper` | design §4 | §10.15 |
| `32-setup-question` | design §4 | §10.15 |
| `33-no-sessions` | design §4 | §10.15 |
| `34-mixed-machines` | design §4: devbox connected, a second machine unreachable | §10.15 |
| `35-received-empty` | design §7 | §10.16 |
| `36-received-grouped` | two sessions sent files; fetched through the recorded responses; new items bold | §10.16 |
| `37-received-large-pending` | only big.bin (105 MB, recorded outbox item): waits for Свали | §10.16 |
| `38-received-downloading` | big.bin while downloading (view state) | §10.16 |
| `39-received-error` | recorded a-fetch-big-missing: the real fetch error of the helper | §10.16 |
| `40-received-tab-badge` | two unseen items: Получени (2) while Сесии is shown | §10.16 |
| `41-settings-machines` | design §10.17: devbox Свързана, the missing alias Няма връзка | §10.17 |
| `42-settings-drop-hotkey` | design §10.17: Изпрати as the drop action | §10.17 |
| `43-settings-received-general` | design §10.17: launch at login on | §10.17 |
| `44-settings-template` | design §10.17: a saved template | §10.17 |
| `45-settings-template-error` | design §10.17 | §10.17 |
| `46-settings-hotkey-conflict` | design §10.17 | §10.17 |

## За проверка от собственика (не се правят автоматично)

| Състояние | Защо |
|---|---|
| `47-notification` | Известието е системно; трябва човек пред Mac-а да види заглавието, тялото и „Покажи във Finder“ (`ACCEPTANCE-MAC.md`). |
| `48-status-item-drag-enter` | Нужно е истинско влачене върху иконата в menu bar; runner-ът не може да го прави (ADR-0003). |
| ред `remote` в `06-row-states` | Remote Control е забранен от политиката на организацията на Devbox, затова няма записана `remote` сесия. Не е измислен. |

## Бележки

- В `20-result-clipboard` вторият ред („no-tmux-pane; socket-disabled“) е `reason` на helper-а, както го връща; design §3 казва да се показва без превод.
- Текстът „Грешка: Грешка при запис на машината“ (22, 39) е преводът на код 5 по design §3 („Грешка при запис на машината“) след префикса „Грешка: “.
- Папката за получени в настройките (41–46) е стойността по подразбиране на runner-а (`/Users/runner/Downloads/SessionDrop`).
- Най-много 5 реда се събират в popover-а без превъртане (максимална височина 560 pt); снимките са подбрани така, че всичко важно да се вижда.
