import AppKit
import AVFoundation
import AVKit
import Combine
import MomentsCore
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Pure playback and version-switching helpers for Chapter Film A/B comparison.
enum FilmABPlayback {
    /// Maximum versions rendered as direct horizontal pills before falling back
    /// solely to the compact footer menu.
    static let pillLimit = 6

    static func shouldShowVersionPills(versionCount: Int) -> Bool {
        (2...pillLimit).contains(versionCount)
    }

    /// Chronological order (V1, V2, …) for left-to-right A/B pills and `⌘1`–`⌘6` hotkeys.
    static func orderedVersionsForPills(_ versions: [FilmChapterRecord.Version]) -> [FilmChapterRecord.Version] {
        Array(versions.reversed())
    }

    /// Maps a 1-based hotkey (`⌘1`–`⌘6`) to the matching version ID.
    static func versionID(forShortcutIndex index: Int, in versions: [FilmChapterRecord.Version]) -> String? {
        guard (1...pillLimit).contains(index), versions.count >= 2 else { return nil }
        let ordered = orderedVersionsForPills(versions)
        guard index <= ordered.count else { return nil }
        return ordered[index - 1].id
    }

    /// Clamps a playback timestamp cleanly to a target film's duration so
    /// switching between versions of different lengths never seeks past the end.
    static func clampedTime(_ current: CMTime, targetDuration: CMTime) -> CMTime {
        guard current.isNumeric, current.seconds.isFinite, current.seconds > 0 else { return .zero }
        guard targetDuration.isNumeric, targetDuration.seconds.isFinite, targetDuration.seconds > 0 else {
            return CMTime(seconds: current.seconds, preferredTimescale: 600)
        }
        let ceiling = max(0, targetDuration.seconds - 0.05)
        let seconds = min(current.seconds, ceiling)
        return CMTime(seconds: seconds, preferredTimescale: 600)
    }

    /// Compact pill label showing version index, model (or style), and duration.
    static func pillLabel(for version: FilmChapterRecord.Version, fallbackNumber: Int) -> String {
        let number = version.number ?? fallbackNumber
        var parts: [String] = ["V\(number)"]
        if let model = version.modelLabel, !model.isEmpty {
            parts.append(model)
        } else {
            parts.append(FilmStyle.name(version.style))
        }
        if let seconds = version.seconds, seconds.isFinite, seconds > 0 {
            parts.append("\(Int(seconds.rounded()))s")
        }
        return parts.joined(separator: " · ")
    }

    /// Formats a playback time in `m:ss` for the shared A/B scrubber.
    static func formattedTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let minutes = total / 60
        let remainder = total % 60
        return String(format: "%d:%02d", minutes, remainder)
    }

    /// Chooses two distinct versions (Left A, Right B) when entering split compare.
    static func defaultComparePair(
        for versions: [FilmChapterRecord.Version],
        shownID: String?
    ) -> (left: String, right: String)? {
        guard versions.count >= 2 else { return nil }
        let newest = versions[0].id
        if let shownID, versions.contains(where: { $0.id == shownID }) {
            if shownID == newest {
                return (left: versions[1].id, right: newest)
            }
            return (left: shownID, right: newest)
        }
        return (left: versions[1].id, right: newest)
    }
}

/// Synchronized dual-player controller for Side-by-Side A/B film comparison.
/// Ensures both `AVPlayer`s scrub and play in lockstep while keeping exactly
/// one audio track active at all times so the two tracks never clash.
@MainActor
@Observable
final class FilmSplitSyncController {
    enum AudioSide: String, Equatable, CaseIterable {
        case left
        case right
    }

    var leftVersionID: String?
    var rightVersionID: String?
    private(set) var audioSide: AudioSide = .left
    private(set) var leftPlayer: AVPlayer?
    private(set) var rightPlayer: AVPlayer?
    private(set) var isPlaying = false
    private(set) var currentSeconds: Double = 0
    private(set) var leftDuration: Double = 0
    private(set) var rightDuration: Double = 0

    var maxDurationSeconds: Double {
        max(leftDuration, rightDuration)
    }

