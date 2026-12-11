import AppKit
import AVKit
import MomentsCore
import SwiftUI
import UniformTypeIdentifiers

/// The chapter's film, played in a sheet: landscape 16:9 only (maple,
/// 12-05), with "Save as Video…", which opens the share menu (AirDrop,
/// Messages and the like) and ends with "Save to Folder…". What is saved
/// is the very file the sheet plays. "Change It" and "Change Style" start
/// from the film playing; earlier versions stay and can be played again.
struct FilmPlayerSheet: View {
    let chapterID: String
    let title: String
    /// Opens another film panel in place of this one.
    var open: (FilmPanel) -> Void
    var onClose: () -> Void
    @State private var player: AVPlayer?
    @State private var anchor = SharingPickerAnchor.Holder()
    private let director = FilmDirector.shared

    var body: some View {
        let film = director.latestFilm(chapterID)
        PaperSheet(title, subtitle: film.map { subtitle(for: $0.version) }) {
            ZStack {
                Paper.well
                if let player {
                    VideoPlayer(player: player)
                }
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("film.player")
        } footer: {
            if let record = director.records[chapterID], record.versions.count > 1 {
                versionMenu(record)
            }
            Spacer(minLength: 12)
            let running: Bool = director.records[chapterID]?.jobID != nil
            Button(String(localized: "Change It")) { open(.revise) }
                .disabled(film == nil || running)
                .accessibilityIdentifier("film.player.revise")
            Button(String(localized: "Change Style")) { open(.restyle) }
                .disabled(film == nil || running || director.folder.script(chapterID, version: film?.version.id) == nil)
                .accessibilityIdentifier("film.player.restyle")
            Button(String(localized: "Close"), action: onClose)
                .keyboardShortcut(.cancelAction)
            Button(String(localized: "Save as Video…")) {
                guard let film else { return }
                FilmVideoSaver.share(film.film, title: title, from: anchor.view)
            }
            .disabled(film == nil)
            .background(SharingPickerAnchor(holder: anchor))
            .accessibilityIdentifier("film.player.save")
        }
        .frame(width: 860)
        .onChange(of: director.latestFilm(chapterID)?.version.id) {
            player?.pause()
            let next = director.latestFilm(chapterID).map { AVPlayer(url: $0.film) }
            player = next
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") { return }
            #endif
            next?.play()
        }
        .onAppear {
            guard let film else { return }
            let player = AVPlayer(url: film.film)
            self.player = player
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") { return }
            #endif
            player.play()
        }
        .onDisappear { player?.pause() }
    }

    /// "Version 3 ▾": the kept versions, newest first, to play an earlier one again.
    private func versionMenu(_ record: FilmChapterRecord) -> some View {
        let shown: String? = record.shownVersion?.id
        return Menu(versionName(record.shownVersion)) {
            ForEach(record.versions) { version in
                Button {
                    director.show(version.id, of: chapterID)
                } label: {
                    let line: String = versionMenuLine(version)
                    if version.id == shown { Label(line, systemImage: "checkmark") } else { Text(line) }
                }
            }
        }
        .fixedSize()
        .accessibilityIdentifier("film.player.versions")
    }

    private func subtitle(for version: FilmChapterRecord.Version) -> String {
        let style = FilmStyle.name(version.style)
        if let model = version.modelLabel, !model.isEmpty {
            return String(format: String(localized: "Film · %@"), "\(style) · \(model)")
        }
        return String(format: String(localized: "Film · %@"), style)
    }

    private func versionMenuLine(_ version: FilmChapterRecord.Version) -> String {
        var parts: [String] = [versionName(version), FilmStyle.name(version.style)]
        if let model = version.modelLabel, !model.isEmpty { parts.append(model) }
        return parts.joined(separator: " · ")
    }

    private func versionName(_ version: FilmChapterRecord.Version?) -> String {
        guard let number = version?.number else { return String(localized: "Earlier Versions") }
        return String(format: String(localized: "Version %lld"), number)
    }
}

/// Shares a film under the chapter's name, and adds "Save to Folder…" as
/// the share menu's last item.
@MainActor
enum FilmVideoSaver {
    /// Kept while the share menu is open; the picker holds its delegate weakly.
    private static var delegate: PickerDelegate?

    static func share(_ film: URL, title: String, from view: NSView?) {
        guard let view, let copy = namedCopy(of: film, title: title) else { return }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") {
            cleanUpTemporaryCopy(copy)
            return
        }
        #endif
        let picker = NSSharingServicePicker(items: [copy])
        let delegate = PickerDelegate(file: copy, title: title)
        Self.delegate = delegate
        picker.delegate = delegate
        picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }

