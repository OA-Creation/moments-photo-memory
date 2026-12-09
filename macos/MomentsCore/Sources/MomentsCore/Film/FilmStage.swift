import Foundation

/// Where a chapter's film stands, for the progress row on the chapter page:
/// preparing → writing the script → the two people read it → drawing →
/// putting it together. Worked out from the relay's job alone, so both Macs
/// show the same thing; the partner never sees that a job waits for the
/// owner (the relay already shows it to her as `preparing`).
public enum FilmStage: Equatable, Sendable {
    /// Packing, uploading, waiting for the run to start (or, on the partner's
    /// Mac, for the owner's yes).
    case preparing
    case writing
    /// The script is back; nothing is drawn until someone says so.
    case review
    /// The run's own line, such as which shot it is drawing.
    case drawing(String?)
    case encoding
    /// The film (or the characters) is back.
    case finished
    /// A self-described style's sample is on its way.
    case sampling
    /// The sample is back, to be looked at before the whole film.
    case sampleReady
    /// The owner's Mac: the partner asked for this one and it waits for a yes.
    case waitingForYes
    /// The run failed. `retry` is the kind to start again.
    case failed(retry: FilmJob.Kind)

    /// The five steps the progress row shows.
    public enum Step: Int, CaseIterable, Sendable {
        case preparing, writing, review, drawing, encoding
    }

    /// The step to light; nil when the row shows something else.
    public var step: Step? {
        switch self {
        case .preparing: return .preparing
        case .writing: return .writing
        case .review: return .review
        case .drawing: return .drawing
        case .encoding: return .encoding
        case .finished, .sampling, .sampleReady, .waitingForYes, .failed: return nil
        }
    }

    public static func of(_ job: FilmJob, isOwner: Bool) -> FilmStage {
        let kind = job.kind ?? .draw
        // A draw (or revise) run comes after the script was read, so its
        // first steps are already behind it.
        let drawsFilm = kind == .draw || kind == .revise
        if kind == .sample {
            switch job.status ?? .preparing {
            case .failed: return .failed(retry: .sample)
            case .done: return .sampleReady
            case .waiting where isOwner && job.by == "partner": return .waitingForYes
            default: return .sampling
            }
        }
        switch job.status ?? .preparing {
        case .failed:
            return .failed(retry: kind)
        case .done:
            return kind == .script ? .review : .finished
        case .waiting:
            return isOwner && job.by == "partner" ? .waitingForYes : (drawsFilm ? .drawing(nil) : .preparing)
        case .new, .preparing, .queued:
            return drawsFilm ? .drawing(nil) : .preparing
        case .running:
            switch job.step {
            case "script":
                return .writing
            case "drawing", "checking":
                return kind == .script ? .writing : .drawing(job.text)
            case "encoding":
                return kind == .script ? .writing : .encoding
            default:
                return drawsFilm ? .drawing(nil) : (kind == .script ? .preparing : .drawing(job.text))
            }
        }
    }
}