    private var timeObserver: Any?
    private weak var observedPlayer: AVPlayer?
    private var loadTask: Task<Void, Never>?

    func configure(
        versions: [FilmChapterRecord.Version],
        shownID: String?,
        urlForVersion: (String) -> URL?,
        initialSeconds: Double,
        autoPlay: Bool
    ) {
        tearDown()
        guard let pair = FilmABPlayback.defaultComparePair(for: versions, shownID: shownID) else { return }
        leftVersionID = pair.left
        rightVersionID = pair.right
        audioSide = .left
        currentSeconds = max(0, initialSeconds.isFinite ? initialSeconds : 0)

        let leftVersion = versions.first { $0.id == pair.left }
        let rightVersion = versions.first { $0.id == pair.right }
        leftDuration = max(0, leftVersion?.seconds ?? 0)
        rightDuration = max(0, rightVersion?.seconds ?? 0)

        if let leftURL = urlForVersion(pair.left) {
            leftPlayer = AVPlayer(url: leftURL)
        }
        if let rightURL = urlForVersion(pair.right) {
            rightPlayer = AVPlayer(url: rightURL)
        }
        applyAudioRouting()
        installTimeObserver()

        let startSeconds = currentSeconds
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.refreshDurations()
            guard !Task.isCancelled else { return }
            self.seek(toSeconds: startSeconds)
            if autoPlay {
                self.play()
            }
        }
    }

    /// Configures pre-built players directly for deterministic headless unit tests.
    func configureForTesting(
        leftVersionID: String,
        rightVersionID: String,
        leftPlayer: AVPlayer,
        rightPlayer: AVPlayer,
        leftDuration: Double,
        rightDuration: Double
    ) {
        tearDown()
        self.leftVersionID = leftVersionID
        self.rightVersionID = rightVersionID
        self.leftPlayer = leftPlayer
        self.rightPlayer = rightPlayer
        self.leftDuration = max(0, leftDuration)
        self.rightDuration = max(0, rightDuration)
        self.audioSide = .left
        self.currentSeconds = 0
        applyAudioRouting()
    }

    func selectLeft(version: FilmChapterRecord.Version, url: URL) {
        guard leftVersionID != version.id else { return }
        let wasPlaying = isPlaying
        let resumeAt = currentSeconds
        removeTimeObserver()
        leftPlayer?.pause()
        leftVersionID = version.id
        leftDuration = max(0, version.seconds ?? 0)
        let next = AVPlayer(url: url)
        leftPlayer = next
        applyAudioRouting()
        installTimeObserver()

        loadTask?.cancel()
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.refreshDurations()
            guard !Task.isCancelled, self.leftPlayer === next else { return }
            let target = FilmABPlayback.clampedTime(
                CMTime(seconds: resumeAt, preferredTimescale: 600),
                targetDuration: CMTime(seconds: self.leftDuration, preferredTimescale: 600)
            )
            await next.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
            guard !Task.isCancelled, self.leftPlayer === next else { return }
            if wasPlaying && !Self.isUITesting {
                next.play()
            }
        }
    }

    func selectRight(version: FilmChapterRecord.Version, url: URL) {
        guard rightVersionID != version.id else { return }
        let wasPlaying = isPlaying
        let resumeAt = currentSeconds
        removeTimeObserver()
        rightPlayer?.pause()
        rightVersionID = version.id
        rightDuration = max(0, version.seconds ?? 0)
        let next = AVPlayer(url: url)
        rightPlayer = next
        applyAudioRouting()
        installTimeObserver()

        loadTask?.cancel()
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.refreshDurations()
            guard !Task.isCancelled, self.rightPlayer === next else { return }
            let target = FilmABPlayback.clampedTime(
                CMTime(seconds: resumeAt, preferredTimescale: 600),
                targetDuration: CMTime(seconds: self.rightDuration, preferredTimescale: 600)
            )
            await next.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
            guard !Task.isCancelled, self.rightPlayer === next else { return }
            if wasPlaying && !Self.isUITesting {
                next.play()
            }
        }
    }

    func setAudioSide(_ side: AudioSide) {
        audioSide = side
        applyAudioRouting()
    }

    func applyAudioRouting() {
        leftPlayer?.isMuted = (audioSide != .left)
        rightPlayer?.isMuted = (audioSide != .right)
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func play() {
        if maxDurationSeconds > 0, currentSeconds >= maxDurationSeconds - 0.1 {
            seek(toSeconds: 0)
        }
        isPlaying = true
        applyAudioRouting()
        guard !Self.isUITesting else { return }
        leftPlayer?.play()
        rightPlayer?.play()
    }

    func pause() {
        isPlaying = false
        leftPlayer?.pause()
        rightPlayer?.pause()
    }

    func seek(toSeconds rawSeconds: Double) {
        let clamped: Double
        if maxDurationSeconds > 0 {
            clamped = min(max(0, rawSeconds), maxDurationSeconds)
        } else {
            clamped = max(0, rawSeconds)
        }
        currentSeconds = clamped
        let requested = CMTime(seconds: clamped, preferredTimescale: 600)
        let leftTarget = FilmABPlayback.clampedTime(
            requested,
            targetDuration: CMTime(seconds: leftDuration, preferredTimescale: 600)
        )
        let rightTarget = FilmABPlayback.clampedTime(
            requested,
            targetDuration: CMTime(seconds: rightDuration, preferredTimescale: 600)
        )
        leftPlayer?.seek(to: leftTarget, toleranceBefore: .zero, toleranceAfter: .zero)
        rightPlayer?.seek(to: rightTarget, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func tearDown() {
        loadTask?.cancel()
        loadTask = nil
        removeTimeObserver()
        leftPlayer?.pause()
        rightPlayer?.pause()
        leftPlayer = nil
        rightPlayer = nil
        isPlaying = false
    }

    private func refreshDurations() async {
        if let leftAsset = leftPlayer?.currentItem?.asset,
           let duration = try? await leftAsset.load(.duration),
           duration.isNumeric, duration.seconds.isFinite, duration.seconds > 0 {
            leftDuration = duration.seconds
        }
        if let rightAsset = rightPlayer?.currentItem?.asset,
           let duration = try? await rightAsset.load(.duration),
           duration.isNumeric, duration.seconds.isFinite, duration.seconds > 0 {
            rightDuration = duration.seconds
        }
        installTimeObserver()
    }

    private func installTimeObserver() {
        removeTimeObserver()
        let leader = (rightDuration > leftDuration) ? (rightPlayer ?? leftPlayer) : (leftPlayer ?? rightPlayer)
        guard let leader else { return }
        observedPlayer = leader
        timeObserver = leader.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.1, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, self.isPlaying, time.isNumeric, time.seconds.isFinite else { return }
                self.currentSeconds = time.seconds
                if self.maxDurationSeconds > 0, time.seconds >= self.maxDurationSeconds - 0.05 {
                    self.pause()
                }
            }
        }
    }

    private func removeTimeObserver() {
        if let token = timeObserver, let observedPlayer {
            observedPlayer.removeTimeObserver(token)
        }
        timeObserver = nil
        observedPlayer = nil
    }

    private static var isUITesting: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("-MomentsUITesting")
        #else
        return false
        #endif
    }
}

