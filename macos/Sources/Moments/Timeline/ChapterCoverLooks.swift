import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import Vision

/// What the device sees in a photo's thumbnail when it picks a chapter's
/// cover (`CoverRanking`): Vision's aesthetics score, scene classification
/// (documents, industrial clutter, scenic leisure), fast OCR text coverage,
/// face capture quality & open eyes, sharpness, bright-paper ratio, and
/// face-aware saliency focus. Runs off the main thread on thumbnails already
/// on the device, shared by the Mac and the iPhone.
enum ChapterCoverLooks {
    /// Trips only after 3 consecutive failures so a single malformed or tiny
    /// image never disables aesthetics scoring for the rest of the session.
    private static let scoring = ScoringState()

    private final class ScoringState: @unchecked Sendable {
        private let lock = NSLock()
        private var consecutiveFailures = 0
        private static let tripLimit = 3

        var isOff: Bool {
            lock.lock()
            defer { lock.unlock() }
            return consecutiveFailures >= Self.tripLimit
        }

        func recordSuccess() {
            lock.lock()
            consecutiveFailures = 0
            lock.unlock()
        }

        func recordFailure() {
            lock.lock()
            consecutiveFailures += 1
            lock.unlock()
        }

        func reset() {
            lock.lock()
            consecutiveFailures = 0
            lock.unlock()
        }
    }

    static func resetScoringStateForTesting() {
        scoring.reset()
    }

    private static let documentLabels: Set<String> = [
        "document", "receipt", "printed_page", "whiteboard", "blackboard",
        "screenshot", "diagram", "chart", "blueprint", "text", "paper",
        "invoice", "qr_code", "sign", "page", "menu", "newspaper",
    ]
    private static let workLabels: Set<String> = [
        "construction", "crane", "scaffolding", "scaffold", "excavator",
        "machinery", "industrial", "factory", "warehouse", "rebar", "concrete",
        "pipe", "cable", "computer_monitor", "monitor", "keyboard", "laptop",
        "office", "grid", "girder", "truss", "lattice", "steel", "site",
    ]
    private static let scenicExtraLabels: Set<String> = [
        "architecture", "cityscape", "sky", "horizon", "nature", "landscape",
        "water", "cloud", "sunrise", "sunset", "ocean", "seascape", "panorama",
    ]

    /// The full Engine 2.0 look of one thumbnail in a single Vision handler pass.
    static func look(at image: CGImage) -> CoverLook {
        let stats = ImageSharpness.stats(of: image)
        var look = CoverLook(sharpness: stats.variance, brightRatio: stats.brightRatio)

        guard image.width >= 8, image.height >= 8 else { return look }

        if let scores = aesthetics(of: image) {
            look.aesthetics = scores.overall
            look.isUtility = scores.isUtility
        }

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        let classifyRequest = VNClassifyImageRequest()
        let textRequest = VNRecognizeTextRequest()
        textRequest.recognitionLevel = .fast
        textRequest.usesLanguageCorrection = false
        let faceRequest = VNDetectFaceLandmarksRequest()

        // Run each request resiliently so a single unsupported/failed request
        // never discards the other signals.
        if (try? handler.perform([classifyRequest])) != nil, let observations = classifyRequest.results {
            for obs in observations where obs.confidence >= 0.25 {
                let conf = Double(obs.confidence)
                let id = obs.identifier.lowercased()
                let tokens = id.split(whereSeparator: { !$0.isLetter }).map(String.init)
                if documentLabels.contains(id) || tokens.contains(where: documentLabels.contains) {
                    look.documentConfidence = max(look.documentConfidence, conf)
                }
                if workLabels.contains(id) || tokens.contains(where: workLabels.contains) {
                    look.workConfidence = max(look.workConfidence, conf)
                }
                if scenicExtraLabels.contains(id)
                    || tokens.contains(where: SceneVocabulary.leisure.contains)
                    || tokens.contains(where: scenicExtraLabels.contains) {
                    look.scenicConfidence = max(look.scenicConfidence, conf)
                }
            }
        }

        if (try? handler.perform([textRequest])) != nil, let textObs = textRequest.results, !textObs.isEmpty {
            var lineCount = 0
            var area = 0.0
            for obs in textObs {
                guard let candidate = obs.topCandidates(1).first,
                      !candidate.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                lineCount += 1
                area += Double(obs.boundingBox.width * obs.boundingBox.height)
            }
            look.textLineCount = lineCount
            look.textArea = min(1.0, area)
        }

        if (try? handler.perform([faceRequest])) != nil {
            let faces = (faceRequest.results ?? []).filter { $0.boundingBox.width >= 0.05 }
            look.faceCount = faces.count
            if !faces.isEmpty {
                let union = faces.dropFirst().reduce(faces[0].boundingBox) { $0.union($1.boundingBox) }
                look.faceBoxHeight = Double(union.height)

                let qualityRequest = VNDetectFaceCaptureQualityRequest()
                qualityRequest.inputFaceObservations = faces
                if (try? handler.perform([qualityRequest])) != nil {
                    let scores = (qualityRequest.results ?? []).compactMap { $0.faceCaptureQuality.map(Double.init) }
                    if !scores.isEmpty {
                        look.faceQuality = scores.reduce(0, +) / Double(scores.count)
                    }
                }
                let openCount = faces.filter(hasOpenEyes).count
                look.eyesOpen = Double(openCount) / Double(faces.count)
            }
        }

        return look
    }

