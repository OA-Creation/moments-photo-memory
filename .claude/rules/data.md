---
paths:
  - "macos/Sources/Moments/**/*.swift"
  - "macos/Sources/MomentsPhone/**/*.swift"
  - "macos/Sources/MomentsShareExtension/**"
  - "macos/MomentsCore/**/{Sync,Sharing,SharingLab,Backup,Film}/**"
  - "macos/Config/**"
  - "scripts/cloudkit_schema.py"
  - "scripts/sharing_lab.py"
  - "docs/sharing-lab.md"
---

# Stored data, sharing and sync

- Every schema change ships a migration and a test that opens a store from the previous schema with data in it.
- Until the owner says that others than the owner and their partner have begun to use the app, no change needs old and new versions to work side by side: don't build, test or review for it.
  An old device that stops and asks for the update is enough. The photos and words the two already have survive every update; if a change can't keep something, ask the owner first.
  A device stops only at a higher sync format, not at a new field: where a save by an older version could lose or spoil words or photos, raise the format. Don't rely on a new field surviving such a save until the sharing lab has confirmed that.
- A change in what a synced field means, or in who may write it, raises the sync format: follow "Raising the sync format" in `docs/architecture.md`.
- A change to `SyncSchema.swift` regenerates `macos/Config/CloudKitSchema.ckdb` (`scripts/cloudkit_schema.py`); Production only grows, and deploying to it needs the owner's go-ahead, before any build that writes it ships.
- A store that cannot be opened is never deleted or overwritten.
  Copy it to a timestamped backup path, start a usable store, and tell the user where the backup is.
- Before a release, upgrade a copy of the previous version's real store on the Mac, never the original (on the handover list).
- A file that keeps people's data says so in a comment line of its own, `// high-risk: <what it keeps>`; `guard.yml` fails when a new one does not say ("High-risk files" in `docs/architecture.md`).
- `macos/Sources/Moments/Sharing/CloudSyncEngine.swift` is close to the 300,000-byte limit of `scripts/check_privacy.py`: put new code in its extension files.