/// In-memory poster cache so opening `FilmPlayerSheet` or toggling Compare A/B
/// renders the chapter film's `poster.jpg` synchronously on Frame 0 with zero
/// black flash while `AVPlayerView` prepares its first decoded video frame.
@MainActor
private enum FilmPosterCache {
    private static let cache: NSCache<NSURL, NSImage> = {
        let cache = NSCache<NSURL, NSImage>()
        cache.countLimit = 24
        return cache
    }()

    static func image(at url: URL) -> NSImage? {
        let key = url as NSURL
        if let cached = cache.object(forKey: key) {
            return cached
        }
        guard let cgImage = ImageDecoding.image(at: url) else { return nil }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        cache.setObject(image, forKey: key)
        return image
    }
}

/// AppKit `AVPlayerView` wrapper for single-film playback (matching
/// `PhotoViewer.VideoPlayerView`, avoiding SwiftUI `VideoPlayer` instability
/// on macOS 27) and reporting `isReadyForDisplay` so the Frame-0 poster fades
/// away only once the first video frame is composited.
private struct FilmSingleVideoView: NSViewRepresentable {
    let player: AVPlayer?
    let onReadyForDisplay: @MainActor (Bool) -> Void

    final class Coordinator {
        var readyObservation: AnyCancellable?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.showsFullScreenToggleButton = false
        view.videoGravity = .resizeAspect
        view.player = player
        observeReady(on: view, coordinator: context.coordinator)
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player {
            view.player = player
            DispatchQueue.main.async {
                onReadyForDisplay(view.isReadyForDisplay)
            }
        }
    }

