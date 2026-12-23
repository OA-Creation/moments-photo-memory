// not-high-risk: a guess at the cost; keeps nothing
import Foundation

/// What a film is likely to cost at the person's AI. Only Anthropic's own
/// models have a price here (US dollars for a million tokens, 2026-12); for
/// any other address nobody can tell, and the page says so.
public enum DrawnFilmPrice {
    private static let models: [ClaudeModel.RawValue: (input: Double, output: Double)] = [
        "claude-opus-5-6": (4, 20), "claude-opus-5-5": (4, 20), "claude-opus-5": (5, 25), "claude-opus-4-8": (5, 25),
        "claude-sonnet-5-6": (2, 10), "claude-sonnet-5-5": (2, 10), "claude-sonnet-5": (2, 10),
        "claude-haiku-5-5": (0.1, 0.5), "claude-haiku-4-5": (1, 5),
        "claude-fable-5-2": (8, 40), "claude-fable-5-1": (10, 50), "claude-fable-5": (10, 50),
    ]
    /// Reckoned from three trial films, thinking included; not yet measured.
    static let guess = (least: AIUsage(input: 40_000, output: 40_000), most: AIUsage(input: 80_000, output: 65_000))

    public static func dollars(_ usage: AIUsage, endpoint: AIEndpoint) -> Double? {
        guard endpoint.style == .anthropic, let price = models[endpoint.model] else { return nil }
        return (Double(usage.input) * price.input + Double(usage.output) * price.output) / 1_000_000
    }

    /// From what the last films on this device used with the same model, once
    /// there are any; until then from the guess.
    public static func range(endpoint: AIEndpoint, films: [DrawnFilmShelf.Making]) -> ClosedRange<Double>? {
        let used: [Double] = films.filter { $0.finishedAt != nil && $0.revises == nil && $0.model == endpoint.model && $0.usage.output > 0 }
            .sorted { $0.startedAt > $1.startedAt }.prefix(5).compactMap { dollars($0.usage, endpoint: endpoint) }
        if let least = used.min(), let most = used.max() { return shown(least * 0.8, most * 1.2) }
        guard let least = dollars(guess.least, endpoint: endpoint), let most = dollars(guess.most, endpoint: endpoint) else { return nil }
        return shown(least, most)
    }

    /// The page rounds to ten cents; a film is never said to cost nothing.
    private static func shown(_ least: Double, _ most: Double) -> ClosedRange<Double> {
        let top: Double = max(most, 0.1)
        return min(least, top)...top
    }
}
