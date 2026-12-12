public enum SessionSampler {
    public static let ruleVersion = 1
    public static func sample<R: RandomNumberGenerator>(_ words: [WordRecord], using rng: inout R) throws -> [WordRecord] {
        guard Set(words.map(\.id)).count == words.count, Set(words.map(\.key)).count == words.count else { throw CoreError.invalidState }
        // Sort before shuffling so seeded tests don't depend on database query order.
        let ordered = words.sorted { $0.id < $1.id }
        var b = ordered.filter { $0.state.group == .b }; b.shuffle(using: &rng)
        var c = ordered.filter { $0.state.group == .c }; c.shuffle(using: &rng)
        var a = ordered.filter { $0.state.group == .a }; a.shuffle(using: &rng)
        let bc = min(b.count, 9), cc = min(c.count, 4)
        var selected = Array(b.prefix(bc)) + Array(c.prefix(cc))
        selected += a.prefix(30 - selected.count)
        selected += c.dropFirst(cc).prefix(30 - selected.count)
        selected.shuffle(using: &rng)
        return selected
    }
}
