public enum GroupStateMachine {
    public static func transition(_ current: LearningState, correct: Bool) throws -> LearningState {
        if !correct { return try LearningState(group: .b) }
        switch current.group {
        case .a, .c: return try LearningState(group: .c)
        case .b: return try current.streak == 0 ? LearningState(group: .b, streak: 1) : LearningState(group: .c)
        }
    }
}
