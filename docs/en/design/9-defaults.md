## 9. Fixed Deployment Defaults (M0–M3)

1. The gateway defaults to `http://127.0.0.1:8317/v1` and targets `/v1/responses`. Read the Bearer token from `HANU_API_KEY`. Regular sessions default to `transport=auto` and `store=false`.
2. Store sessions under the XDG user data directory, separate from the project. Isolate them by SHA-256 of the canonical absolute launch path ([§3.1](3-dataplanes.md#31-hanu_store-content-addressed-storage--crash-consistent-durability)). `.hanu/config.json` holds project config, not sessions.
3. Use soft TTL `2700 s`, idle TTL `480 s` and a hard tool boundary of `min(soft + 480, 3300) s`. These client-side limits cannot guarantee socket lifetime. Handle early disconnects as in [§3.2](3-dataplanes.md#32-hanu_provider-api-codecs-ws-segmentation--retries).

`hanu probe --model ID` reads the same catalog. In `auto` it checks WS and SSE for Responses and only SSE for Chat. Each check gets one attempt and a 20 s deadline. No check runs Bash. Report API, transport and usage, including `writes` for Kimi. A failed check exits `1`. Missing credentials skip networking and exit `77`.
