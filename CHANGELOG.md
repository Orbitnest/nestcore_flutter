## [1.13.1]

### Fixed — analytics delivery
- **Failed batches are no longer dropped.** A batch that fails to send (no connection, DNS not ready on first launch, timeout, HTTP 408, 429 or 5xx) goes back to the front of the queue and is retried after 5 s, 30 s and 2 minutes, then when the app returns to the foreground. Other 4xx responses are final. Up to 500 undelivered events are kept; past that the oldest are dropped first, never `first_open` or `install_attribution`.
- **Undelivered events survive a kill.** They are saved when a send fails and when the app goes to the background (including a batch still in flight) and are sent first on the next launch. Each event keeps its `event_id`, so a resend the server already has is ignored as a duplicate.
- **`first_open` and `install_attribution` are marked done only once the server has answered for them.** Before, `first_open` was marked when it was queued, so an install whose first request failed never sent it, or its Play referrer `utm_*` / `gclid`. Until the server answers, the event is kept with its marker and sent again on the next launch; the Play referrer is not read twice.
- **One analytics service per project.** Every `NestCoreClient.create()` used to start its own automatic tracking, multiplying `app_open` / `session_start`, splitting sessions and racing on `first_open`. All clients of a project now share one queue, session and lifecycle observer. The first client with `autoTrack: true` turns tracking on (clients with `autoTrack: false` don't turn it off), later clients can add `captureErrors` or `debug`, and disposing a client doesn't stop tracking while another client of the project is alive. The `autoTrack: false` workaround for extra clients is no longer needed but still works.

## [1.13.0]

### Added — automatic analytics
- **Lifecycle events, on by default.** `first_open` (once per install), `app_open` (every cold start and every return to the foreground), and `session_start` / `session_end`. A session is a foreground period; coming back after more than 30 minutes in the background starts a new one. `session_end` carries `duration_ms`. Queued events are sent when the app goes to the background.
- **Every event now carries** `platform` (`ios`, `android`, `web`, `macos`, `windows` or `linux` instead of `flutter`), `app_version`, `sdk_version` (`nestcore_flutter/1.13.0`) and a `device_info` block (model, brand, OS version, locale, time zone, tablet or not, screen size).
- **`NestCoreNavigatorObserver`** sends a `screen_view` for every named page route on push, pop and replace. `screen()` now sends `screen_name` (the standard key) as well as `screen`.
- **Install attribution.** On Android the SDK reads the Google Play Install Referrer once per install, adds `utm_*` and `gclid` to `first_open`, and sends an `install_attribution` event. On iOS 14.3+ it sends the Apple Search Ads (AdServices) token to NestCore, which resolves the campaign with Apple (no ATT prompt needed).
- **Campaigns from links:** `analytics.setCampaign(...)` and `analytics.setCampaignFromUri(uri)` add `utm_*` values to every event for 30 days and send `campaign_open`.
- **`AnalyticsOptions`** on `NestCoreClient.create(analyticsOptions: ...)`: `autoTrack` (default on; `false` turns off all automatic events), `attribution` (default on), `captureErrors` (default off; chains `FlutterError.onError` and `PlatformDispatcher.instance.onError` into `crash` events, keeping your own handlers), `debug` (default off; prints each batch's accepted / rejected counts, rejection reasons and network failures), `appVersion` and `sessionTimeout`.
- `analytics.anonymousId` and `analytics.sessionId`. `NestCoreAnalytics` is now exported.

### Changed
- The package is now a Flutter plugin with a small Android (Kotlin) and iOS (Swift) part for device info and attribution. It adds the Google Play Install Referrer library on Android and weak-links AdServices on iOS. No setup is needed; web and desktop keep working without it.
- Installs that already had an analytics ID from 1.12.0 don't send `first_open` after updating.

## [1.12.0]

### Fixed — analytics anonymous ID survives restarts
- The analytics `anonymous_id` is now created once per install, stored in the keychain (encrypted preferences on Android) and reused on every launch. Before, each launch made a new ID, so one anonymous user counted as a new person every time they opened the app. The session ID is still new per launch.
- Events tracked before the stored ID loads are sent with it. If storage is unavailable, the SDK falls back to an in-memory ID for that launch and keeps sending.

## [1.11.1]

1.11.1: Support dio 5.11 (fixes a compile error: dio 5.10 added `DioExceptionType.transformTimeout`, which the error interceptor's exhaustive switch did not handle). No API changes.

## [1.11.0]

### Changed — sessions are stored per project (branches)
- A NestCore project has a **Production** and a **Development** branch (`my_app` and `my_app__dev`). A dev build and a prod build of the same app on one device no longer overwrite each other's sign-in: the session keys are scoped to the project slug (`nestcore_session@my_app`).
- **No sign-out on upgrade:** a session saved by an earlier version moves to the new keys the first time it is read, only for the project that issued it (the token's `aud` / `iss`). A Development build never picks up the Production session. Tokens without those claims (older servers) are kept as before.
- Point a development build at the Development branch by giving it that branch's anon key (`NESTCORE_ANON_KEY`); the slug comes from the key.

## [1.10.0]

### Added — your own embeddings (NestCore Agent "Sync to NestCore")
- **Client vectors, no provider call, nothing charged.** `memory.add(content, embedding:, model:, dims:)`, `memory.update(id, content:, embedding:, model:)` (a vector only together with new content) and `memory.search(query, queryEmbedding:, model:, dims:)`; `query` may now be `null` when a vector is given. `dims` is checked against the vector length; a vector without `model`, an empty vector or a wrong `dims` throws `ArgumentError` before any request. Search compares only vectors of the same model and size.
- **Trust filter:** `memory.search(..., trust: 'user')` or `trust: ['tool', 'web']` keeps memories whose reserved `metadata.trust` word matches; collection `search` takes the same `trust` (chunks or their document).
- **Batch memory:** `memory.addMany(List<AiMemoryInput>)` (≤ 100, → `List<AiMemoryAddResult>`), `memory.searchMany(List<AiMemoryQuery>)` (≤ 20, → `List<AiMemorySearchResult>`) and `memory.forgetMany(ids:, subjects:)` (→ deleted count). Each added or searched item counts against the plan's memory quota; an invalid item fails the whole call with `400 "item <i>: …"`. `AiMemoryInput` / `AiMemoryQuery` are the item types (and what `add` / `search` send).
- **Collection documents from pre-embedded chunks:** `collections.from(name).addChunks([AiClientChunk(content:, embedding:, metadata:)], model:, dims:, title:, metadata:)`, or `ingest(AiDocumentSource.chunks(...))`. The document is `ready` at once (source ref `client-chunks`). The first client chunks fix the collection's model: another model answers `409`, and text/URL/storage documents then answer `400`.
- **Collection search by vector:** `search(null, queryEmbedding:, model:, dims:)` (the model must be the collection's).

### Added — cloud credits
- `ai.credits()` → `AiCredits` (`available`, `active`, `balanceUsd`, `monthlyCapUsd`, `spentThisMonthUsd`, `ownKeys`, `creditProviders`): whether calls without the project's own provider key can be paid from the workspace's prepaid credit.
- Error code `ErrorCodes.creditsExhausted` (`CREDITS_EXHAUSTED`, 402) and `NestCoreException.isCreditsExhausted`, `creditsReason` (`balance` | `spend_cap`) and `buyUrl` (also on `AiException` and the deprecated `OrbitNestException` alias). Show the message with two actions, open `buyUrl` or add your own key; don't retry.
- `ai.openAiBaseUrl`: `<apiUrl>/api/project/<slug>/ai/openai/v1`, for OpenAI client libraries (anon key as the `apikey` header, the access token as the bearer).

### Added — project errors (since 1.9.0)
- `ErrorCodes.quotaExceeded`, `projectPaused`, `agentProjectRestricted`, `notAnAgentProject`, and `NestCoreException.isProjectPaused` / `upgradeUrl`.

## [1.9.0]

### Changed — OrbitNest is now NestCore
- **The package is renamed `orbitnest_studio_flutter` → `nestcore_flutter`** (repository: https://github.com/Orbitnest/nestcore_flutter). Replace the dependency in your `pubspec.yaml`; the main import is now `package:nestcore_flutter/nestcore_flutter.dart`. Releases of `orbitnest_studio_flutter` stop at 1.8.0.
- Every public `OrbitNest*` type is now `NestCore*`: `NestCoreClient`, `NestCoreAuth`, `NestCoreDatabase`, `NestCoreFunctions`, `NestCoreRealtime`, `NestCoreStorage`, `NestCoreAi`, `NestCoreMemory`, `NestCoreCollections`, `NestCoreException`, `NestCoreConstants`, `NestCoreLogger` (plus the internal `NestCoreHttpClient` / `NestCoreAnalytics`).
- The default API base URL is `https://api.nestcore.io`.
- `.env` settings are `NESTCORE_ANON_KEY`, `NESTCORE_DEBUG`, `NESTCORE_API_TIMEOUT` and `NESTCORE_API_URL`.
- The SDK identifies itself as `X-Client-Info: nestcore-flutter/<version>`; log tags (`NestCore`, `NestCore.HTTP`) and error texts (`NestCoreException(...)`) say NestCore.
- Realtime offers the `nestcore-realtime-v1` / `nestcore.apikey.<key>` / `nestcore.user-jwt.<jwt>` WebSocket subprotocols (the API accepts both these and the old `orbitnest.*` ones).
- Secure-storage keys are now `nestcore_session`, `nestcore_access_token`, `nestcore_refresh_token`, `nestcore_api_key` and `nestcore_project_slug`.

### Compatibility — nothing breaks on upgrade
- **Deprecated aliases:** `OrbitNestClient`, `OrbitNestAuth`, `OrbitNestDatabase`, `OrbitNestFunctions`, `OrbitNestRealtime`, `OrbitNestStorage`, `OrbitNestAi`, `OrbitNestMemory`, `OrbitNestCollections`, `OrbitNestException`, `OrbitNestConstants` and `OrbitNestLogger` are `typedef`s of the new types, so `OrbitNestClient.create(...)`, `on OrbitNestException catch`, `OrbitNestConstants.version` and friends keep compiling (with a deprecation warning).
- **Old import path:** `package:nestcore_flutter/orbitnest_studio_flutter.dart` re-exports the package (deprecated).
- **Old env names:** each `ORBITNEST_*` variable is still read when its `NESTCORE_*` counterpart is unset or empty.
- **Users stay signed in:** on first use the `TokenManager` moves values stored under the old `orbitnest_*` secure-storage keys to the `nestcore_*` keys (only where the new key is empty) and deletes the old keys; sign-out clears both sets.
- The aliases, the old import path and the `ORBITNEST_*` fallback will be removed in a future major version.

## [1.8.0]

### Added — AI data (parity with the Node/Web SDK)
- `client.memory`: `add` (dedupes near-identical memories unless `dedupe: false`), `search` (`similarity`, `score`, `degraded` keyword fallback), `list`, `get`, `update`, `remove`, `forget`, and service-key `subjects` / `reembed`. Typed `AiMemory`, `AiMemoryMatch`, `AiMemorySearchResult`.
- `client.collections`: `create`, `list`, `get`, `update`, `delete`, and `from(name)` → `ingest(AiDocumentSource.text/url/storage, wait: true)` (polls with `waitFor` until `ready`/`failed`, `TIMEOUT` on expiry), hybrid `search` (score, similarity, keyword match, `**` highlight, chunk + document), `listDocuments`, `getDocument`, `remove`, `stats`.
- `client.ai.threads`: `create`, `list`, `get`, `delete`, and `from(id)` → `get`, `update`, `delete`, `messages`, `append` (text, image URL or `AiThreadPart.storage` parts), `run` (a `Stream<ThreadRunEvent>`: `ThreadRunMessage`, `ThreadRunCitation`, `ThreadRunDelta`, `ThreadRunToolCall`, `ThreadRunToolResult`, then `ThreadRunDone` or `ThreadRunError`; cancelling the subscription closes the connection and stops the run) and `runOnce`. Run options: `memory` (true or a `type:id` subject), `collections`, `tools` (`AiThreadTool.memorySearch` / `collectionsSearch`), `maxContextTokens`, model settings.
- `client.ai.traces(...)` (service key): per-call model, tokens, latency, cost and status.
- `from(table)…semantic(column, query, k:, hybridColumn:, minSimilarity:)` keeps the builder's `eq`/`gt`/`inFilter`/`isFilter`… filters and `limit` (as `k`); `database.semantic(table, column, query, filters: [SemanticFilter(...)])` calls it directly. Returns `SemanticResponse` (rows with `_similarity` and `_score`, plus `model`).

### Changed — Database
- `textSearch(column, query, config:, type:)` is now chainable with the other filters instead of throwing `UnsupportedError` (`type`: `websearch` (default), `plain`, `phrase`). New chainable `nearest(column, vector, metric:, limit:)`. Queries that use either run as one parameterized SELECT through the SQL endpoint (identifiers checked and quoted, values bound; RLS applies); `count` is then the number of rows returned. `update()`/`delete()` and `semantic()` refuse builders that use them.

### Internal
- `chatStream` and thread runs share one dart:io SSE helper (same cancel-closes-socket behaviour).

## [1.7.0]

### Added — AI gateway
- `client.ai`: `chat`, `chatStream` (a `Stream<AiStreamEvent>`: text deltas, tool calls, done or error), `embed` (768-dim vectors) and `models`, through the project's own provider keys. Tool calling and image inputs (`AiContentPart.image` with a data URL). Cancelling the stream subscription closes the connection so the server stops generating.
- Billed AI requests are never retried by the retry interceptor (`extra: {'noRetry': true}`).

### Fixed — Database
- **`deleteMany` no longer deletes unrelated rows.** It sent the filter
  *values* as ids (`deleteMany('posts', filters: {'author_id': 12})` ran
  `DELETE … WHERE id = 12`). `delete`/`deleteMany` now delete the rows whose
  columns equal **all** filters, and `count` is the real number of rows deleted.
- **`updateMany` respects its filters** (it ignored them and matched on
  `values['id']`). `update`/`updateMany` update every row matching all filters
  and report the real row count.
- **`from(table)` works.** `execute()`, `insert()`, `update()` and `delete()`
  threw `UnsupportedError`. The builder now calls the API directly.
- **`select()` filters, ordering, paging and columns are honoured.** They were
  sent in PostgREST syntax the API ignores, so every call returned the first
  page of the whole table. Filters now go as `filter=column:operator:value`,
  ordering as `sortBy`/`sortOrder`, paging as `limit` or `from`/`to`; columns
  are projected client-side.
- **Unsupported query features throw instead of returning wrong rows.**
  `contains`, `containedBy`, `overlaps`, `range*`, `textSearch`, `or`, `and`,
  `isNotNull`, more than one `order`, aliased/embedded selects, and `inFilter`
  values containing `,` throw `UnsupportedError`/`ArgumentError` before any
  request. Filter values may contain `:` (timestamps, URLs). `update()`/`delete()` on the builder accept equality filters only and
  refuse to run without a filter.
- **`sql()` works.** It sent `parameters` (the API field is `params`, so every
  parameterised query got 400) and returned the response envelope as a single
  row. It now returns the rows, with `count` = rows affected. `vectorSearch()`
  works again as a result.
- **Concurrent `database.*` calls no longer hang or swap results.** Calls
  were multiplexed through one bloc and settled the first waiting caller.
  Each call now returns its own future.
- **`insertMany()` no longer hits the service-role-only bulk route** (401). It
  inserts one row per request (not atomic) and returns the inserted rows.
- **Upsert throws `UnsupportedError`** instead of silently doing a plain
  insert. `insert(upsert: true)`, `from().upsert()` and
  `from().insert([...])` used to drop all but the first row; a list now
  inserts every row.

### Fixed — Auth & sessions
- **`OrbitNestClient.create(anonKey:)` works without a `.env` asset.** It
  crashed with `NotInitializedError` from flutter_dotenv.
- **An offline cold start no longer logs the user out.** A refresh that fails
  because of the network, a timeout, 408/429 or 5xx keeps the stored session
  and is retried on the next request. Only a refresh the server rejects (4xx)
  clears it.
- **Ordinary 401s no longer fire `onSessionExpired`.** An anonymous caller's
  401, a 401/403 on a retried request, a transient refresh failure, and any
  401 from analytics are returned to the caller instead of signalling "session
  expired". `onSessionExpired` fires only when the server rejects the refresh
  token.
- **No more silent downgrade to the anon key.** A 401 "invalid signature" was
  replayed with the anon key and reported as success.
- **Analytics sends the `apikey` header** with every request, and its 401s no
  longer trigger refresh-token rotation or logout.
- **`resetPassword()` no longer throws after the password was reset.** It
  returns `{email, message}`; the user signs in with the new password.
- **`verifySmsOtp()` updates auth state** (`isAuthenticated`, `currentUser`,
  `onAuthStateChange`), like a password sign-in.
- **`getUser()` returns a `User`** (it cast a `Map` to `User`) and throws
  instead of hanging when no user is signed in.
- **`refreshSession()` throws instead of hanging** when the refresh fails.
- **Requests made while a token refresh is running wait for it** instead of
  going out with the anon key (RLS saw no user); a refresh that fails offline
  keeps sending the user token. The 401 refresh-and-retry now keeps byte
  downloads and uploads working, and reuses a token another call already
  refreshed. Realtime refreshes once and reconnects when the server rejects
  the socket's token (close 4001).

### Added
- `updateUser(currentPassword:)` — the API now requires the current password
  to change the email or password.
- **`auth.verifyEmailChange(code)`.** Changing the email with `updateUser(email:, currentPassword:)` now only sends a code to the new address; call this with that code to apply the change.
- `code` on `enrollMfaTotp`, `regenerateMfaRecoveryCodes` and `unenrollMfa`
  — the API requires a current TOTP/recovery code once MFA is active.
- `auth.deleteUser()` — deletes the signed-in user's account and clears the
  local session.
- `realtime.reconnect()`.

### Fixed — Realtime
- The socket carries the signed-in user's access token and reconnects on
  sign-in/sign-out, so RLS-scoped subscriptions see that user's rows.
- `unsubscribe()` removes the server subscriptions (it sent the bare channel
  name, which matched nothing). `untrack()` sends the gateway's
  `presence.untrack`, so it drops presence without leaving the channel.
- Reconnect backoff now grows while the server is down (it reset to ~1 s).
- Server `error` frames reach `channel.events` as `RealtimeErrorEvent`, and a
  channel's `events` stream only carries its own tables' changes.

### Fixed — Errors
- API error codes and structured fields reach callers. `OrbitNestException`
  (and `AuthException`/`DatabaseException`/`FunctionException`) has a new
  `body` with the parsed error JSON, e.g. `QUOTA_EXCEEDED`'s
  `quota`/`plan`/`limit`/`usage`. `FunctionException` now keeps the API's
  `code` and `message` (it reported `UNKNOWN_FUNCTION_ERROR`).
- **Storage throws `StorageException`.** Every `storage.from(bucket)` request
  method (`upload`, `download`, `list`, `remove`, `createBucket`) throws a
  `StorageException` (an `OrbitNestException`) with the API's `statusCode`,
  `code`, `message` and `body` — e.g. 402 `QUOTA_EXCEEDED`, 403, 404 — instead
  of a raw `DioException`. `download` errors are decoded too.
- 402/403/429 (`QUOTA_EXCEEDED`, `PLAN_REQUIRED`, `MFA_ENROLLMENT_REQUIRED`,
  `SMS_RATE_LIMITED`, `SHARED_EMAIL_RATE_LIMITED`, …) never refresh or end the
  session. A 429 that carries a `code` is not retried.

### Fixed — Other
- `crash()` sends `error_type`, `error_message` and `stack_trace`, so crashes
  group by type.
- `dispose()` flushes queued analytics and closes the session-expired stream.
- Uploads are not retried with an already-sent `FormData` body.
- NestJS validation errors (`message` as a list) no longer crash the error
  interceptor.
- `X-Client-Info` reports the real SDK version.

### Deprecated
- `orbitnest.jobs` (needs the Studio admin API, always 401 from an app) and
  `orbitnest.migrations` (the routes do not exist). Use Studio or the
  OrbitNest CLI. They will be removed.

## [1.6.3]

### Fixed
- **One failing edge function no longer fails every call running beside it.**
  `OrbitNestFunctions` multiplexes concurrent invocations onto a single bloc and
  resolves them from its state stream. The success path routed a result to the
  one pending operation registered for that function name, but the error path
  completed *every* pending operation with whichever function happened to fail.
  An app whose dashboard fans out `get-dashboard`, `get-groups`, `get-insights`
  and one function that had been deleted server-side therefore saw all four
  reported as broken — each carrying the deleted function's name — even though
  three of them returned 200. Failures now settle only their own caller.
  Regression test: `test/functions_error_routing_test.dart`.

## [1.6.2]

### Fixed
- **Users no longer logged out on every app restart after ~15 minutes.** The
  `/auth/refresh` route authenticates off the refresh token in the request body
  and needs no Bearer access token, but `AuthInterceptor` wasn't skipping it.
  On a cold start the stored access token is already expired (15-min TTL), so
  attaching it to the refresh POST made `onRequest` trigger a *proactive*
  refresh that re-entered the very in-flight refresh future the POST belonged
  to — a self-deadlock. The refresh never completed, the session was cleared,
  and the app dropped to the login screen. `/auth/refresh` is now treated as a
  token-less auth endpoint, so the cold-start refresh completes cleanly and an
  active user's session survives for the full refresh-token lifetime. Regression
  test: `test/refresh_endpoint_no_token_test.dart`.

## [1.6.1]

### Fixed
- **Session no longer lost on cold restart after a token refresh race.** The
  AuthBloc's session-refresh handler called `/auth/refresh` directly instead of
  through `TokenManager`'s de-duplicated refresh. Because the backend rotates
  refresh tokens single-use, a refresh that raced a concurrent
  interceptor/proactive refresh could *lose* the race, 401, and then clear the
  session — even though the winning refresh had just persisted a valid rotated
  token. All refresh paths now share one in-flight request, so the race is gone.
  (Most visible right after registration, whose onboarding fires a burst of
  parallel authenticated requests.)
- **Background user reconciliation could clobber a rotated refresh token.**
  `_reconcileStoredUserFromServer` wrote back a session snapshot captured *before*
  its `getUser()` call; if that call refreshed the token, the stale token
  overwrote the rotated one. It now re-reads the latest stored session before
  merging the fresh user.
- **`storeSession` no longer overwrites a valid refresh token with an empty one.**
  A partial payload lacking a refresh token would otherwise make the next cold
  start wipe the whole session; the existing refresh token is now preserved.

## [1.6.0]

### Fixed
- **MFA sign-in challenge is now surfaced.** When an account has a verified MFA
  factor, `signInWithPassword` previously threw `Sign in failed` and dropped the
  server's `challenge_token`, making it impossible to complete an MFA-gated login.
  It now returns `{ mfa_required: true, challenge_token, factors }` (no session) —
  pass `challenge_token` to `verifyMfa(challengeToken:, code:)` to finish signing in.
- **`verifyMfa` now updates auth state.** It previously stored the session token
  but left `isAuthenticated`/`currentUser`/`currentSession` and the
  `onAuthStateChange` stream unchanged, so apps couldn't tell the user had logged
  in. It now transitions to the authenticated state like a normal sign-in.

### Added
- `AuthResponse` now exposes `mfaRequired`, `challengeToken`, `mfaFactors`, and an
  `isMfaRequired` getter.
- New `AuthMfaRequiredState` for apps that drive auth via the BLoC stream directly.

## [1.5.1]

### Changed
- Widened dependency constraints to support the latest stable releases of `flutter_bloc` (9.x), `flutter_dotenv` (6.x), and `flutter_secure_storage` (10.x).
- Raised the `dio` lower bound to `^5.5.0` (required for `DioMediaType`).

### Removed
- Dropped deprecated `flutter_secure_storage` Android cipher options; data migrates automatically.

### Added
- Added an `example/` with a minimal usage sample.

## [1.5.0]

### Added
- **Storage client**: upload, download, list, remove, and `getPublicUrl` with image transforms.

## [1.4.0]

### Added
- **MFA recovery codes**: `verifyMfaEnrollment` now surfaces `recovery_codes`, plus a new `regenerateMfaRecoveryCodes` method.

## [1.3.0]

### Added
- **Multi-factor authentication (TOTP)**, **SMS OTP sign-in**, and **pgvector vector search**.

## [1.2.0]

### Added
- **Migrations client**: trigger server-side migration runs, read status, and display logs (the SDK never executes migrations itself).

## [1.1.0]

### Added
- **Analytics module** with batched event ingestion.

## [1.0.9] - 2026-02-23

### Added
- **Automatic Token Refresh**: Implemented automatic token refresh mechanism that triggers when tokens expire or are within 5 minutes of expiration
- **Error Recovery with Retry**: Added comprehensive retry logic with exponential backoff for network failures (408, 429, 500-504 errors)
- **Query Builder Integration**: Completed BLoC query builder integration with proper error handling

### Improved
- **Token Management**: Enhanced token manager with refresh callback support and automatic refresh detection
- **Network Resilience**: Added RetryInterceptor with configurable retry policies (aggressive, standard, conservative)
- **Authentication Flow**: Improved initialization flow to automatically attempt token refresh on expired tokens
- **Error Messages**: Better error messages for query builder usage

### Fixed
- Token refresh TODO implementation completed
- Query builder now provides clearer error messages when used incorrectly
- Automatic token refresh triggers on app initialization when needed

### Technical Details
- Added `RetryPolicy` class with configurable retry strategies
- Added `RetryInterceptor` for automatic request retry with exponential backoff
- Enhanced `TokenManager` with refresh callback mechanism
- Updated `AuthBloc` to register refresh callback and handle automatic token refresh
- Improved query builder error handling and documentation

## [1.0.8] - Previous Release
- Base implementation with auth, database, and edge functions support
