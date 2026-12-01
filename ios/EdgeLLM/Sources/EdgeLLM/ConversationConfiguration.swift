public struct ConversationConfiguration: Equatable, Sendable {
    public let systemPrompt: String?
    public let temperature: Float
    public let topK: Int
    public let topP: Float
    public let thinkingEnabled: Bool
    public let maxOutputTokens: Int
    /// Whose conversation this is. A session created with this configuration restores and saves
    /// only that character's KV checkpoint (`KVCheckpointSlot`); without one it keeps none.
    public let characterID: DialogueCharacterID?

    public init(
        systemPrompt: String? = nil,
        temperature: Float = SLMConfiguration.production.generation
            .responseSampling.temperature,
        topK: Int = SLMConfiguration.production.generation
            .responseSampling.samplerTopK,
        topP: Float = SLMConfiguration.production.generation
            .responseSampling.topP,
        maxOutputTokens: Int = SLMConfiguration.production.dialogueBudget.outputTokens,
        thinkingEnabled: Bool = SLMConfiguration.production.generation.responseThinkingDefault,
        characterID: DialogueCharacterID? = nil
    ) {
        self.systemPrompt = systemPrompt
        self.thinkingEnabled = thinkingEnabled
        self.temperature = temperature
        self.topK = topK
        self.topP = topP
        self.maxOutputTokens = maxOutputTokens
        self.characterID = characterID
    }
}
