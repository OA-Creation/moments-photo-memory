/// Keeps the result of one costly calculation and hands it out again for as
/// long as everything it was worked out from is equal.
///
/// A view asks for the same result several times per redraw; `Input` has to
/// hold every value the calculation reads, so nothing has to be cleared by
/// hand. An unchanged input is cheap to recognise: arrays, dictionaries and
/// sets that still share their storage compare as equal without a look inside.
public final class LastResult<Input: Equatable, Output> {
    private var last: (input: Input, output: Output)?
    /// How often the calculation really ran.
    public private(set) var runCount = 0

    public init() {}

    public func value(for input: Input, calculate: (Input) -> Output) -> Output {
        if let last, last.input == input {
            // The newer, equal input shares its storage with the next one asked for.
            self.last = (input, last.output)
            return last.output
        }
        runCount += 1
        let output = calculate(input)
        last = (input, output)
        return output
    }

    /// Takes over a result that was calculated elsewhere, for example off the main thread.
    public func keep(_ output: Output, for input: Input) {
        last = (input, output)
    }
}
