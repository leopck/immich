---
sidebar_position: 101
---

# Cloudflare-safe mobile uploads

These Android and iPhone builds use Immich's `/api/uploads` API for files
larger than 50 MiB. Smaller files still use multipart uploads. No extra
server endpoint or migration is needed beyond upstream Immich.

Back up your database and media before upgrading server images. See
[Backup and Restore](/administration/backup-and-restore).

## Server

The `v4.0.0-rc.0` tag **does not** contain the upload API. Build this fork
or use a compatible server with [#22385](https://github.com/immich-app/immich/pull/22385)
and the subsequent asset header changes. This build targets upstream
`531fc4a`. The API is still alpha. Test a pinned build on a separate host
with a restored copy of your database and library first.

```bash
git clone https://github.com/leopck/immich.git
cd immich
git switch feat/cloudflare-resumable-uploads
export IMMICH_FORK_REF=$(git rev-parse HEAD)
```

For a new test installation, copy `docker/example.env` to `docker/.env`.
Set a random database password and absolute storage paths. The override
builds and tags the server and machine learning images from the same clean
checkout. It does not publish database or machine learning ports.

```bash
cd docker
compose() { docker compose -f docker-compose.yml -f docker-compose.resumable.yml "$@"; }
compose config --quiet
compose build immich-server immich-machine-learning
compose up -d --wait
compose ps
cd ..
```

The default machine learning image uses the CPU. For Intel GPU testing, set
`export IMMICH_ML_DEVICE=openvino` before building. Enable the `openvino`
extension from `hwaccel.ml.yml` and the `quicksync` or `vaapi` extension
from `hwaccel.transcoding.yml` in the base Compose file. Check device access
in both containers. Enable hardware decoding in Immich for video thumbnails.
The Intel path targets supported 8-bit SDR video. Compare rotated clips and
colors against software output. HDR and 10-bit sources use software.

OpenCL preprocessing is off by default. Test it separately with
`MACHINE_LEARNING_OPENCL_PREPROCESS=true`. The OpenVINO GPU performance hint
defaults to `THROUGHPUT`. To test single-request latency, set
`MACHINE_LEARNING_OPENVINO_PERFORMANCE_HINT=LATENCY`. Recreate the ML
container after changes.

Use the final HTTPS server URL, not a redirect. Sign in again and retry
pending transfers after a login change. The app checks that the saved
upload belongs to the active session before sending more data.

For an existing installation, keep the production project name, storage
mounts, database version and secrets. Apply only the two tested image tags
after checking upstream upgrade instructions. Do not point a new PostgreSQL
major version at an existing data directory. If the upgrade fails, stop new
writes and restore the matching database, media, config and previous images.

The clients cap each append at 50 MiB. To lower that limit to 25 MiB, set
`IMMICH_CONFIG_UPLOAD_MAX_APPEND_SIZE=26214400` on the server and recreate it.
This does not lower the 50 MiB threshold for choosing multipart uploads.

## Cloudflare

Use the same Cloudflare Tunnel public hostname. No additional hostname,
inbound origin port, VPN, or request-buffering exception is required for the
upload protocol.

Allow `POST /api/uploads` and `HEAD` and `PATCH` on `/api/uploads/<id>`.
Do not cache status responses or strip `Location` or `Upload-*` headers.
Check for `Upload-Limit` and `Accept-Patch: application/partial-upload`:

```bash
curl -i -X OPTIONS https://photos.example.com/api/uploads
```

An old server that returns 404 on creation triggers multipart fallback.
That fallback cannot bypass a proxy body limit.

## Android

Install the Android SDK and configure release signing. The Gradle release
build can use a debug key if `mobile/android/key.jks` is absent.
Keep the private keystore and `mobile/android/key.properties` out of Git.
Set `keyAlias`, `keyPassword` and `storePassword` locally. Use the same
release key for all updates. A different key cannot update the official app.

```bash
cd mobile
mise //mobile:checkout
mise //mobile:test
test -s android/key.jks && mise exec -- flutter build apk --release
apksigner verify --print-certs build/app/outputs/flutter-apk/app-release.apk
cd ..
```

Compare the reported SHA-256 certificate fingerprint with your release key
before installing the APK. Do not distribute a debug-signed build.

## iOS

On a Mac with Xcode 27.1, set your team, bundle IDs and App Group in
`mobile/ios/Signing.local.xcconfig`. Use the keys in `Signing.xcconfig`.
Provision the app and both extensions with the same App Group. Set the same
version and build number for all three targets. Increment the build number
before uploading a new archive to TestFlight.

```bash
mise //mobile:checkout
open mobile/ios/Runner.xcworkspace
```

In Xcode, select the Runner scheme and a physical iPhone. Test the signed
app, then use Product → Archive and validate the Release archive. Use your
provisioned distribution method. Do not ship a simulator build.

You must enable **Background App Refresh**. iOS still controls scheduling and
network access. Native background URLSession jobs preserve chunk progress when
the app is suspended or relaunched, but the operating system does not guarantee
immediate completion.

Use a clean simulator. The integration test sets and clears login cookies.
Boot an available iPhone and set `UDID` to its ID from
`xcrun simctl list devices available`.

```bash
cd mobile
mise exec -- flutter test integration_test/resumable_upload_test.dart -d "$UDID"
cd ios
xcodebuild test -workspace Runner.xcworkspace -scheme Runner \
  -destination "id=$UDID" CODE_SIGNING_ALLOWED=NO
```

Linux can run the Dart checks, but cannot build Xcode or iOS simulator targets.

## Check your deployment

Test on a separate account before enabling backup on a production library:

1. Upload a video larger than 100 MiB with the app in the foreground.
2. Inspect the network logs. Each `PATCH` request should be at most 50 MiB.
3. Interrupt the network during the video. Reconnect and wait for completion.
4. Close the app during another upload. Reopen it and verify continuation.
5. Repeat the upload while the app is in the background.
6. Compare the downloaded original byte for byte. Check duplicates, Live
   Photo playback and a small multipart upload. Test cancellation and logout.
7. Check thumbnail generation, face detection and smart search on your target
   hardware. Retain the CPU configuration if acceleration fails these checks.

Run these tests on both platforms and with your real Cloudflare hostname.
Local unit and emulator tests cannot validate your production tunnel.