    private func observeReady(on view: AVPlayerView, coordinator: Coordinator) {
        coordinator.readyObservation = view.publisher(for: \.isReadyForDisplay, options: [.initial, .new])
            .receive(on: RunLoop.main)
            .sink { ready in
                MainActor.assumeIsolated {
                    onReadyForDisplay(ready)
                }
            }
    }
}

/// Borderless `AVPlayerView` without per-player controls so side-by-side split
/// players and looping style samples stay on AppKit's `AVPlayerView` instead of
/// SwiftUI's `VideoPlayer`.
struct FilmBorderlessVideoView: NSViewRepresentable {
    let player: AVPlayer?
    var onReadyForDisplay: (@MainActor (Bool) -> Void)? = nil

    final class Coordinator {
        var readyObservation: AnyCancellable?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        view.player = player
        if let onReadyForDisplay {
            context.coordinator.readyObservation = view.publisher(for: \.isReadyForDisplay, options: [.initial, .new])
                .receive(on: RunLoop.main)
                .sink { ready in
                    MainActor.assumeIsolated {
                        onReadyForDisplay(ready)
                    }
                }
        }
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player {
            view.player = player
            if let onReadyForDisplay {
                DispatchQueue.main.async {
                    onReadyForDisplay(view.isReadyForDisplay)
                }
            }
        }
    }
}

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
    @State private var isSingleVideoReady = false
    @State private var isLeftSplitReady = false
    @State private var isRightSplitReady = false
    @State private var switchTask: Task<Void, Never>?
    @State private var isComparing = false
    @State private var split = FilmSplitSyncController()
    @State private var anchor = SharingPickerAnchor.Holder()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let director = FilmDirector.shared

    var body: some View {
        let film = director.latestFilm(chapterID)
        let record = director.records[chapterID]
        let versions = record?.versions ?? []
        let canCompare = versions.count >= 2

        PaperSheet(title, subtitle: film.map { subtitle(for: $0.version) }) {
            VStack(alignment: .leading, spacing: 12) {
                if canCompare {
                    headerControlBar(versions: versions, shownID: film?.version.id)
                }
                if isComparing, canCompare {
                    splitComparisonBody(versions: versions)
                } else {
                    singlePlayerBody(versions: versions, posterURL: film?.poster)
                }
            }
        } footer: {
            if let record, record.versions.count > 1, !isComparing {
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
            .buttonStyle(.borderedProminent)
            .disabled(film == nil)
            .background(SharingPickerAnchor(holder: anchor))
            .accessibilityIdentifier("film.player.save")
        }
        .frame(width: isComparing ? 1040 : 860)
        .animation(Motion.animation(Motion.move, reduceMotion: reduceMotion), value: isComparing)
        .onChange(of: director.latestFilm(chapterID)?.version.id) {
            guard !isComparing else { return }
            switchSinglePlayerPreservingState()
        }
        .onAppear {
            guard let film else { return }
            let next = AVPlayer(url: film.film)
            self.player = next
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") { return }
            #endif
            next.play()
        }
        .onDisappear {
            switchTask?.cancel()
            switchTask = nil
            player?.pause()
            split.tearDown()
        }
    }

    @ViewBuilder
    private func headerControlBar(versions: [FilmChapterRecord.Version], shownID: String?) -> some View {
        HStack(spacing: 10) {
            if isComparing {
                Text(String(localized: "Side-by-Side Comparison"))
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Paper.muted)
                Spacer(minLength: 8)
                audioSourceToggle
            } else if FilmABPlayback.shouldShowVersionPills(versionCount: versions.count) {
                let ordered = FilmABPlayback.orderedVersionsForPills(versions)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(ordered.enumerated()), id: \.element.id) { index, version in
                            let selected = version.id == shownID
                            let label = FilmABPlayback.pillLabel(for: version, fallbackNumber: index + 1)
                            FilmHoverChipButton(selected: selected) {
                                director.show(version.id, of: chapterID)
                            } label: {
                                Text(label)
                                    .font(.caption.monospacedDigit().weight(selected ? .semibold : .regular))
                                    .foregroundStyle(selected ? Paper.accent : Paper.ink)
                                    .lineLimit(1)
                            }
                            .help(pillTooltip(for: version, shortcutIndex: index + 1))
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .accessibilityIdentifier("film.player.pill.\(version.id)")
                        }
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("film.player.ab.strip")
            } else {
                Spacer(minLength: 8)
            }

            FilmHoverChipButton(selected: isComparing) {
                toggleCompareMode(versions: versions, shownID: shownID)
            } label: {
                Label(
                    isComparing ? String(localized: "Single View") : String(localized: "Compare A/B"),
                    systemImage: isComparing ? "rectangle" : "rectangle.split.2x1"
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(isComparing ? Paper.accent : Paper.ink)
            }
            .fixedSize()
            .accessibilityIdentifier("film.player.compare")
        }
    }

    private func singlePlayerBody(versions: [FilmChapterRecord.Version], posterURL: URL?) -> some View {
        let poster = posterURL.flatMap { FilmPosterCache.image(at: $0) }
        return ZStack {
            Paper.well
            FilmSingleVideoView(player: player) { ready in
                withAnimation(Motion.animation(Motion.fadeOut, reduceMotion: reduceMotion)) {
                    isSingleVideoReady = ready
                }
            }
            if let poster {
                Image(nsImage: poster)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .opacity(isSingleVideoReady ? 0 : 1)
                    .allowsHitTesting(false)
            }
            // Instant ⌘1–⌘6 version hotkeys when 2+ versions exist.
            if versions.count >= 2 {
                HStack(spacing: 0) {
                    ForEach(1...min(FilmABPlayback.pillLimit, versions.count), id: \.self) { index in
                        Button {
                            if let targetID = FilmABPlayback.versionID(forShortcutIndex: index, in: versions) {
                                director.show(targetID, of: chapterID)
                            }
                        } label: {
                            Text(verbatim: "Version \(index)")
                        }
                        .keyboardShortcut(KeyEquivalent(Character("\(index)")), modifiers: .command)
                        .frame(width: 0, height: 0)
                        .opacity(0)
                        .accessibilityHidden(true)
                    }
                }
            }
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("film.player")
    }

    private func splitComparisonBody(versions: [FilmChapterRecord.Version]) -> some View {
        let ordered = FilmABPlayback.orderedVersionsForPills(versions)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                splitPane(
                    badge: "A",
                    side: .left,
                    versions: ordered,
                    selectedID: split.leftVersionID,
                    player: split.leftPlayer,
                    pickerAccessibilityID: "film.player.compare.left"
                ) { version in
                    split.selectLeft(version: version, url: director.folder.filmURL(chapterID, version: version.id))
                }
                splitPane(
                    badge: "B",
                    side: .right,
                    versions: ordered,
                    selectedID: split.rightVersionID,
                    player: split.rightPlayer,
                    pickerAccessibilityID: "film.player.compare.right"
                ) { version in
                    split.selectRight(version: version, url: director.folder.filmURL(chapterID, version: version.id))
                }
            }

            HStack(spacing: 12) {
                Button {
                    split.togglePlayPause()
                } label: {
                    Image(systemName: split.isPlaying ? "pause.fill" : "play.fill")
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.bordered)
                .help(split.isPlaying ? String(localized: "Pause") : String(localized: "Play"))
                .accessibilityLabel(split.isPlaying ? String(localized: "Pause") : String(localized: "Play"))
                .accessibilityIdentifier("film.player.compare.play")

                Slider(
                    value: Binding(
                        get: { split.currentSeconds },
                        set: { split.seek(toSeconds: $0) }
                    ),
                    in: 0...max(split.maxDurationSeconds, 0.1)
                )
                .accessibilityLabel(String(localized: "Playback position"))
                .accessibilityIdentifier("film.player.compare.scrubber")

                Text(verbatim: "\(FilmABPlayback.formattedTime(split.currentSeconds)) / \(FilmABPlayback.formattedTime(split.maxDurationSeconds))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Paper.muted)
                    .fixedSize()
            }
            .paperWell(cornerRadius: PaperRadius.group, padding: 10)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("film.player")
    }

    private func splitPane(
        badge: String,
        side: FilmSplitSyncController.AudioSide,
        versions: [FilmChapterRecord.Version],
        selectedID: String?,
        player: AVPlayer?,
        pickerAccessibilityID: String,
        onSelect: @escaping (FilmChapterRecord.Version) -> Void
    ) -> some View {
        let isAudioSource = split.audioSide == side
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(verbatim: badge)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isAudioSource ? Paper.accent : Paper.muted)
                    .paperChip(selected: isAudioSource)
                Picker(badge, selection: Binding(
                    get: { selectedID ?? "" },
                    set: { nextID in
                        if let version = versions.first(where: { $0.id == nextID }) {
                            onSelect(version)
                        }
                    }
                )) {
                    ForEach(Array(versions.enumerated()), id: \.element.id) { index, version in
                        Text(FilmABPlayback.pillLabel(for: version, fallbackNumber: index + 1))
                            .tag(version.id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .accessibilityIdentifier(pickerAccessibilityID)
                Spacer(minLength: 4)
                Image(systemName: isAudioSource ? "speaker.wave.2.fill" : "speaker.slash")
                    .font(.caption)
                    .foregroundStyle(isAudioSource ? Paper.accent : Paper.muted)
                    .accessibilityHidden(true)
            }
            ZStack {
                Paper.well
                let isReady = (side == .left) ? isLeftSplitReady : isRightSplitReady
                FilmBorderlessVideoView(player: player) { ready in
                    withAnimation(Motion.animation(Motion.fadeOut, reduceMotion: reduceMotion)) {
                        if side == .left {
                            isLeftSplitReady = ready
                        } else {
                            isRightSplitReady = ready
                        }
                    }
                }
                if let selectedID,
                   let poster = FilmPosterCache.image(at: director.folder.posterURL(chapterID, version: selectedID)) {
                    Image(nsImage: poster)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .opacity(isReady ? 0 : 1)
                        .allowsHitTesting(false)
                }
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
        }
    }

    private var audioSourceToggle: some View {
        HStack(spacing: 4) {
            Image(systemName: "speaker.wave.2.fill")
                .font(.caption)
                .foregroundStyle(Paper.muted)
                .accessibilityHidden(true)
            FilmHoverChipButton(selected: split.audioSide == .left) {
                split.setAudioSide(.left)
            } label: {
                Text(verbatim: "A")
                    .font(.caption.weight(split.audioSide == .left ? .semibold : .regular))
                    .foregroundStyle(split.audioSide == .left ? Paper.accent : Paper.ink)
            }
            .accessibilityLabel(String(localized: "Audio from A"))
            .accessibilityIdentifier("film.player.compare.audio.left")

            FilmHoverChipButton(selected: split.audioSide == .right) {
                split.setAudioSide(.right)
            } label: {
                Text(verbatim: "B")
                    .font(.caption.weight(split.audioSide == .right ? .semibold : .regular))
                    .foregroundStyle(split.audioSide == .right ? Paper.accent : Paper.ink)
            }
            .accessibilityLabel(String(localized: "Audio from B"))
            .accessibilityIdentifier("film.player.compare.audio.right")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("film.player.compare.audio")
    }

    private func toggleCompareMode(versions: [FilmChapterRecord.Version], shownID: String?) {
        if isComparing {
            let resumeSeconds = split.currentSeconds
            let wasPlaying = split.isPlaying
            split.tearDown()
            isSingleVideoReady = false
            isComparing = false
            resumeSinglePlayer(at: CMTime(seconds: resumeSeconds, preferredTimescale: 600), play: wasPlaying)
        } else {
            let currentTime = player?.currentTime() ?? .zero
            let wasPlaying = isSinglePlayerPlaying
            switchTask?.cancel()
            switchTask = nil
            player?.pause()
            isLeftSplitReady = false
            isRightSplitReady = false
            isComparing = true
            split.configure(
                versions: versions,
                shownID: shownID,
                urlForVersion: { director.folder.filmURL(chapterID, version: $0) },
                initialSeconds: currentTime.isNumeric && currentTime.seconds.isFinite ? currentTime.seconds : 0,
                autoPlay: wasPlaying
            )
        }
    }

    private var isSinglePlayerPlaying: Bool {
        guard let player else { return false }
        return player.timeControlStatus == .playing || player.rate > 0
    }

    private func switchSinglePlayerPreservingState() {
        let savedTime = player?.currentTime() ?? .zero
        let wasPlaying = isSinglePlayerPlaying
        resumeSinglePlayer(at: savedTime, play: wasPlaying)
    }

    private func resumeSinglePlayer(at savedTime: CMTime, play shouldPlay: Bool) {
        switchTask?.cancel()
        player?.pause()
        isSingleVideoReady = false
        guard let nextFilm = director.latestFilm(chapterID) else {
            player = nil
            return
        }
        let next = AVPlayer(url: nextFilm.film)
        player = next
        let fallbackDuration = nextFilm.version.seconds.map { CMTime(seconds: $0, preferredTimescale: 600) } ?? .invalid
        switchTask = Task { @MainActor in
            let assetDuration = (try? await next.currentItem?.asset.load(.duration)) ?? fallbackDuration
            guard !Task.isCancelled, self.player === next else { return }
            let target = FilmABPlayback.clampedTime(savedTime, targetDuration: assetDuration)
            if target > .zero {
                await next.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
            }
            guard !Task.isCancelled, self.player === next else { return }
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") { return }
            #endif
            if shouldPlay {
                next.play()
            }
        }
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
        if let seconds = version.seconds, seconds.isFinite, seconds > 0 {
            parts.append("\(Int(seconds.rounded()))s")
        }
        return parts.joined(separator: " · ")
    }

    private func pillTooltip(for version: FilmChapterRecord.Version, shortcutIndex: Int) -> String {
        var parts: [String] = [versionName(version), FilmStyle.name(version.style)]
        if let model = version.modelLabel, !model.isEmpty { parts.append(model) }
        if let seconds = version.seconds, seconds.isFinite, seconds > 0 {
            parts.append("\(Int(seconds.rounded()))s")
        }
        parts.append(version.madeAt.formatted(.dateTime.month().day().hour().minute()))
        parts.append("⌘\(shortcutIndex)")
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

    /// False when the menu could not open.
    @discardableResult
    static func share(_ film: URL, title: String, from view: NSView?) -> Bool {
        guard let view, let copy = namedCopy(of: film, title: title) else { return false }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") {
            cleanUpTemporaryCopy(copy)
            return true
        }
        #endif
        let picker = NSSharingServicePicker(items: [copy])
        let delegate = PickerDelegate(file: copy, title: title)
        Self.delegate = delegate
        picker.delegate = delegate
        picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        return true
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

/// Chip button matching `paperChip(selected:)` with pointer hover feedback.
private struct FilmHoverChipButton<Label: View>: View {
    let selected: Bool
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            label()
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    selected ? Paper.accent.opacity(0.10) : (isHovered ? Paper.wellHover : Paper.well),
                    in: Capsule()
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(Motion.animation(Motion.settle, reduceMotion: reduceMotion), value: isHovered)
    }
}
