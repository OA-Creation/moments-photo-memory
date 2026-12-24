// not-high-risk: temporary video files, handed to the person or deleted
import AVFoundation
import MomentsCore

/// Makes a video of a drawn film, frame by frame and as slowly as it takes: a
/// frame is late here, never dropped. It has a page of its own, so the film
/// can be watched meanwhile. Cancelled or failed, it leaves no file behind.
@MainActor
enum DrawnFilmVideo {
    nonisolated static let framesPerSecond = 30
    nonisolated static var folder: URL { FileManager.default.temporaryDirectory.appendingPathComponent("DrawnFilmVideos", isDirectory: true) }

    /// - Parameter spans: the shots to take, as the player shows them.
    static func make(_ reel: DrawnFilmPlayer.Reel, spans: [DrawnFilmTimeline.Span], width: Int = 1920, progress: (Double) -> Void) async throws -> URL {
        sweep()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url: URL = folder.appendingPathComponent("\(UUID().uuidString).mp4")
        let stage = DrawnFilmStage()
        defer { stage.close() }
        var file: VideoFile?
        do {
            let writing = try VideoFile(url: url, width: width)
            file = writing
            try await stage.show(cast: reel.cast, shots: reel.shots, pictures: reel.pictures)
            var written = 0
            var problem: DrawnFilmFault?
            let whole: Double = max(spans.last?.end ?? 0, 0.001)
            for span in spans {
                let count: Int = max(1, Int((span.segment.seconds * Double(framesPerSecond)).rounded()))
                for index in 0..<count {
                    try Task.checkCancellation()
                    let elapsed: Double = Double(index) / Double(framesPerSecond)
                    do {
                        let jpeg: Data = try await frame(of: stage, shot: span.segment.id, at: span.segment.start + elapsed, width: width, style: reel.film.style.base)
                        try await writing.add(jpeg, at: written)
                    } catch let fault as DrawnFilmFault {
                        // Left out from here on, as in the player.
                        problem = fault
                        break
                    }
                    written += 1
                    progress(min(1, (span.start + elapsed) / whole))
                }
            }
            try Task.checkCancellation()
            guard written > 0 else { throw problem ?? DrawnFilmFault(.missing) }
            try await writing.finish()
            try Task.checkCancellation()
            progress(1)
            return url
        } catch {
            await file?.cancel()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// A lost page is made anew once for a frame. When none can be opened, that is
    /// nothing the shot did: the whole video fails, rather than end early unnoticed.
    private static func frame(of stage: DrawnFilmStage, shot: String, at time: Double, width: Int, style: String) async throws -> Data {
        do {
            return try await stage.still(shot: shot, at: time, width: width, style: style, passing: true)
        } catch where (error as? DrawnFilmFault)?.code == .engine || error is DrawnFilmStage.NoPage {
            try Task.checkCancellation()
            return try await stage.still(shot: shot, at: time, width: width, style: style, passing: true)
        }
    }

    /// What was left when the app was closed while saving. A newer file may still be on its way to the person.
    private static func sweep() {
        let files: [URL] = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files {
            let changed: Date? = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if (changed ?? .distantPast).timeIntervalSinceNow < -86_400 { try? FileManager.default.removeItem(at: file) }
        }
    }
}

/// The file being written, off the main thread.
private actor VideoFile {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let width: Int
    private let height: Int

    init(url: URL, width: Int) throws {
        self.width = width
        height = width * 9 / 16
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ]
        input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
    }

    func add(_ jpeg: Data, at index: Int) async throws {
        while !input.isReadyForMoreMediaData {
            guard writer.status == .writing else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
            try await Task.sleep(for: .milliseconds(5))
        }
        var made: CVPixelBuffer?
        if let pool = adaptor.pixelBufferPool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) }
        guard let buffer = made, let image = ImageDecoding.image(from: jpeg) else { throw CocoaError(.fileWriteUnknown) }
        guard draw(image, into: buffer) else { throw CocoaError(.fileWriteUnknown) }
        let time = CMTime(value: CMTimeValue(index), timescale: CMTimeScale(DrawnFilmVideo.framesPerSecond))
        guard adaptor.append(buffer, withPresentationTime: time) else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    private func draw(_ image: CGImage, into buffer: CVPixelBuffer) -> Bool {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }

    func finish() async throws {
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    func cancel() {
        if writer.status == .writing { writer.cancelWriting() }
    }
}
