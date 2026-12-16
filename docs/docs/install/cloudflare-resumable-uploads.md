---
sidebar_position: 101
---

# Cloudflare-safe mobile uploads

This fork provides resumable Android and iOS uploads through Cloudflare Free
Tunnel. It prevents large assets from being sent in one HTTP request.

The server and mobile apps must come from the same version of this fork. Stock
Immich releases do not contain the required session API or native upload engines.

Back up your database and media before changing server images. Do not switch back
and forth while uploads are active. See [Backup and Restore](/administration/backup-and-restore).

## Server

Clone the fork and check out the resumable-upload branch. Build the image from
the repository root:

```bash
git clone https://github.com/leopck/immich.git
cd immich
git switch feat/cloudflare-resumable-uploads
docker build -f server/Dockerfile -t leopck/immich-server:resumable .
```

Use this image for every service that runs the Immich server code. For example,
change the `immich-server` service in your Compose file:

```yaml
services:
  immich-server:
    image: leopck/immich-server:resumable
```

If your deployment runs a separate `immich-microservices` image from this fork,
build and use the same image for that service too. Shared PostgreSQL state and
advisory locks coordinate multiple workers.

Optional settings for both services are:

```yaml
    environment:
      IMMICH_UPLOAD_CHUNK_SIZE_BYTES: 52428800
      IMMICH_UPLOAD_SESSION_TTL_HOURS: 72
```

The defaults are 50 MiB per request and 72 hours before abandoned sessions
expire. Do not raise the chunk size above the smallest proxy request limit in
your path. Keep a margin for request headers and other framing.

Recreate the changed containers. Inspect the startup logs and confirm that the
new session migration completes before connecting the mobile apps.

## Cloudflare

Use the same Cloudflare Tunnel public hostname. No additional hostname,
inbound origin port, VPN, or request-buffering exception is required for the
upload protocol.

Forward traffic to the custom server as usual. Cloudflare must allow the API's
`POST`, `HEAD`, `PATCH`, and `DELETE` requests to reach the origin. The client
sends chunks sequentially. A complete asset no longer has to fit within one
100 MB request.

The apps fall back to the original upload endpoint when the server does not
provide the session API. Other clients, including web and CLI, continue using
the original endpoint.

## Android

Build the app from the fork:

```bash
cd mobile
mise //mobile:checkout
mise //mobile:test
flutter build apk --debug
```

Return to the repository root with `cd ..` before other commands.

The APK is written to `build/app/outputs/flutter-apk/app-debug.apk` when run
from `mobile`. Install that file with `adb install` or the normal Android
sideload process. Android builds and emulator tests require an Android SDK.

Use your Cloudflare URL as the server endpoint in the app. Enable the same backup
settings and operating-system permissions used by the official app.
WorkManager schedules subsequent chunks with your chosen network constraints.

Foreground and background backups use the resumable engine for every file size.

## iOS

Build and sign from a Mac with an active Flutter setup and Xcode 27.1, as
required by the existing UI APIs:
```bash
mise //mobile:checkout
open mobile/ios/Runner.xcworkspace
```

Select your developer team and signing profile in Xcode. Then build and install
to your iPhone. A custom app cannot be installed only by moving an APK-style
file from another platform; iOS requires a signed app and matching provisioning.

Foreground uploads use the resumable engine for every file size. Background
backup uses it for an asset or Live Photo video larger than 50 MiB. Smaller
background files keep the existing `background_downloader` queue.

You must enable **Background App Refresh**. iOS still controls scheduling and
network access. Native background URLSession jobs preserve chunk progress when
the app is suspended or relaunched, but the operating system does not guarantee
immediate completion.

For simulator testing, boot an iPhone simulator on the Mac, then run:

```bash
cd mobile
flutter test integration_test/resumable_upload_test.dart -d <simulator-id>
```

Linux can run the Dart checks, but cannot build Xcode or iOS simulator targets.

## Check your deployment

Test on a separate account before enabling backup on a production library:

1. Upload a video larger than 100 MiB with the app in the foreground.
2. Inspect the network logs. Each `PATCH` request should be at most 50 MiB.
3. Interrupt the network during the video. Reconnect and wait for completion.
4. Close the app during another upload. Reopen it and verify continuation.
5. Repeat the upload while the app is in the background.
6. Confirm the asset checksum, metadata, and duplicate handling on the server.

Run these tests on both platforms and with your real Cloudflare hostname.
Local unit and emulator tests cannot validate your production tunnel.
