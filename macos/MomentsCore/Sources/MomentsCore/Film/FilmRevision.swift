import Foundation

/// "Change it": one sentence, and if the people like, the shots it is about.
/// The run starts from the film's own sources and redraws only what the
/// sentence asks; the film before stays, so they can change back.
public enum FilmRevision {
    /// The note a `revise` run carries: the people's sentence as typed, then
    /// the shots they picked (by the script's ids, in the film's order).
    /// Without picked shots Claude finds them itself.
    public static func note(wish: String, shots picked: Set<String>, in script: FilmScript?) -> String {
        let wish = wish.trimmingCharacters(in: .whitespacesAndNewlines)
        let ordered: [String] = (script?.shots.map(\.id) ?? picked.sorted()).filter { picked.contains($0) }
        guard !ordered.isEmpty else { return wish }
        return wish + "\n\nOnly the shots: " + ordered.joined(separator: ", ")
    }

    /// Where each shot starts in the film, in seconds, and a moment inside it
    /// that shows it well (a little after its cut, never past its middle).
    public static func moments(_ script: FilmScript) -> [(id: String, start: Double, still: Double)] {
        var start: Double = 0
        var answer: [(id: String, start: Double, still: Double)] = []
        for shot in script.shots {
            let length: Double = max(shot.seconds, 0)
            answer.append((shot.id, start, start + min(0.4, length / 2)))
            start += length
        }
        return answer
    }
}
