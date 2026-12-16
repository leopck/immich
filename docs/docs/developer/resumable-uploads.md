---
sidebar_position: 4
---

# Resumable uploads

This fork adds resumable asset uploads for Android and iOS. It is designed for
large transfers on unstable networks and reverse proxies with small request
limits, including Cloudflare Free Tunnel.

The existing multipart upload API remains available for older clients and as
fallback when the server lacks session support. Foreground uploads and Android
background uploads try the resumable API for every file size.

## Protocol

The client calculates SHA-1 for the whole file before uploading. It then creates
one session with `POST /assets/upload-session`. The session stores the filename,
creation metadata, total size, checksum, and current offset in PostgreSQL.

```text
POST session -> session ID + offset + chunk size
HEAD session -> authoritative Upload-Offset
PATCH bytes  -> committed offset advances
HEAD/PATCH   -> retry or reconcile after an interruption
DELETE       -> cancel and discard an incomplete upload
```

The default chunk size is 50 MiB. Each `PATCH` uses
`application/offset+octet-stream` and supplies an exact `Upload-Offset`.
Every request body stays below Cloudflare Free's 100 MB request limit.
Cloudflare evaluates these requests independently; it does not impose a 100 MB
limit on the complete asset.

The final append validates both the declared size and the full-file SHA-1.
The validated file then enters the normal `AssetMediaService.uploadAsset`
pipeline. This preserves duplicate detection, quotas, metadata, Live Photos,
shared links, and asset-processing jobs.

Example for a 150 MiB file:

```text
PATCH offset=0          body=50 MiB -> Upload-Offset: 52428800
PATCH offset=52428800   body=50 MiB -> Upload-Offset: 104857600
PATCH offset=104857600  body=50 MiB -> completed asset ID
```

## Concurrency and failure handling

An upload has one authoritative session in PostgreSQL. Its advisory lock
serializes appends across API workers. The file opens at the expected position,
so the server never loads the asset or an entire chunk into JSON memory.

A wrong offset returns HTTP 409 and the current offset. Clients query the server
before retrying. The client never treats locally observed progress as proof
that the server committed a chunk.

A timeout after a successful append but before the client receives its response
is therefore safe. The next request reconciles first instead of appending
duplicate bytes.

Completed sessions retain their asset ID until expiry. A mobile app can recover
its result when it was terminated between server completion and local database
synchronization. Abandoned incomplete sessions expire after 72 hours by default.
Cleanup removes only their temporary data; it never removes completed assets.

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

The existing environment configuration controls these values:

| Variable | Default | Purpose |
| --- | --- | --- |
| `IMMICH_UPLOAD_CHUNK_SIZE_BYTES` | `52428800` | Advertised maximum append size |
| `IMMICH_UPLOAD_SESSION_TTL_HOURS` | `72` | Time before abandoned sessions expire |

Use a chunk size that leaves room for HTTP headers and other request framing.
Do not set a Cloudflare Free deployment to exactly 100 MiB.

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
