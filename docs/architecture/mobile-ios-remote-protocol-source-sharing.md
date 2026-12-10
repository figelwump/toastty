# Native iOS `RemoteProtocol` Source Sharing

Status: viable as of 2026-08-11.

## Decision

Keep `Sources/RemoteProtocol/` as the single source-owned wire-contract directory and compile it into an independently named `RemoteProtocol` static framework in both Tuist graphs. The iOS graph references the directory with `../Sources/RemoteProtocol/**`; it does not copy the sources and does not introduce a local Swift package.

Both targets compile with Swift 6. The iOS graph additionally pins complete strict-concurrency checking at the project and shared-target levels. Shared sources remain Foundation-only, enforced from both macOS and iOS protocol-boundary tests.

## Ownership rules

- Add or change wire models only under `Sources/RemoteProtocol/`.
- Keep canonical fixtures under `Tests/RemoteProtocol/Fixtures/v1/`; the iOS tests consume that folder in place.
- A shared-protocol change must pass both the remote iOS tier and the root macOS golden/boundary tier.
- `ToasttyMobileDomain` depends directly on `RemoteProtocol`. App or test targets add a direct dependency and import only when their own source names shared types.
- If a future Tuist/Xcode version stops supporting this external source ownership reliably, stop at generation/build and reconsider the planned local-package fallback. Do not duplicate the protocol sources into `ios/`.
