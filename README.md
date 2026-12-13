# Object Data Browser

Object Data Browser 2.4.2 browses S3-compatible storage, AWS S3, Azure Blob Storage and native Google Cloud Storage. The Flutter app runs on Windows, macOS, Linux, Android and iOS. Desktop users can select Python, Go, Rust AWS SDK, [Rust Raw HTTP](docs/rust-raw-engine.md) or Java.

![Object browser in dark mode, with buckets, object listing, and a JSON object's details](docs/screenshots/browser-dark.png)

## What it does

- Browse buckets, folders, objects, and version history. Search, filter, and sort listings.
- Upload and download files with multipart transfers; copy, move, rename, and delete objects.
- Inspect metadata, headers, and tags. Preview highlighted source, images, and static HTML.
- Manage bucket policies, lifecycle rules, versioning, Object Lock, retention, and legal holds where supported.
- Compare benchmark runs, inspect latency and throughput, export CSV or JSON, and check S3 API compatibility across engines.
- Save endpoint profiles, choose startup defaults, and switch between light and dark themes.

On desktop, Azure and native Google Cloud Storage data operations require Python or Go. Rust Raw HTTP supports S3 with access keys and an optional session token. Use an SDK engine for AWS credential providers. Pause, resume and cancel depend on the job and engine. Stopping queued files can leave a request in flight. See the [feature matrix](docs/FEATURE_MATRIX.md) for provider and transfer limits.

## Screenshots

These screenshots use sample data. Select an image to see it at full size.

| Benchmark setup | Live benchmark |
| --- | --- |
| [![Benchmark setup](docs/screenshots/benchmark-configure-light.png)](docs/screenshots/benchmark-configure-light.png) | [![Live benchmark](docs/screenshots/benchmark-run-light.png)](docs/screenshots/benchmark-run-light.png) |

| Results overview | Latency and throughput details |
| --- | --- |
| [![Results overview](docs/screenshots/benchmark-results-light.png)](docs/screenshots/benchmark-results-light.png) | [![Latency and throughput details](docs/screenshots/benchmark-details-light.png)](docs/screenshots/benchmark-details-light.png) |

| Run comparison | S3 compatibility matrix |
| --- | --- |
| [![Run comparison](docs/screenshots/benchmark-history-light.png)](docs/screenshots/benchmark-history-light.png) | [![S3 compatibility matrix](docs/screenshots/benchmark-matrix-light.png)](docs/screenshots/benchmark-matrix-light.png) |

| Jobs and transfer status | Event Log |
| --- | --- |
| [![Jobs with running, paused, completed, and failed statuses, plus multipart upload progress](docs/screenshots/jobs-status-dark.png)](docs/screenshots/jobs-status-dark.png) | [![Event Log with severity filters, retries, and errors](docs/screenshots/event-log-dark.png)](docs/screenshots/event-log-dark.png) |

<details>
<summary>More screenshots: source preview and connection settings</summary>

![Expanded JSON preview with line numbers and object details](docs/screenshots/source-preview-light.png)

![Connection settings with startup defaults and an endpoint profile editor](docs/screenshots/settings-light.png)

</details>

Screenshots show the Windows layout with fictional data. Benchmark figures illustrate the UI; they are not performance measurements. [Regenerate them](docs/screenshots/README.md).

## Download

Get installers and checksums from [GitHub Releases](https://github.com/sndstone/object-data-browser/releases).

### 2.4.2 development prerelease

| Platform | Package |
| --- | --- |
| macOS 13+ on Apple Silicon | [Development DMG](https://github.com/sndstone/object-data-browser/releases/download/v2.4.2/object-data-browser-macos-2.4.2-build7-arm64-dev.dmg) |
| Windows x64 | [Per-user MSI](https://github.com/sndstone/object-data-browser/releases/download/v2.4.2/object-data-browser-windows-2.4.2-x64.msi) or [portable EXE](https://github.com/sndstone/object-data-browser/releases/download/v2.4.2/object-data-browser-windows-2.4.2-build7-x64-portable.exe) |

These downloads are for testing. The Mac app is ad hoc signed and unnotarized. Gatekeeper may block it, and an update may require renewed Keychain authorization or credential re-entry. Both Windows packages are unsigned. See the [release notes and SHA-256 checksums](https://github.com/sndstone/object-data-browser/releases/tag/v2.4.2).

For Linux and Android, see the [2.4.1 downloads](https://github.com/sndstone/object-data-browser/releases/tag/v2.4.1).

## Connect

1. Open **Settings > Connections** and create a profile.
2. Choose S3-compatible, AWS S3, or Azure Blob. Enter the endpoint, region where applicable, and credentials. For Azure account-key authentication, use the account name and access key.
3. **Test**, **Save**, then **Use profile** to browse its buckets or containers. Set the default endpoint separately if you want it selected at startup.

Credentials use the platform's secure store. Profile exports contain endpoint settings only. If secure storage fails, the app marks the profile **Session only** and offers a retry.

## Build from source

Clone the repository and run the build script for your platform:

```sh
git clone https://github.com/sndstone/object-data-browser.git
cd object-data-browser
```

Windows PowerShell:

```powershell
.\scripts\build.ps1 -Platform windows
# Or build an Android test APK:
.\scripts\build.ps1 -Platform android
```

Linux / macOS:

```sh
./scripts/build.sh linux
# On macOS with Xcode:
./scripts/build.sh macos
```

Scripts cache Flutter and engine toolchains under `.tmp/toolchains` and put packages in `dist/`. Flutter is pinned in [`.flutter-version`](.flutter-version). Native platform build tools are still required: Visual Studio with Desktop development with C++ on Windows, Xcode on macOS, or the Flutter Linux desktop dependencies on Linux. Windows builds may request elevation to enable symlinks.

For Android builds on Linux, install the Android SDK and set `ANDROID_HOME` or `ANDROID_SDK_ROOT` first. Windows scripts provision it automatically. See [Android packaging](packaging/android/README.md), [macOS signing](packaging/macos/README.md), and [iOS builds and signing](packaging/ios/README.md) for platform details.

## Development

After bootstrapping, add `.tmp/toolchains/flutter/bin` to your `PATH`. From `apps/flutter_app`:

```sh
flutter pub get
flutter analyze
flutter test
```

The [engine contract tests](tests/contract/README.md) run against each backend. Local MinIO/Azurite checks and their limits are documented in [2.3.0 verification](docs/2.3.0-verification.md); they do not establish live-cloud or physical-device qualification.

| Directory | Contents |
| --- | --- |
| `apps/flutter_app` | Flutter UI and platform adapters |
| `engines` | Python, Go, Rust, and Java backends |
| `contracts` | Shared engine API and transport schema |
| `tests` | Engine contract tests and fixtures |
| `scripts`, `packaging` | Toolchain setup, builds, and installers |

See the [changelog](CHANGELOG.md) for release history and [report an issue](https://github.com/sndstone/object-data-browser/issues) for bugs.
