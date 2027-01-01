# Spotify Jam в Glidify — технический аудит и план реализации

> Статус: **в разработке (Фаза 0 выполнена для read-only / v3 схемы)** (`#218`).  
> Источники (**100% MIT-чисто**, GPL-код из сторонних клиентов не читался и не копировался): код `Glidify`, `docs/SPOTIFY_CONNECT_PROTOCOL.md`, `librespot-org/librespot` (**MIT**: `social_connect_v2.proto` и `connect/src/spirc.rs`), бинарник `soloist 2.0.0.24`, **живой read-only ответ `spclient.wg.spotify.com` (HTTP 200)** и **живая навигация официального Web Player `open.spotify.com/socialsession/<token>`**.  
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
| `social-connect/v2/session_update` (Dealer WS, **JSON**) | `librespot` (MIT, `spirc.rs:202`) + `SPOTIFY_CONNECT_PROTOCOL.md:76,723` | Push-обновления сессии и участников приходят как JSON (обязательно делать fallback для новых enum-значений вроде `WIFI_BROADCAST_CHANGED` и `QUEUE_ONLY_MODE_CONTROL_CHANGED`) |
| `social-connect/v2/broadcast_status_update` | Публичные логи `spclient`/Dealer | События статуса трансляции (можно безопасно игнорировать на MVP) |
| `social_connect_v2.proto` (все номера тегов ниже) | `librespot` (MIT, `protocol/proto/social_connect_v2.proto`) | Точная схема `Session`, `SessionMember`, `SessionUpdate`, `DevicesExposure`, `SessionType`, `SessionUpdateReason`, `DeviceExposureStatus` |
| `ConnectDeviceInfo.isSocialConnect` (field `12`) и `isPrivateSession` (field `11`) | Уже есть в [Connect.swift](../Glidify/SwiftLibrespot/Proto/Connect.swift#L152-L153) | Готовые поля в protobuf регистрации устройства (связано также с `#225` Private Session) |
| `PARTICIPANT_PROMOTED_TO_HOST`, `QUEUE_ONLY_MODE_CONTROL_CHANGED`, `jam_stop_remote_participant_player_offline_timeout`, `playback_control` / `playback_controls` | `soloist 2.0.0.24` | Доп. события и флаги Jam |
| `is_jam_queue`, `jam_session_id` | `soloist 2.0.0.24` | Признаки Jam-очереди в состоянии плеера |

### Точная схема `social_connect_v2.proto` (MIT, `librespot-org/librespot`)

Extracted in `librespot` from Spotify `1.2.52.442` — номера тегов проверены и готовы для `ProtobufWriter` / `ProtobufReader`:

```protobuf
message Session {
    reserved 8;
    int64 timestamp = 1;
    string session_id = 2;
    string join_session_token = 3;
    string join_session_url = 4;
    string session_owner_id = 5;
    repeated SessionMember session_members = 6;
    string join_session_uri = 7;
    bool is_session_owner = 9;
    bool is_listening = 10;
    bool is_controlling = 11;
    bool is_discoverable = 12;
    SessionType initial_session_type = 13;
    optional string host_active_device_id = 14;
}

message SessionMember {
    int64 timestamp = 1;
    string id = 2;
    string username = 3;
    string display_name = 4;
    string image_url = 5;
    string large_image_url = 6;
    bool is_listening = 7;
    bool is_controlling = 8;
}

message SessionUpdate {
    Session session = 1;
    SessionUpdateReason reason = 2;
    repeated SessionMember updated_session_members = 3;
}

message DevicesExposure {
    int64 timestamp = 1;
    map<string, DeviceExposureStatus> devices_exposure = 2;
}

enum SessionType {
    UNKNOWN_SESSION_TYPE = 0;
    IN_PERSON = 3;
    REMOTE = 4;
    REMOTE_V2 = 5;
}

enum SessionUpdateReason {
    UNKNOWN_UPDATE_TYPE = 0;
    NEW_SESSION = 1;
    USER_JOINED = 2;
    USER_LEFT = 3;
    SESSION_DELETED = 4;
    YOU_LEFT = 5;
    YOU_WERE_KICKED = 6;
    YOU_JOINED = 7;
    PARTICIPANT_PROMOTED_TO_HOST = 8;
    DISCOVERABILITY_CHANGED = 9;
    USER_KICKED = 10;
}

enum DeviceExposureStatus {
    NOT_EXPOSABLE = 0;
    NOT_EXPOSED = 1;
    EXPOSED = 2;
}
```

> Важно из `librespot` (`spirc.rs:1832-1877`):  
> - Dealer присылает `social-connect/v2/session_update` в JSON, причём Spotify добавляет новые значения `reason` (например `WIFI_BROADCAST_CHANGED` и `QUEUE_ONLY_MODE_CONTROL_CHANGED` из `soloist 2.0.0.24`). В Swift-декодере `reason` должен быть `String` + helper-enum с `.unknown(String)`, иначе весь пакет отвалится.  
> - Когда `session.host_active_device_id` совпадает с ID нашего устройства, полезно отслеживать смену `session_id` (чтобы другие клиенты не перетягивали воспроизведение при подключении).

### Нужно обязательно подтвердить живым перехватом (Фаза 0)

> Правило проекта из `SPOTIFY_CONNECT_PROTOCOL.md`: **где документация расходится с реальным захватом официального клиента — побеждает захват.** Схема `social_connect_v2.proto` и формат Dealer push уже закрыты через MIT `librespot`, поэтому живой перехват нужен только для тел/URL HTTP-запросов:

1. **Создание Jam** — точный путь (`social-connect/v2/sessions` vs `.../create`), метод (`POST`), JSON или protobuf, поля типа сессии (`initial_session_type`, `is_discoverable`, `playback_controls` / `queue_only_mode`).
2. **Предпросмотр по токену (`info`)** — точный URL (`social-connect/v2/sessions/info/<token>`?), чтобы показать имя хоста и число участников *до* входа.
3. **Вход по токену (`join`)** — точный URL (`social-connect/v2/sessions/join/<token>`?), параметры `local_device_id`, `listening` (`true` = слушать на этом Mac, `false` = только управлять очередью), поведение с `device_id`.
4. **Команды управления (`commands/from/...`)** — точный формат смены `queue_only_mode` / `playback_controls`, кика участника, переключения режима «слушаю / только управляю», удаления/завершения сессии (`DELETE` / `POST` в `v2` vs `v3`).
5. **Проверка новых полей `Session` (после `1.2.52.442`)**: в `soloist 2.0.0.24` есть `logical_playback_identifier` и `playback_control`/`playback_controls` — сверить на живом ответе `current?alt=protobuf` (и проверить, работает ли `Accept: application/json`).
6. **Проверка токенов `Glidify`**: принимает ли `spclient` запросы к `social-connect/v2/*` и `v3/*` с текущей парой `KeymasterSession.accessToken()` + `ClientTokenProvider.token()`.
7. **Dealer-подписка**: прилетают ли фреймы `social-connect/v2/session_update` автоматически на существующий сокет (как `hm://connect-state/v1/cluster`), или требуется отдельная подписка.
8. **Атрибуция в очереди**: передаёт ли `ClusterUpdate` (`ProvidedTrack.metadata`) имя/ID участника, который добавил трек в Jam-очередь.

### Лицензии сторонних проектов (важно для сохранения MIT)

- **`Glidify`**: **MIT** ([LICENSE](../LICENSE)).
- **`librespot-org/librespot`**: **MIT** — можно свободно сверять протокол и `social_connect_v2.proto` (при прямом копировании кода сохранять copyright notice).
- **`iTomKo/Outify`**: **GPL-3.0** — **не копировать и не портировать код**.
- **`devgianlu/go-librespot`**: **GPL-3.0** — **не копировать и не портировать код** (к тому же у нас роль движка выполняет `Soloist`).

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

## 7. Чеклист открытых вопросов (результаты живой проверки Фазы 0)

- [x] **Совместимость токенов `Glidify` (`KeymasterSession` + `ClientTokenProvider`)**: **ДА — `HTTP 200`** на `social-connect/v2/sessions/current`, `v2/sessions/current?alt=protobuf` и `v3/sessions/current` (срабатывает даже с одним `Authorization: Bearer`, в приложении дополнительно идёт `Client-Token`).
- [x] **JSON vs Protobuf**: **`v2` и `v3` отдают полноценный JSON** (`Accept: application/json`), `?alt=protobuf` работает только на `v2` (`v3/sessions/current?alt=protobuf` → `404`). Все поля `v2` — строгое подмножество `v3`.
- [x] **Подтверждённая живая схема `GET /social-connect/v3/sessions/current`** (обезличенно):
  - Базовые: `timestamp`, `session_id`, `join_session_token`, `join_session_url` (`hm://social-connect/v2/sessions/join/<token>`), `join_session_uri` (`spotify:socialsession:<token>`), `session_owner_id`, `session_members[]`, `is_session_owner`, `is_listening`, `is_controlling`, `initialSessionType`, `hostActiveDeviceId`, `maxMemberCount`, `active`, `queue_only_mode`, `wifi_broadcast`, `host_device_info` (`device_id`, `output_device_info`, `device_name`, `device_type`, `is_group`), `is_paused`, `user_capabilities` (`invite`, `remove_participants`, `manage_participant_settings`, `ask_to_upgrade`), `session_config` (`receive_degraded_ads_experience`), `requires_jam_lens`.
  - Только в **`v3`**: `broadcast_mode`, `is_jam_capped`, `is_jam_paused`, `participantVolumeControl`, `redirectCommands`, у участника — `listen_mode`, `is_anonymous`, у `user_capabilities` — `ask_to_upgrade`, у `session_config` — `receive_degraded_ads_experience`.
  - Новые подтверждённые protobuf-теги `v2/sessions/current?alt=protobuf`: `SessionMember.9` (`playback_control`, `2 = LISTEN_AND_CONTROL`), `SessionMember.10` (`is_current_user`), `Session.15` (`max_member_count`), `Session.17` (`active`), `Session.23` (`host_device_info`), `Session.27` (`user_capabilities`), `Session.30` (`session_config`), `Session.31` (`requires_jam_lens`).
- [x] **Официальный endpoint предпросмотра ссылки (`info`)**: подтверждён по трафику `open.spotify.com/socialsession/<token>` — `GET /social-connect/v2/sessions/info/<token>` (у владельца/устаревшего токена отдаёт `404 Session not found`, после чего Web Player делает fallback на `GET /social-connect/v2/sessions/current`).
- [x] **Endpoint входа (`join`)**: `join_session_url` = `hm://social-connect/v2/sessions/join/<token>`; `GET` отдаёт `405 Method Not Allowed`, значит используется `POST` (также `GET /social-connect/v2/sessions/<sid>` и `v3/sessions/<sid>` отдают `405`).
- [x] **Создание Jam (`create`)**: подтверждён в Spotify Desktop + `OPTIONS 204` (`Allow: GET, HEAD, OPTIONS`) — `GET /social-connect/v2/sessions/current_or_new?activate=<true|false>&local_device_id=<id>`.
- [x] **Завершение Jam (`delete`)**: подтверждено живьём — `DELETE /social-connect/v2/sessions/<id>` → **`HTTP 200`**.
- [x] **Выход гостя (`leave`)**: `POST /social-connect/v3/sessions/<id>/leave?reason=USER_INITIATED` (`Allow: OPTIONS, POST`).
- [x] **Переключение `queue_only_mode` / `volume_control`**: подтверждено в Spotify Desktop + `OPTIONS 204` (`Allow: OPTIONS, PUT`) — `PUT /social-connect/v2/sessions/current/queue_only_mode/<enabled|disabled>` и `PUT /social-connect/v2/sessions/current/volume_control/<enabled|disabled>`.
- [x] **Dealer-пуши `social-connect/v2/session_update`**: подтверждено живьём — приходят **без дополнительной подписки** (`reason=sessionDeleted` прилетел через 0.3 мс после `DELETE`).
- [x] **Endpoint кика участника**: подтверждён по бинарнику `Spotify.app` — `POST /social-connect/v3/sessions/<id>/member/<memberId>/kick` (ранее ошибочно вызывался `DELETE v2/.../members/<member>`, отдававший `HTTP 404`).
- [ ] **Какие именно поля приходят в `ProvidedTrack.metadata` для отображения «кто добавил трек»**: проверить при добавлении трека гостем в Jam-очередь.
- [x] **Как ведёт себя `spotify.link` при запросе без браузерного User-Agent**: без браузерного `User-Agent` отдаёт `HTTP 200` (страница-заглушка без ссылки), а с браузерным `User-Agent` — `HTTP 307` → `spotify.app.link` → `HTTP 200` (`~8 КБ` HTML с `open.spotify.com/socialsession/<token>`). Короткие ссылки генерируются через `POST /url-dispenser/v1/generate-url` (`HTTP 201`, поле `shareable_url`).
