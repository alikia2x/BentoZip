# Changelog

All notable changes to BentoZip are documented in this file.

## [Unreleased]

## [1.2.1] - 2026-12-24

### Fixed
- Preserved macOS application bundles (`.app`) and other macOS package/bundle directories (such as `.xcodeproj`, `.xcworkspace`, `.rtfd`, `.framework`, `.bundle`, `.pages`, `.numbers`, `.key`, `.dSYM`, and Finder-created archives with `__MACOSX`) intact when browsing and extracting archives, instead of unwrapping them into their internal contents or double-wrapping them.
- Replaced colliding macOS packages atomically during extraction overwrite rather than merging files into an existing bundle, and rendered package icons, localized kinds, sizes, and drag-out UTIs natively in the file list.

## [1.2.0] - 2026-12-15

### Added
- Added **Compress To…** support across the compression inspector, toolbar Compress menu, `Archive > Compress To…` (`⌘⇧K`) menu bar command, Finder Sync extension context menu, and macOS Services (`Compress To… with BentoZip`).
- Added destination folder selection when using **Compress To…** with **Compress each item separately**, format selection inside the direct Save panel, and persistent `lastSaveDirectory` tracking.

### Fixed
- Prevented Dock reopen from opening a spare empty workspace window when no workspace windows are visible or miniaturized.

## [1.1.2] - 2026-12-03

### Fixed
- Fixed cold launches from Finder (`Open With` / double-click / Finder Sync actions) and subsequent `File > New Window` or Dock reopen commands failing to open any workspace window when SwiftUI suppresses the initial `WindowGroup` scene.
- Ensured closing workspace windows unregisters them immediately, prevented closed or non-workspace windows from being reused or used as cascade anchors, and drained queued Finder actions before the untitled-window check.

## [1.1.1] - 2026-12-02

### Changed
- Redesigned the Setup Assistant with a compact native macOS layout and concise copy.

### Removed
- Removed the setup status pill from the welcome screen.

## [1.1.0] - 2026-12-02

### Added
- Integrated Sparkle 2 automatic updates with EdDSA signature verification, background update checks that prompt when a new version is available, and an automatically generated `appcast.xml` release asset.
- Added a Software Update section in General Settings with toggles for automatic update checking and downloading, last checked timestamp, and manual Check for Updates control.

### Changed
- Modularized `BentoZipCore`, `bento7z` C++ commands, settings and inspector views, and unit test suites, and expanded UI smoke test coverage.

## [1.0.8] - 2026-12-02

### Added
- Guided cold-launch Setup Assistant and a dedicated Integrations settings tab for configuring default archive handlers, Finder context menu extension, system services refresh, and the `bentozip` CLI wrapper.

### Changed
- Unified bundle and App Group identifiers under `com.alikia2x.*` and switched Finder Sync extension IPC to a shared App Group action queue (`group.com.alikia2x.bentozip`) with provisioning profile support in release CI.

### Fixed
- Fixed race conditions and duplicate external-event handling that could open two main windows on cold launch, file open, or Dock reopen.

## [1.0.4] - 2026-11-27

### Changed
- Refined archive and compression inspectors, including a dedicated password dialog and system Quick Look previews.
- Moved list and icon view controls to the toolbar and improved icon view selection and navigation.
- Added a configurable preview size limit and inline loading feedback.
- Updated the website product screenshots and layout.

### Removed
- Removed the archive image gallery.

## [1.0.1] - 2026-11-27

### Added
- Rewritten product website with interactive workflow switcher, macOS ecosystem integration showcase, live GitHub release download widget, and searchable 36-format matrix.
- Rewritten user-first `README.md` with clear Universal download and Developer ID / notarization setup instructions.

### Changed
- Enabled full Developer ID signing and Apple notarization pipeline on `alikia2x/BentoZip` GitHub Releases.

## [1.0.0] - 2026-11-27

### Added
- **Finder-Native Workspace**: `NSOutlineView` list view and adaptive `FinderGridView` icon view with column visibility toggles (Date Modified, Size, Packed, Ratio, CRC32, Kind), path breadcrumbs, live toolbar search, Quick Look (`Space`), and drag-in / drag-out file promises.
- **Wide Format Creation & Extraction**: Create ZIP (AES-256 / ZipCrypto), 7z, TAR, TAR.GZ, TAR.BZ2, TAR.XZ, TAR.ZST, Zstd (`.zst`), Apple Archive (`.aar`), HFS+ `.dmg`, and multi-volume split archives; browse and extract GZIP, BZ2, XZ, ZSTD, RAR, DMG, ISO, XAR/PKG, CAB, WIM, CPIO, LZMA, DEB, RPM, LZH/LHA, SquashFS, VMDK, CHM, ARJ, LZ4, Brotli, EPUB/CBZ/CBR, and split volumes.
- **Bundled `bento7z` Engine & Caching**: Persistent `bento7z --server` binary Unix-socket worker with JSONL fallback, native in-place mutations (add, remove, rename, new folder, password update) for ZIP/7z/TAR, automatic CJK legacy filename encoding recovery, and LRU disk caching for compound `.tar.*` archives.
- **Nested Archives & Live Edit Save-Back**: Drill down into archives nested inside archives and automatically re-pack modified entries back into writable archives after external editing.
- **Presets, Vault & Image Gallery**: Reusable compression presets, batch archive operations, macOS Keychain password vault with Touch ID unlock, inline text/image preview, and archive image gallery sheet.
- **System Integration & Automation**: Shortcuts App Intents (`CompressFilesIntent`, `ExtractArchiveIntent`, `ListArchiveIntent`), `bentozip` CLI wrapper installer, macOS Services (`NSServices`), Quick Look preview extension, Finder Sync extension, Spotlight importer extension, and GitHub Releases self-updater.

### Changed
- Universal macOS (`arm64` + `x86_64`) build pipeline with inside-out Developer ID code signing across helpers and sandboxed app extensions.
- Custom trailing inspector drawer with smooth width animation, draggable 240–400 pt resize divider, and zero left-pane shifting.

### Fixed
- Secured custom `bentozip://` URL routing with absolute-path enforcement, action allowlisting, per-user IPC token verification, and confirmation fallback.
- Prevented column overflow and re-entrant `NSOutlineView` layout passes during window and inspector resizing.
