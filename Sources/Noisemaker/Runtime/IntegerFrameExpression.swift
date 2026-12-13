import Foundation

// Resolve the arithmetic in an integer Func from its authored expression.
// Source snippets stored for stage parity are never executed as host code.
struct IntegerFrameExpression {
    private let scanner: Scanner
    private let frame: FrameState
    private let seed: Double

    init(source: String, frame: FrameState, seed: Double) {
        scanner = Scanner(string: source)
        scanner.caseSensitive = true
        scanner.locale = Locale(identifier: "en_US_POSIX")
        self.frame = frame
        self.seed = seed
    }

    func resolve(spec: GraphValue) throws -> Double {
        let value = try sum(0)
        guard scanner.isAtEnd else { throw GraphDiagnostic.unsupported("integer frame expression") }
        guard value.isFinite else { throw GraphDiagnostic.invalid("non-finite integer frame value") }
        // A running frame counter may exceed the precision limit. Only a
        // frame function gets the range clamp before the precision check.
        var result = DiscreteInt.jsMathRound(value)
        if let min = spec.field("min")?.numberValue, result < min { result = min }
        if let max = spec.field("max")?.numberValue, result > max { result = max }
        guard abs(result) < DiscreteInt.limit else {
            throw GraphDiagnostic.invalid("integer frame value outside exact f32 precision")
        }
        return result == 0 ? 0 : result
    }

    private func take(_ token: String) -> Bool { scanner.scanString(token) != nil }

    private func sum(_ depth: Int) throws -> Double {
        var value = try product(depth)
        while true {
            if take("+") { value += try product(depth) }
            else if take("-") { value -= try product(depth) }
            else { return value }
        }
    }

    private func product(_ depth: Int) throws -> Double {
        var value = try primary(depth)
        while true {
            if take("*") { value *= try primary(depth) }
            else if take("/") { value /= try primary(depth) }
            else if take("%") { value = value.truncatingRemainder(dividingBy: try primary(depth)) }
            else { return value }
        }
    }

    private func primary(_ depth: Int) throws -> Double {
        guard depth < 64 else { throw GraphDiagnostic.invalid("integer frame expression nesting") }
        if take("-") { return try -primary(depth + 1) }
        if take("+") { return try primary(depth + 1) }
        if take("time") { return frame.time }
        if take("deltaTime") { return frame.delta }
        if take("frame") { return Double(frame.frameIndex) }
        if take("seed") { return seed }
        if let number = scanner.scanDouble() { return number }
        let sine = take("Math.sin")
        guard take("(") else { throw GraphDiagnostic.unsupported("integer frame expression") }
        let inner = try sum(depth + 1)
        guard take(")") else { throw GraphDiagnostic.invalid("unterminated integer frame expression") }
        return sine ? sin(inner) : inner
    }
}

extension GraphPass {
    func resolveInteger(_ value: GraphValue, name: String, frame: FrameState) throws -> GraphValue {
        guard !isLegacy1x, let spec = raw.field("uniformSpecs")?.field(name),
              spec.field("type")?.stringValue == "int", value.field("fn") != nil,
              raw.field("scopedParams")?.field(name) == nil,
              !(name == "stateSize" && raw.field("inheritsStateSize")?.boolValue == true),
              !(name == "volumeSize" && raw.field("inheritsVolumeSize")?.boolValue == true),
              let ast = value.field("_ast"),
              let source = ast.field("src")?.stringValue ?? ast.field("name")?.stringValue
        else { return value }
        let expression = IntegerFrameExpression(source: source, frame: frame, seed: programSeed)
        return .number(try expression.resolve(spec: spec))
    }
}