    /// The film as "<chapter>.mp4" in a temporary folder, so whoever gets it
    /// sees the chapter's name rather than "film.mp4".
    static func namedCopy(of film: URL, title: String) -> URL? {
        let folder = FileManager.default.temporaryDirectory.appending(path: "Moments Film \(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        let name = fileName(title)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appending(path: name)
            try FileManager.default.copyItem(at: film, to: copy)
            return copy
        } catch {
            try? FileManager.default.removeItem(at: folder)
            MomentsLog.error(.trips, "film.share-copy", error: error)
            return nil
        }
    }

    /// Removes the temporary `Moments Film <id>` folder holding a single share copy.
    static func cleanUpTemporaryCopy(_ file: URL) {
        let folder = file.deletingLastPathComponent()
        let tempRoot = FileManager.default.temporaryDirectory.standardizedFileURL.path
        let folderPath = folder.standardizedFileURL.path
        guard folderPath.hasPrefix(tempRoot), folder.lastPathComponent.hasPrefix("Moments Film ") else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Sweeps abandoned temporary `Moments Film *` folders from earlier runs.
    static func cleanUpStaleTemporaryCopies(olderThan age: TimeInterval = 3_600, now: Date = .now) {
        let root = FileManager.default.temporaryDirectory
        let manager = FileManager.default
        guard let entries = try? manager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for entry in entries where entry.lastPathComponent.hasPrefix("Moments Film ") && !entry.lastPathComponent.hasPrefix("Moments Film Invite ") {
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if now.timeIntervalSince(modified) >= age {
                try? manager.removeItem(at: entry)
            }
        }
    }

    static func fileName(_ title: String) -> String {
        let cleaned = title.components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (cleaned.isEmpty ? String(localized: "Film") : cleaned) + ".mp4"
    }

    /// Atomically copies `file` to `target` without destroying an existing
    /// destination file if disk space runs out or copying fails.
    static func copyAtomically(from file: URL, to target: URL) throws {
        let manager = FileManager.default
        let destinationFolder = target.deletingLastPathComponent()
        try manager.createDirectory(at: destinationFolder, withIntermediateDirectories: true)
        let staged = destinationFolder.appending(path: ".\(target.lastPathComponent).tmp-\(UUID().uuidString)")
        do {
            try manager.copyItem(at: file, to: staged)
            if manager.fileExists(atPath: target.path) {
                _ = try manager.replaceItemAt(target, withItemAt: staged, backupItemName: nil, options: [])
            } else {
                try manager.moveItem(at: staged, to: target)
            }
        } catch {
            try? manager.removeItem(at: staged)
            throw error
        }
    }

    static func saveToFolder(_ file: URL, title: String, cleanUpTemporary: Bool = false) {
        defer { if cleanUpTemporary { cleanUpTemporaryCopy(file) } }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = fileName(title)
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let target = panel.url else { return }
        do {
            try copyAtomically(from: file, to: target)
        } catch {
            MomentsLog.error(.trips, "film.save-to-folder", error: error)
        }
    }

    private final class PickerDelegate: NSObject, NSSharingServicePickerDelegate, NSSharingServiceDelegate {
        let file: URL
        let title: String
        private var handledBySaveToFolder = false

        init(file: URL, title: String) {
            self.file = file
            self.title = title
        }

        func sharingServicePicker(_ picker: NSSharingServicePicker, sharingServicesForItems items: [Any],
                                  proposedSharingServices proposed: [NSSharingService]) -> [NSSharingService] {
            let file = self.file
            let title = self.title
            let save = NSSharingService(title: String(localized: "Save to Folder…"),
                                        image: NSImage(systemSymbolName: "folder", accessibilityDescription: nil) ?? NSImage(),
                                        alternateImage: nil) { [weak self] in
                self?.handledBySaveToFolder = true
                Task { @MainActor in
                    FilmVideoSaver.saveToFolder(file, title: title, cleanUpTemporary: true)
                    if FilmVideoSaver.delegate === self { FilmVideoSaver.delegate = nil }
                }
            }
            return proposed + [save]
        }

        func sharingServicePicker(_ picker: NSSharingServicePicker, delegateFor sharingService: NSSharingService) -> (any NSSharingServiceDelegate)? {
            self
        }

        func sharingServicePicker(_ picker: NSSharingServicePicker, didChoose service: NSSharingService?) {
            if service == nil {
                Task { @MainActor in
                    FilmVideoSaver.cleanUpTemporaryCopy(self.file)
                    if FilmVideoSaver.delegate === self { FilmVideoSaver.delegate = nil }
                }
            }
        }

        func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
            guard !handledBySaveToFolder else { return }
            Task { @MainActor in
                FilmVideoSaver.cleanUpTemporaryCopy(self.file)
                if FilmVideoSaver.delegate === self { FilmVideoSaver.delegate = nil }
            }
        }

        func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: any Error) {
            guard !handledBySaveToFolder else { return }
            Task { @MainActor in
                FilmVideoSaver.cleanUpTemporaryCopy(self.file)
                if FilmVideoSaver.delegate === self { FilmVideoSaver.delegate = nil }
            }
        }
    }
}
