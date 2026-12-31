# PabloDownload

A native, local-first download manager for Mac. Organize authorized HTTP(S) file downloads in one place, with pause/resume, a persistent queue, scheduling, bandwidth limits, manual checksums, and a simple file browser. A built-in web browser can hand off direct links; the app never automatically transfers browser credentials. The app interface and onboarding are in Spanish.

## Public preview 0.5.1

- **macOS 14+ on Apple Silicon** (built and tested on Apple Silicon with Xcode 27.3). Liquid Glass appearance on compatible systems, a native material fallback on older macOS.
- iOS source is present but no installable iOS build is offered or supported in this preview. Intel Mac is not tested.
- This edition is intentionally local-only. There is no remote NAS, user account, built-in server, SSH access, cloud relay, telemetry, or external download service bundled.
- Downloads start only when the user confirms the new-download form. Default: Downloads; you may choose another accessible folder. No administrator/root privileges required. The app is not sandboxed on macOS and uses normal operating-system file permissions.

## Install / build

The Apple Silicon disk image is an experimental, ad-hoc-signed **non-notarized** build, not a Developer ID/App Store release. Treat the source as the preferred way to evaluate it. Do not disable Gatekeeper or weaken system security. If macOS blocks the downloaded preview, build from the reviewed source with Xcode or wait for a notarized build.

1. Install Xcode 26 or later (Xcode 27.3 was used for this candidate).
2. In the source folder run `bash Scripts/build-mac.sh`. The script prints the temporary output folder, app path and disk image path. Alternatively pass an empty output directory as its first argument.
3. Inspect the built app and run `codesign --verify --deep --strict "/path/to/PabloDownload Public.app"`. Open the locally built app normally. The public app is named PabloDownload Public to avoid replacing an existing private installation.

Open **Ayuda** at any time to see the in-app tutorial; it appears automatically the first time. Paste a direct file URL in **Descargas**, select the destination, confirm the download, and observe progress. Optional notifications can be enabled in **Ajustes**. Access is limited to your operating-system permissions. Download only material you are authorized to access.

## What to expect

Segmented downloads require a known size, HTTP Range support and a strong ETag. Incorrect or inconsistent range responses can trigger a full single-stream retry. Resuming a non-range transfer may restart it. A supplied hash is checked before completion; SHA-256 is recommended. Transfers run while the process remains alive; quitting or suspending the app stops network activity until opened again. The network policy uses reported system path information and may not precisely control every interface.

Manual ZIP, TAR and TAR.GZ extraction uses quotas, path checks, staging and non-overwriting promotion; unsupported archives or questionable paths are rejected. This is not a guarantee against malicious files. Do not open or execute unknown files. Browser cookies are not automatically transferred, and credential-based, POST, blob, DRM-protected, or otherwise restricted downloads may not work. No access-control evasion or DRM bypass is provided. Use HTTPS for sensitive data.

The download queue (including URLs and file paths), browser history and favorites are stored locally; avoid entering secret-bearing links on shared devices. The browser sends traffic directly to the selected website and search terms to its search provider. The public preview uses its own app identifier and queue location to avoid reusing existing private app data.

## Reproduce the checks

`bash Scripts/test.sh` uses temporary directories, synthetic file fixtures and a loopback-only HTTP server (no personal files). It runs policy, range and integrity, extraction, cancellation, progress and recovery checks without opening windows. The separate lifecycle harness is included but intentionally not run by the headless test script. UI and iOS device testing are not claimed for this preview.

## Español

PabloDownload organiza descargas HTTP(S) locales. Pega un enlace directo en Descargas, elige carpeta y pulsa Descargar; consulta Ayuda para el tutorial. Incluye cola, pausa y reanudación, verificación SHA-256 y extracción manual de ZIP/TAR. No contiene conexión a servidores privados y no evita restricciones de acceso. Requiere Mac Apple Silicon con macOS 14 o posterior; compilación preliminar sin notarizar.
