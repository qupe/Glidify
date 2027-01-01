# Spotify Jam в Glidify — технический аудит и план реализации

> Статус: **исследование / проект** (код ещё не менялся).  
> Основано на коде `Glidify`, `docs/SPOTIFY_CONNECT_PROTOCOL.md` и проверке бинарника `soloist 2.0.0.24`.  
> Связанная карточка в Kanzo: `#218`.

---

## 1. Главный вывод

Публичного Spotify Web API для Jam **нет**. Но для `Glidify` это не блокер — в приложении уже есть все три внутренних слоя, на которых работает Jam в официальном клиенте:

1. **`SpclientAPI`** ([SpclientAPI.swift](../Glidify/PartnerAPI/SpclientAPI.swift)) — авторизованные запросы к `spclient.wg.spotify.com` с `Authorization: Bearer`, `Client-Token`, `App-Platform: OSX_ARM64` и `Origin: https://xpui.app.spotify.com`. Уже поддерживает и JSON, и `application/x-protobuf` (см. [Protobuf.swift](../Glidify/SwiftLibrespot/Proto/Protobuf.swift)).
2. **`DealerConnection`** ([DealerConnection.swift](../Glidify/SwiftLibrespot/Dealer/DealerConnection.swift)) — живой WebSocket к `dealer.spotify.com`. Топик `social-connect/v2/session_update` уже описан в [SPOTIFY_CONNECT_PROTOCOL.md](./SPOTIFY_CONNECT_PROTOCOL.md#session-updates), а сейчас в `DealerConnection.swift:294` просто попадает в `Unhandled URI`.
3. **`Soloist 2.0.0.24`** — внутри бинарника уже есть встроенная поддержка Social Connect / Jam (`cpp-jam-social_listening_setup_impl`, `use_social_connect_state`, `is_jam_queue`, `jam_session_id`, `social-connect/v2/sessions/current?alt=protobuf`, `social-connect/v3/sessions/.../leave?reason=...`). То есть локальное воспроизведение на Mac уже умеет участвовать в Jam как обычное устройство Connect.

При этом в loopback WebSocket самого Soloist команд управления Jam нет (`play`, `seek`, `set_volume`, `get_queue`, `set_shuffle`, `set_repeat_*`). Значит, **управление сессией Jam идёт отдельно — через `SpclientAPI` + `DealerConnection`**, а `Soloist` просто выступает аудиодвижком с `local_device_id = SoloistEngine.shared.readyDeviceId`.

---

## 2. Что подтверждено, а что нужно снять живым трафиком

### Подтверждено (в `soloist 2.0.0.24` и `docs/SPOTIFY_CONNECT_PROTOCOL.md`)

| Элемент | Где найдено | Детали |
|---|---|---|
| `social-connect/v2/sessions/current?alt=protobuf&local_device_id=<id>` | `soloist 2.0.0.24` | Получение текущей активной Jam-сессии пользователя |
| `social-connect/v2/sessions/<id>/commands/from/...` | `soloist 2.0.0.24` | Префикс команд управления сессией |
| `social-connect/v3/sessions/<id>/leave?reason=...` | `soloist 2.0.0.24` | Выход из сессии с указанием причины |
| `social-connect/v2/session_update` (Dealer WS) | `SPOTIFY_CONNECT_PROTOCOL.md:76,723` | Push-обновления сессии и участников |
| `.socialconnect.Session` | `soloist` + `SPOTIFY_CONNECT_PROTOCOL.md` | `session_id`, `logical_playback_identifier`, `join_session_token`, `join_session_url`, `join_session_uri`, `session_owner_id`, `is_session_owner`, `host_active_device_id`, `is_discoverable`, `is_listening`, `is_controlling`, `session_members` |
| `.socialconnect.SessionMember` | `soloist` + `SPOTIFY_CONNECT_PROTOCOL.md` | `id`, `username`, `display_name`, `image_url`, `large_image_url`, `is_listening`, `is_controlling`, `timestamp` |
| `.socialconnect.PlaybackControl` / `playback_controls` | `soloist 2.0.0.24` | Режимы управления воспроизведением / очередью (`QUEUE_ONLY_MODE_CONTROL_CHANGED`) |
| `SessionUpdateReason` | `soloist` + `SPOTIFY_CONNECT_PROTOCOL.md` | `UNKNOWN_UPDATE_TYPE`, `NEW_SESSION`, `USER_JOINED`, `USER_LEFT`, `SESSION_DELETED`, `YOU_LEFT`, `YOU_WERE_KICKED`, `QUEUE_ONLY_MODE_CONTROL_CHANGED` |
| `is_jam_queue`, `jam_session_id` | `soloist 2.0.0.24` | Признаки Jam-очереди в состоянии плеера |

### Нужно обязательно подтвердить живым перехватом (Фаза 0)

> Правило проекта из `SPOTIFY_CONNECT_PROTOCOL.md`: **где документация расходится с реальным захватом официального клиента — побеждает захват.** Нельзя придумывать номера protobuf-полей и точные URL вслепую.

Перед написанием кода нужно записать через DevTools (`open.spotify.com`) или прокси официального Spotify Desktop/iOS:

1. **Создание Jam** — точный путь (`social-connect/v2/sessions` vs `.../create`), метод, JSON или protobuf, поля типа сессии (`initial_session_type`, `is_discoverable`, права гостей).
2. **Предпросмотр по токену (`info`)** — точный URL, чтобы показать имя хоста и число участников *до* входа.
3. **Вход по токену (`join`)** — точный URL, параметры `local_device_id`, `listening` (`true` = слушать на этом Mac, `false` = только управлять очередью), поведение с `device_id`.
4. **Команды управления (`commands/from/...`)** — точный формат смены `queue_only_mode` / `playback_controls`, кика участника, переключения режима «слушаю / только управляю», удаления/завершения сессии (v2 vs v3).
5. **Точные номера полей protobuf** для `Session`, `SessionMember`, `SessionUpdate`, `PlaybackControl` — плюс проверить, принимает ли `social-connect/v2` ответ в JSON (`Accept: application/json`) или нужен строго `?alt=protobuf`.
6. **Проверка токенов `Glidify`**: принимает ли `spclient` запросы к `social-connect/v2/*` с текущей парой `KeymasterSession.accessToken()` + `ClientTokenProvider.token()`.
7. **Dealer-подписка**: прилетают ли фреймы `social-connect/v2/session_update` автоматически на существующий сокет (как `hm://connect-state/v1/cluster`), или требуется отдельная подписка.
8. **Атрибуция в очереди**: передаёт ли `ClusterUpdate` (`ProvidedTrack.metadata`) имя/ID участника, который добавил трек в Jam-очередь.

---

## 3. Как правильно открывать ссылки на Jam в Glidify

### Форматы ссылок, которые присылают люди

| Формат | Пример | Как разбирать |
|---|---|---|
| Прямая веб-ссылка | `https://open.spotify.com/socialsession/<token>?si=...` | Сразу вытаскивать `<token>` из path, отбрасывая query/fragment |
| Короткая ссылка | `https://spotify.link/<code>` или `https://spotify.app.link/...` | Безопасный HTTP-редирект **без авторизационных заголовков**, белый список хостов (`spotify.link`, `spotify.app.link`, `open.spotify.com`), таймаут 5 с; fallback — парсинг `og:url` / meta-refresh в первых 64 КБ HTML |
| Spotify URI | `spotify:socialsession:<token>` | Парсить через расширение `SpotifyURI` ([PathfinderSearch.swift](../Glidify/PartnerAPI/PathfinderSearch.swift)) |
| Собственная ссылка Glidify | `glidify://jam/join?url=<encoded>` или `glidify://jam/join?token=<token>` | Через `.onOpenURL` в [GlidifyApp.swift](../Glidify/GlidifyApp.swift) |
| Голый токен | `<join_session_token>` | Принимать только в специальном поле «Вставить ссылку или код» после строгой проверки длины/алфавита |

### Куда встраивать открытие ссылок (3 канала)

1. **Прямо внутри Glidify — основной и самый удобный путь**
   - В поповере устройств ([DevicesBarPopoverView.swift](../Glidify/Views/Components/DevicesBarPopoverView.swift)) и на странице устройств ([SpeakersView.swift](../Glidify/Views/SpeakersView.swift)):
     - Секция **Jam** → кнопки **«Начать Jam»** и **«Войти по ссылке…»**.
     - Поле ввода с кнопкой **«Вставить»** (из буфера `NSPasteboard`) и проверкой ссылки на лету.
     - Когда ссылка распознана — сначала показывать **карточку предпросмотра** (хост, количество участников, статус), и только по нажатию **«Присоединиться»** входить в сессию.
   - **Умный перехват в строке поиска**: если пользователь вставил `open.spotify.com/socialsession/...`, `spotify.link/...` или `spotify:socialsession:...` в поиск, показывать сверху карточку-действие **«Присоединиться к Jam»** вместо пустого поиска по тексту. (Позже ту же точку входа можно расширить и на обычные ссылки `track/album/artist/playlist`.)
2. **Системная схема `glidify://` (уже зарегистрирована!)**
   - В [Info.plist](../Glidify/Info.plist) схема `glidify` уже добавлена, а в [GlidifyApp.swift:354](../Glidify/GlidifyApp.swift) уже стоит `.handlesExternalEvents(preferring: ["*"], allowing: ["*"])`, чтобы ссылки не плодили вторые окна.
   - Но самого `.onOpenURL` в коде **сейчас нет** — достаточно добавить один обработчик, который передаёт `glidify://jam/join?...` в `JamService` (плюс пригодится для CLI `glidify jam join <url>`).
3. **Чего НЕ делать по умолчанию**
   - Не перехватывать схему `spotify://` принудительно — на macOS это отберёт ссылки у официального приложения Spotify. Если когда-нибудь понадобится, только как выключенная по умолчанию опция.
   - Universal Links `https://open.spotify.com/...` недоступны сторонним приложениям (домен принадлежит Spotify).

### Поток входа по ссылке (UX + логика)

```text
Вставлен текст / открыт glidify://jam/join
   │
   ▼
JamLinkParser.parse()
   ├── spotify.link / spotify.app.link → чистый GET/HEAD (без Bearer/Client-Token, allowlist хостов, ≤64 КБ)
   ├── open.spotify.com/socialsession/<token> → токен
   ├── spotify:socialsession:<token> → токен
   └── некорректная ссылка → понятная ошибка прямо под полем
   │
   ▼
SocialConnectAPI.sessionInfo(joinToken)
   ├── 404 / 410 → «Ссылка устарела или Jam завершён»
   ├── уже в другом Jam → спросить: «Выйти из текущего и войти в новый?»
   └── ok → карточка предпросмотра (хост, участники, активное устройство)
   │
   ▼
Выбор режима входа:
   ├── «Слушать здесь (Glidify)» → ждём SoloistEngine.waitUntilReady() если ещё грузится → join(localDeviceId = soloistId, listening = true)
   └── «Только управлять очередью» → join(listening = false)
   │
   ▼
JamService сохраняет currentSession → дальнейшие обновления приходят по Dealer (social-connect/v2/session_update)
```

---

## 4. Архитектура в Glidify

Максимально переиспользуем существующую инфраструктуру, не смешивая Jam с логикой `PlayerModel`:

### Новые файлы

1. **`Glidify/PartnerAPI/SocialConnectAPI.swift`**
   - Тонкий клиент поверх `SpotifyCredentials` (как `SpclientAPI`).
   - Методы:
     - `currentSession(localDeviceId:)`
     - `createSession(localDeviceId:discoverable:controls:)`
     - `sessionInfo(joinToken:)`
     - `joinSession(joinToken:localDeviceId:listening:)`
     - `leaveSession(sessionId:reason:)`
     - `deleteSession(sessionId:)` (хост)
     - `kickMember(sessionId:memberId:)` (хост)
     - `updatePlaybackControls(sessionId:controls:)` (хост)
2. **`Glidify/SwiftLibrespot/Proto/SocialConnect.swift`**
   - Минимальный декодер/энкодер wire format для `Session`, `SessionMember`, `SessionUpdate`, `SessionUpdateReason`, `PlaybackControl` поверх уже существующего [Protobuf.swift](../Glidify/SwiftLibrespot/Proto/Protobuf.swift) — без внешних зависимостей.
3. **`Glidify/Store/Services/JamLinkParser.swift`**
   - Чистый парсер + резолвер коротких ссылок `spotify.link` / `spotify.app.link`.
   - Изолированный `URLSession` **без** `Authorization` / `Client-Token`, жёсткий allowlist хостов и лимит редиректов (≤ 5) / размера HTML (≤ 64 КБ).
4. **`Glidify/Store/Services/JamService.swift`**
   - `@MainActor @Observable` сервис внутри `LoggedInSession` (с полным сбросом при logout).
   - Поля: `currentSession`, `pendingInvite`, `isLoading`, `lastError`.
   - Подписывается на `DealerConnection` (`social-connect/v2/session_update`) и `connection` state (на каждый reconnect вызывает `currentSession(localDeviceId:)`).
   - Дедупликация по `timestamp`: игнорирует устаревшие `SessionUpdate`, чтобы список участников не прыгал назад.

### Минимальные изменения существующих файлов

| Файл | Изменение |
|---|---|
| [DealerConnection.swift](../Glidify/SwiftLibrespot/Dealer/DealerConnection.swift) | Добавить `socialSessionUpdateSubject` и обработку `uri.starts(with: "social-connect/v2/session_update")` в `handleMessage` и `handleRequest` |
| `LibrespotSession.swift` / `LibrespotClient.swift` | Пробросить `socialSessionUpdates` наружу |
| [PathfinderSearch.swift](../Glidify/PartnerAPI/PathfinderSearch.swift) | Добавить helper `SpotifyURI.socialSessionToken(from:)` |
| [GlidifyApp.swift](../Glidify/GlidifyApp.swift) | Добавить `.onOpenURL` → разбор `glidify://jam/join?...` |
| [DevicesBarPopoverView.swift](../Glidify/Views/Components/DevicesBarPopoverView.swift) и [SpeakersView.swift](../Glidify/Views/SpeakersView.swift) | Секция Jam: начать / войти по ссылке / участники / копировать ссылку + QR (`CoreImage.CIQRCodeGenerator`) / права гостей / выйти или завершить |
| [AppKitNowPlayingBarView.swift](../Glidify/Views/Components/AppKitNowPlayingBarView.swift) | Компактный индикатор активного Jam рядом с кнопкой устройств (например, число участников) |
| Поиск (`AppKitSearchResultsPageView` / `SearchResultsView`) | При вставке Jam-ссылки показывать карточку «Присоединиться к Jam» |
| Очередь (`AppKitQueuePageView` / `QueueListView`) | Бейдж/аватар «добавил(а)», если подтвердится поле атрибуции в `ClusterUpdate` (Фаза 0) |

---

## 5. Edge-cases и безопасность

- **Хост vs Гость**:
  - Хост видит управление правами гостей (`playback_controls` / `queue_only_mode`), кнопку кика и «Завершить Jam».
  - Гость видит только «Выйти» (и переключение «Слушать здесь / Только управлять», если разрешено).
  - При `YOU_WERE_KICKED` / `SESSION_DELETED` чистить `currentSession` и показывать понятный баннер; локальный `Soloist` при этом не ломать.
- **Какой `device_id` передавать**:
  - Всегда `SoloistEngine.shared.readyDeviceId`, **не** скрытый `player.ownDeviceId` (`spotifly_*`) — иначе звук не пойдёт через Mac.
  - Если `Soloist` ещё запускается при входе по ссылке — дожидаться `waitUntilReady()` либо предложить «Только управлять».
- **Переключение устройств во время Jam**:
  - `ClusterUpdate` остаётся единственным источником истины для трека, позиции и очереди — не дублировать плеер-стейт в `JamService`.
  - Если хост переключает своё воспроизведение между Mac / ПК / телефоном, `host_active_device_id` меняется — это не конец сессии.
  - Не вызывать лишний `transferPlayback` параллельно с `joinSession`, чтобы не словить `403 playback_error`.
- **Сон Mac / смена сети / VPN**:
  - После каждого reconnect `DealerConnection` обязательно перезапрашивать `currentSession(localDeviceId:)`.
- **Ошибки и лимиты**:
  - Просроченная/неверная ссылка, `403` (нет Premium для прослушивания или ограничение хоста), повторное нажатие во время запроса (кнопка в loading-state + поколение запроса, чтобы старый ответ не перезаписал новый).
- **Приватность**:
  - Не писать `join_session_token` и полные invite-ссылки в публичные логи (`OSLog`: `privacy: .private`).
  - Не слать токены аккаунта на домены редиректов (`spotify.link` / `spotify.app.link`).
- **Logout**:
  - Сбрасывать `JamService` полностью при выходе из аккаунта (не выходя при этом насильно из чужих сессий, если пользователь не просил — только отписаться локально).
- **Откат по UI**:
  - QR-код генерировать локально через системный `CoreImage.CIQRCodeGenerator` — никаких сторонних сервисов.

---

## 6. Пошаговый план реализации

### Фаза 0 — Живая разведка протокола (до кода)
- Записать запросы `current`, `create`, `info`, `join`, `leave`/`delete`, `commands` с официального Spotify Desktop/Web (DevTools или прокси).
- Записать 1–2 фрейма `social-connect/v2/session_update` и 1 `ClusterUpdate` во время Jam (проверить поля атрибуции треков в очереди).
- Проверить совместимость токенов `Glidify` (`KeymasterSession` + `ClientTokenProvider`) с `social-connect/v2/*` и формат ответа (JSON vs protobuf).
- Сохранить обезличенные фикстуры в `GlidifyTests/Fixtures/` (без токенов и реальных ID).

### Фаза 1 — Сетевой слой, protobuf и парсер ссылок (+ юнит-тесты)
- `SocialConnect.swift` + тесты на реальных фикстурах Фазы 0.
- `JamLinkParser.swift` + тесты на все форматы ссылок, редиректы `spotify.link` и блокировку чужих доменов.
- `SocialConnectAPI.swift` + тесты с mock `SpotifyCredentials`.
- Расширение `DealerConnection.swift`, `LibrespotSession.swift`, `LibrespotClient.swift`.

### Фаза 2 — Сервис и deep-links
- `JamService.swift` внутри `LoggedInSession` (гидратация на старте, Dealer-обновления, дедупликация по `timestamp`, ресинк после reconnect, очистка при logout).
- `.onOpenURL` в `GlidifyApp.swift` для `glidify://jam/join?...`.

### Фаза 3 — Минимальный UI
- Секция Jam в `DevicesBarPopoverView` и `SpeakersView` (начать / войти по ссылке + кнопка «Вставить» + предпросмотр + участники + копировать ссылку + QR + права + выйти/завершить).
- Умная карточка в поиске при вставке Jam-ссылки.
- Индикатор числа участников на кнопке устройств в `AppKitNowPlayingBarView`.

### Фаза 4 — Очередь и сквозная проверка
- Отображение автора добавленного трека в очереди (если подтвердилось в Фазе 0).
- Ручной тест на двух аккаунтах (официальный Spotify на телефоне + Glidify на Mac):
  1. Создать Jam в Glidify → зайти с телефона по ссылке / QR.
  2. Создать Jam на телефоне → скопировать `spotify.link` → вставить в Glidify (предпросмотр → вход).
  3. Проверить переключение «только очередь», кик участника, завершение хостом, выход гостя.
  4. Проверить переключение Мак ↔ ПК во время Jam и поведение после сна Mac / смены VPN.

---

## 7. Чеклист открытых вопросов (закрыть в Фазе 0)

- [ ] Точные пути и тела запросов `create`, `info`, `join`, `commands`, `delete` / `leave` (`v2` vs `v3`).
- [ ] Поддерживает ли `social-connect/v2` JSON, или везде обязателен `?alt=protobuf`.
- [ ] Точные номера тегов protobuf для `Session`, `SessionMember`, `SessionUpdate`, `PlaybackControl`.
- [ ] Принимает ли `social-connect/v2` текущую связку `KeymasterSession` + `ClientTokenProvider` от `Glidify`.
- [ ] Приходят ли `social-connect/v2/session_update` в `DealerConnection` без дополнительной подписки.
- [ ] Какие именно поля приходят в `ProvidedTrack.metadata` для отображения «кто добавил трек».
- [ ] Как ведёт себя `spotify.link` при запросе без браузерного User-Agent (302 или HTML с meta/OG).