    private static func hasOpenEyes(_ face: VNFaceObservation) -> Bool {
        guard let left = face.landmarks?.leftEye, let right = face.landmarks?.rightEye else { return true }
        return eyeOpenness(left) >= 0.18 && eyeOpenness(right) >= 0.18
    }

    private static func eyeOpenness(_ region: VNFaceLandmarkRegion2D) -> Double {
        let points = region.normalizedPoints
        guard let minX = points.map(\.x).min(), let maxX = points.map(\.x).max(),
              let minY = points.map(\.y).min(), let maxY = points.map(\.y).max(), maxX > minX else { return 0 }
        return Double((maxY - minY) / (maxX - minX))
    }

    /// Vision's overall score (-1 to 1) and its utility verdict, or nil when
    /// this device cannot score. Tolerates isolated per-image failures (trips
    /// only after 3 consecutive failures).
    static func aesthetics(of image: CGImage) -> (overall: Double, isUtility: Bool)? {
        guard !scoring.isOff else { return nil }
        guard image.width >= 8, image.height >= 8 else { return nil }
        let request = VNCalculateImageAestheticsScoresRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            scoring.recordFailure()
            MomentsLog.error(.trips, "cover-aesthetics-unavailable", error: error)
            return nil
        }
        guard let observation = request.results?.first else { return nil }
        scoring.recordSuccess()
        return (Double(observation.overallScore), observation.isUtility)
    }

    /// Face-aware focus: anchors on the top 1–3 largest faces (biasing upward
    /// toward eyes/forehead so wide crops never decapitate heads), falling back
    /// to Vision's attention saliency when no faces are found.
    static func focus(of image: CGImage) -> CoverFocus? {
        guard image.width >= 8, image.height >= 8 else { return nil }
        let largest = faces(in: image).prefix(3)
        guard let first = largest.first else { return salientFocus(of: image) }
        let union = largest.dropFirst().reduce(first) { $0.union($1) }
        return CoverCrop.faceFocus(unionTopLeftBox: topLeftBox(union))
    }

    /// The focus for a photo that fills a frame of `boxSize`: as many whole
    /// faces as fit, else what stands out, else nil for the middle. Looks at
    /// the given pixels only and keeps nothing.
    static func focus(of image: CGImage, filling boxSize: CGSize) -> CoverFocus? {
        guard image.width >= 8, image.height >= 8 else { return nil }
        let boxes = faces(in: image).map(topLeftBox)
        return CoverCrop.focus(
            keeping: boxes,
            imageSize: CoverCrop.Size(width: Double(image.width), height: Double(image.height)),
            boxSize: CoverCrop.Size(width: Double(boxSize.width), height: Double(boxSize.height))
        ) ?? salientFocus(of: image)
    }

    /// Vision's face boxes (bottom-left origin), largest first.
    private static func faces(in image: CGImage) -> [CGRect] {
        let request = VNDetectFaceRectanglesRequest()
        guard (try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])) != nil else { return [] }
        return (request.results ?? []).map(\.boundingBox)
            .filter { $0.width >= 0.04 }
            .sorted { ($0.width * $0.height) > ($1.width * $1.height) }
    }

    /// Converts Vision's bottom-left origin to a top-left origin.
    private static func topLeftBox(_ box: CGRect) -> CoverCrop.Rect {
        CoverCrop.Rect(x: Double(box.minX), y: max(0.0, 1.0 - Double(box.maxY)), width: Double(box.width), height: Double(box.height))
    }

    private static func salientFocus(of image: CGImage) -> CoverFocus? {
        let request = VNGenerateAttentionBasedSaliencyImageRequest()
        guard (try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])) != nil,
              let objects = request.results?.first?.salientObjects, !objects.isEmpty else { return nil }
        let box: CGRect = objects.dropFirst().reduce(objects[0].boundingBox) { (union: CGRect, object: VNRectangleObservation) -> CGRect in
            union.union(object.boundingBox)
        }
        // Vision's boxes start at the bottom left.
        return CoverFocus(x: Double(box.midX), y: 1 - Double(box.midY))
    }

    /// The thumbnail as a JPEG of at most `CoverPrompt.maximumPixels` on the
    /// long edge, made from the pixels alone: it carries no EXIF, place or
    /// date.
    static func jpeg(_ image: CGImage, maximumPixels: Int = CoverPrompt.maximumPixels) -> Data? {
        let longest: Int = max(image.width, image.height)
        var source: CGImage = image
        if longest > maximumPixels {
            let scale: Double = Double(maximumPixels) / Double(longest)
            let width: Int = max(1, Int((Double(image.width) * scale).rounded()))
            let height: Int = max(1, Int((Double(image.height) * scale).rounded()))
            guard let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return nil }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let scaled = context.makeImage() else { return nil }
            source = scaled
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, source, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

/// How sharp and bright a picture is, for telling blurred photos and bright
/// white-paper documents from normal memories.
enum ImageSharpness {
    /// Variance of the Laplacian on a grey copy 512 pixels across: low for
    /// a blurred picture, high for a sharp one.
    static func laplacianVariance(of image: CGImage) -> Double {
        stats(of: image).variance
    }

    /// Computes both Laplacian variance and bright-pixel ratio (luminance > 225)
    /// in a single pass over the 512 px grayscale thumbnail.
    static func stats(of image: CGImage) -> (variance: Double, brightRatio: Double) {
        let width = 512
        let height = max(8, Int(Double(width) * Double(image.height) / Double(max(1, image.width))))
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return (0, 0) }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return (0, 0) }
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        var sum = 0.0
        var squares = 0.0
        var count = 0.0
        var bright = 0
        let totalPixels = width * height
        for index in 0..<totalPixels where pixels[index] > 225 {
            bright += 1
        }
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let center = Int(pixels[y * width + x])
                let value = Int(pixels[(y - 1) * width + x]) + Int(pixels[(y + 1) * width + x])
                    + Int(pixels[y * width + x - 1]) + Int(pixels[y * width + x + 1]) - 4 * center
                let laplacian = Double(value)
                sum += laplacian
                squares += laplacian * laplacian
                count += 1
            }
        }
        guard count > 0 else { return (0, 0) }
        let mean = sum / count
        let variance = squares / count - mean * mean
        let brightRatio = totalPixels > 0 ? Double(bright) / Double(totalPixels) : 0
        return (variance, brightRatio)
    }
}
