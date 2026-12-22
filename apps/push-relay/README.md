# Push Relay (`@draftet/push-relay`)

Stateless, zero-knowledge **wakeup-only** push notification relay for APNs (iOS) and FCM HTTP v1 (Android).

Both SaaS and self-hosted backends route mobile pushes through this relay so self-hosters do not need Apple Developer or Firebase credentials while preserving end-to-end privacy:

- Only opaque wakeup fields (`mode: "wakeup"`, `platform`, `token`, `notificationId`, `workspaceId`, `serverUrl`, `badge`, `collapseKey`) are accepted by `POST /v1/push`.
- Any content field (`title`, `body`, `snippet`, `message`, etc.) is rejected with HTTP `400 wakeup_only_violation`.
- The woken mobile app fetches the actual notification content directly from its own backend via `GET <serverUrl>/api/notifications/wakeup/<notificationId>` using its authenticated session token.

## Environment Variables

- `HOST` (default `0.0.0.0`)
- `PORT` (default `4100`)
- `RELAY_AUTH_TOKEN` — optional shared bearer token required on `POST /v1/push`
- `RELAY_DRY_RUN` — set to `true` to validate and acknowledge wakeup payloads without calling APNs/FCM
- `APNS_KEY_ID`, `APNS_TEAM_ID`, `APNS_BUNDLE_ID`, `APNS_KEY_P8` (or `APNS_KEY_PATH`), `APNS_SANDBOX`
- `FCM_SERVICE_ACCOUNT_JSON` (or `FCM_SERVICE_ACCOUNT_PATH`)

## Running

```bash
npm start
npm test
```
