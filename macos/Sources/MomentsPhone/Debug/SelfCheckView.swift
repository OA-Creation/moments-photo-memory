#if DEBUG
import SwiftUI

/// The page the test app opens on when the Mac has put a self-check sample
/// in (see `SelfCheck`). One button; the rest runs by itself and is written
/// to the report the Mac collects, so nobody copies numbers off the screen.
/// The words are for the owner only and only in the test app, so they are
/// Chinese and not in the String Catalog.
struct SelfCheckView: View {
    @State private var model = SelfCheckModel()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(verbatim: "这一页只在测试版里有。点「开始」，允许访问「所有照片」，然后按提示拍一张照片。结果自动存好，Mac 会来取。")
                }
                if !model.lines.isEmpty {
                    Section {
                        ForEach(Array(model.lines.enumerated()), id: \.offset) { _, line in
                            Text(verbatim: line)
                        }
                    }
                }
                if model.step == .ready {
                    Section {
                        Button {
                            model.begin()
                        } label: {
                            Text(verbatim: "开始")
                        }
                        .accessibilityIdentifier("selfcheck.start")
                    }
                }
            }
            .navigationTitle(Text(verbatim: "自检"))
        }
    }
}

@MainActor
@Observable
final class SelfCheckModel {
    enum Step: Equatable {
        case ready, running, waitingForPhoto, waitingForIdentifier, done
    }

    private(set) var step = Step.ready
    private(set) var lines: [String] = []
    private var report = SelfCheck.Report(written: .now, access: "unknown")
    private var task: Task<Void, Never>?

    /// How often the app looks, and how long it waits at most.
    static let pollSeconds: Double = 2
    static let photoWaitSeconds: Double = 30 * 60
    static let identifierWaitSeconds: Double = 20 * 60

    func begin() {
        guard step == .ready else { return }
        step = .running
        task = Task { await run() }
    }

    private func say(_ line: String) {
        lines.append(line)
    }

    private func run() async {
        let status = await SelfCheckPhotos.requestAccess()
        report.access = SelfCheckPhotos.accessName(status)
        guard status == .authorized else {
            say(status == .limited
                ? "只允许了部分照片，大多数照片查不到。请到「设置 › 隐私与安全性 › 照片 › Moments 测试版」改成「所有照片」，再重新打开这个 App。"
                : "没有拿到照片权限。请到「设置 › 隐私与安全性 › 照片 › Moments 测试版」改成「所有照片」，再重新打开这个 App。")
            write()
            step = .done
            return
        }

        // 1. The Mac's photos, looked up here.
        let sampleURL = SelfCheck.folder.appending(path: SelfCheck.sampleFile)
        if let data = try? Data(contentsOf: sampleURL), let sample = SelfCheck.parseSample(data) {
            let details = await Task.detached { SelfCheckPhotos.lookUp(sample.photos) }.value
            let tally = SelfCheck.Tally(details.map(\.outcome))
            report.macSample = tally
            report.macSampleDetails = details
            say("Mac 给的 \(tally.total) 张：这台手机认出 \(tally.matched) 张，没找到 \(tally.notFound) 张，时间不同 \(tally.differentDate) 张，尺寸不同 \(tally.differentSize) 张。")
        } else {
            say("没读到 Mac 放进来的照片清单，这一项跳过。")
        }

        // 2. This phone's newest photos, for the Mac to look up.
        let latest = await Task.detached { SelfCheckPhotos.latest(count: SelfCheck.latestCount) }.value
        report.latest = latest.photos
        report.latestWithoutIdentifier = latest.withoutIdentifier
        say("这台手机最新的 \(latest.photos.count + latest.withoutIdentifier) 张里，\(latest.photos.count) 张有 iCloud 编号，交给 Mac 去查。")
        write()

        // 3. A new photo: how long until it has an identifier.
        await timeNewPhoto()
        report.finished = true
        write()
        retireSample()
        say("全部做完，结果已存好。可以告诉 Claude 了，这一页下次打开就不会再出现。")
        step = .done
    }

    private func timeNewPhoto() async {
        let start = Date.now.addingTimeInterval(-5)
        step = .waitingForPhoto
        say("现在打开「相机」拍一张照片（拍什么都行），拍完回到这里。")
        var found: (localIdentifier: String, creationDate: Date)?
        while found == nil, Date.now.timeIntervalSince(start) < Self.photoWaitSeconds {
            found = await Task.detached { SelfCheckPhotos.newest(after: start) }.value
            if found == nil { await pause() }
        }
        guard let found else {
            say("等了 30 分钟没看到新照片，这一项跳过。")
            return
        }
        step = .waitingForIdentifier
        say("看到新照片了，等它拿到 iCloud 编号（手机要联网，一般几秒到几分钟）。")
        let local = found.localIdentifier
        var photo = SelfCheck.NewPhoto(creationDate: found.creationDate)
        while Date.now.timeIntervalSince(found.creationDate) < Self.identifierWaitSeconds {
            if let cloud = await Task.detached(operation: { SelfCheckPhotos.cloudIdentifier(ofLocal: local) }).value {
                photo.cloudIdentifier = cloud
                photo.secondsToCloudIdentifier = Date.now.timeIntervalSince(found.creationDate)
                break
            }
            await pause()
        }
        if let seconds = photo.secondsToCloudIdentifier {
            say("新照片 \(Int(seconds.rounded())) 秒内拿到了 iCloud 编号。")
        } else {
            photo.gaveUpAfterSeconds = Date.now.timeIntervalSince(found.creationDate)
            say("新照片等了 20 分钟还没拿到 iCloud 编号，先记下来。")
        }
        report.newPhoto = photo
    }

    private func pause() async {
        try? await Task.sleep(for: .seconds(Self.pollSeconds))
    }

    private func write() {
        report.written = .now
        SelfCheck.prepareFolder()
        guard let data = try? SelfCheck.encoder().encode(report) else { return }
        try? data.write(to: SelfCheck.folder.appending(path: SelfCheck.reportFile), options: .atomic)
    }

    /// Moves the sample aside, so the app opens normally next time.
    private func retireSample() {
        let manager = FileManager.default
        let used = SelfCheck.folder.appending(path: SelfCheck.usedSampleFile)
        try? manager.removeItem(at: used)
        try? manager.moveItem(at: SelfCheck.folder.appending(path: SelfCheck.sampleFile), to: used)
    }
}
#endif
