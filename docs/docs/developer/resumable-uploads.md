---
sidebar_position: 4
---

# Resumable uploads

This fork adds Android and iOS mobile clients for upstream Immich's IETF RUFH
resumable upload API (`/uploads`). It is designed for large transfers on
unstable networks and reverse proxies with small request limits, including
Cloudflare Free Tunnel.

The existing multipart upload API (`/assets`) remains available for older
servers and as fallback when `/uploads` returns 404.

## Protocol

The client calculates SHA-1 for the whole file before uploading and targets
upstream Immich's `/uploads` endpoints (`AssetUploadController`):

```text
POST /uploads     -> Location: /api/uploads/<id>, Upload-Limit (0-byte start)
HEAD /uploads/:id -> authoritative Upload-Offset, Upload-Length, Upload-Complete
PATCH /uploads/:id -> append chunk (application/partial-upload) with Upload-Offset & Upload-Complete
DELETE /uploads/:id -> cancel and discard an incomplete upload
```

Each `POST /uploads` sends `Upload-Draft-Interop-Version: 11`,
`Upload-Complete: ?0`, `Upload-Length`, RFC 9651 `Repr-Digest: sha=:<base64>:`,
and RFC 9651 `X-Immich-Asset-Data`.

The client caps each `PATCH` body at 50 MiB (or the server's advertised
`max-append-size` in `Upload-Limit`, whichever is smaller) so every request
stays safely below Cloudflare Free's 100 MB request limit. Each `PATCH` uses
`Content-Type: application/partial-upload`, an exact `Upload-Offset`, and
`Upload-Complete: ?0` until the final chunk sets `Upload-Complete: ?1`.

On the final chunk, upstream `AssetUploadService` validates total size and
full-file SHA-1, finalizes the asset, and returns `{ id, status }`.

Example for a 150 MiB file:

```text
POST  /uploads      (0 bytes, Upload-Complete: ?0, Upload-Length: 157286400) -> 201 Location: /api/uploads/<id>
PATCH /uploads/<id> offset=0         body=50 MiB Upload-Complete: ?0 -> 204 Upload-Offset: 52428800
PATCH /uploads/<id> offset=52428800  body=50 MiB Upload-Complete: ?0 -> 204 Upload-Offset: 104857600
PATCH /uploads/<id> offset=104857600 body=50 MiB Upload-Complete: ?1 -> 200 { id, status }
```

## Concurrency and failure handling

An upload has one authoritative `asset_upload` row in PostgreSQL, serialized by
upstream's lock repository across API workers.

A wrong offset returns HTTP 409 with the authoritative `Upload-Offset`. Clients
reconcile via `HEAD /uploads/:id` before retrying and never treat locally
observed progress as proof that the server committed a chunk.

A timeout after a successful append is safe: the next attempt runs
`HEAD /uploads/:id` and resumes from the committed offset (or completes
immediately when `Upload-Complete: ?1`). Abandoned incomplete uploads are
removed by upstream's cleanup job after `upload.maxAge` (72 hours by default).

## Mobile paths

`ResumableUploadRepository` supplies a common Dart interface and stable task ID.
It forwards file bounds and metadata to native upload engines through Pigeon.
It does not read the complete asset into memory.

- Android persists sequential chunk work through WorkManager.
- iOS persists one background `URLSession` chunk task at a time. Completion
  handling and queue inspection reconcile the next chunk after relaunch.

Foreground callbacks report UI progress, but they are not durability signals.
Both engines store native task state and reconcile with the server when a new
process joins an existing task. Authentication headers are not included in
progress or error logs.

## Server configuration

Upstream Immich controls upload limits through the standard `upload` config
section (in admin config / `immich.json` / `IMMICH_CONFIG_UPLOAD_*`):

| Setting | Default | Purpose |
| --- | --- | --- |
| `upload.maxAppendSize` | `null` (client caps at 50 MiB) | Maximum bytes per `PATCH` append request |
| `upload.maxAge` | `259200` (72 h) | Time before abandoned incomplete uploads expire |

Do not set `upload.maxAppendSize` above the smallest proxy request limit in your
path. Keep a margin for HTTP headers and request framing on Cloudflare Free.

## Limits

Resumability does not guarantee immediate background execution. Android and iOS
still apply battery, connectivity, charging, and background-scheduling rules.
The goal is durable progress across those interruptions, not an unconditional
background network transfer.

The feature covers the matching Android and iOS apps. Web and CLI keep the
original endpoint. iOS background backup uses the new engine for an asset or
Live Photo video larger than 50 MiB. Smaller background files keep the existing
`background_downloader` queue.

## Verification

Run local project checks from the repository root:

```bash
mise //server:ci-unit
mise //mobile:analyze:dart
mise //mobile:test
```

After server API changes, regenerate clients with `mise //:open-api` and check
migration order with `mise //server:migrations verify-order`.

For Android instrumentation tests, use a connected Android emulator or device
and run `./gradlew app:connectedDebugAndroidTest` from `mobile/android`.
For iPhone simulator checks, use a Mac with Xcode 27.1 and the
`integration_test/resumable_upload_test.dart` integration test.

A real Cloudflare deployment still needs a separate acceptance test after the
matching server and mobile clients are installed.
