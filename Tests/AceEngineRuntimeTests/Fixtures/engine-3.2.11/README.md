# Ace Stream Engine 3.2.11 Golden Fixtures & Spike Notes

Captured directly from the live `acestream_3.2.11_ubuntu_22.04_x86_64_py3.10` engine running inside the AcePlay Alpine 3.25 (`linux-virt` 7.3.8-0-virt, 4K pages) + Rosetta Linux microVM over `VsockTCPBridge`.

## Verified `.acelive` Transport-File POST Contract (E9)

Both of the following HTTP POST shapes succeed with HTTP 200 on Ace Stream `3.2.11` (no reverse-vsock port `6879` required):

1. **Raw binary POST (recommended):**
   - `POST /ace/getstream?format=json&pid=<pid>`
   - `Content-Type: application/octet-stream`
   - Body: raw `.acelive` / `.torrent` bytes
   - Response: HTTP 200 JSON (`getstream-acelive-post.json`)
2. **Multipart file upload (`file` field):**
   - `POST /ace/getstream?format=json&pid=<pid>`
   - `Content-Type: multipart/form-data` with part name `file`
   - Response: HTTP 200 JSON (same schema as `getstream-acelive-post.json`)

Rejected shapes (HTTP 200 with `{"response": null, "error": "missing content descriptor"}`):
- `multipart/form-data` with field name `data`
- `application/x-www-form-urlencoded` with `data=<base64>`

## Key 3.2.11 Schema Notes (for `AceCore` & contract tests)

- `/webui/api/service?method=get_version` uses top-level key `"result"` (NOT `"response"`):
  `{"result": {"platform": "linux", "version": "3.2.11", "code": 3021100, "websocket_port": 43875}, "error": null}`
- `/ace/getstream`, `/ace/stat/...`, `/ace/cmd/...` use top-level key `"response"`.
- `is_live` and `is_encrypted` are JSON integers (`0` / `1`), not booleans.
- `command_url` stop (`GET <command_url>?method=stop`) returns `{"response": "ok", "error": null}`.
- Polling `stat_url` after stop returns HTTP 200 with `{"response": null, "error": "unknown playback session id"}`.
- Notice the engine emits `Access-Control-Allow-Origin: *`, confirming why `VsockTCPBridge`'s `Host`/`Origin` CSRF guard (E25) is essential.

## Verified `acestreamengine 3.2.11 --help` Cache Flags (E4)

Pinned in `Scripts/build-vm-assets.sh` (without `--bind-all`, per S7):
- `--live-cache-type memory`
- `--live-mem-cache-size 134217728`
- `--live-disk-cache-size 134217728`
- `--vod-cache-type memory`
- `--memory-cache-limit 134217728`
- `--disk-cache-limit 134217728`
- `--disable-sentry`
- `--log-file /dev/stderr`
