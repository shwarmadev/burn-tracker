/// Tokens, by how each kind is priced.
struct TokenCount: Equatable, Sendable {
    /// `input` is what no cache held; `cacheWriteHour` is written for an hour, `cacheWrite` for five minutes.
    var input = 0.0, output = 0.0, cacheRead = 0.0, cacheWrite = 0.0, cacheWriteHour = 0.0

    static func += (total: inout TokenCount, more: TokenCount) {
        total.input += more.input
        total.output += more.output
        total.cacheRead += more.cacheRead
        total.cacheWrite += more.cacheWrite
        total.cacheWriteHour += more.cacheWriteHour
    }
}

/// API list prices in US$ per million tokens, from Anthropic's and OpenAI's price pages. They only turn logged work into
/// money so accounts can be compared; nobody is charged these.
struct Price {
    let model: String
    let input: Double
    let output: Double
    let cacheRead: Double
    /// Claude's 5-minute cache write; an hour's write costs twice the input price.
    let cacheWrite: Double

    func usd(_ tokens: TokenCount) -> Double {
        (tokens.input * input + tokens.output * output + tokens.cacheRead * cacheRead + tokens.cacheWrite * cacheWrite
            + tokens.cacheWriteHour * 2 * input) / 1e6
    }

    /// As read on 28 December 2026.
    static let list = [
        Price(model: "claude-fable-5-2", input: 8, output: 40, cacheRead: 0.2, cacheWrite: 10),
        Price(model: "claude-fable-5-1", input: 10, output: 50, cacheRead: 0.25, cacheWrite: 12.5),
        Price(model: "claude-fable-5", input: 10, output: 50, cacheRead: 1, cacheWrite: 12.5),
        Price(model: "claude-opus-5-6", input: 4, output: 20, cacheRead: 0.2, cacheWrite: 5),
        Price(model: "claude-opus-5-5", input: 4, output: 20, cacheRead: 0.2, cacheWrite: 5),
        Price(model: "claude-opus-5", input: 5, output: 25, cacheRead: 0.5, cacheWrite: 6.25),
        Price(model: "claude-opus-4-8", input: 5, output: 25, cacheRead: 0.5, cacheWrite: 6.25),
        Price(model: "claude-opus-4-7", input: 5, output: 25, cacheRead: 0.5, cacheWrite: 6.25),
        Price(model: "claude-opus-4-6", input: 5, output: 25, cacheRead: 0.5, cacheWrite: 6.25),
        Price(model: "claude-opus-4-5", input: 5, output: 25, cacheRead: 0.5, cacheWrite: 6.25),
        Price(model: "claude-sonnet-5-6", input: 2, output: 10, cacheRead: 0.1, cacheWrite: 2.5),
        Price(model: "claude-sonnet-5-5", input: 2, output: 10, cacheRead: 0.1, cacheWrite: 2.5),
        Price(model: "claude-sonnet-5", input: 2, output: 10, cacheRead: 0.2, cacheWrite: 2.5),
        Price(model: "claude-sonnet-4-6", input: 3, output: 15, cacheRead: 0.3, cacheWrite: 3.75),
        Price(model: "claude-sonnet-4-5", input: 3, output: 15, cacheRead: 0.3, cacheWrite: 3.75),
        // For prompts up to 100K tokens; a longer one reads low.
        Price(model: "claude-haiku-5-5", input: 0.1, output: 0.5, cacheRead: 0.01, cacheWrite: 0.125),
        Price(model: "claude-haiku-4-5", input: 1, output: 5, cacheRead: 0.1, cacheWrite: 1.25),
        // OpenAI's standard tier for prompts up to 272K tokens; a longer one reads low.
        Price(model: "gpt-6.3-astra", input: 8, output: 40, cacheRead: 0.4, cacheWrite: 0),
        Price(model: "gpt-6.2-astra", input: 8, output: 40, cacheRead: 0.4, cacheWrite: 0),
        Price(model: "gpt-6-astra", input: 10, output: 50, cacheRead: 1, cacheWrite: 0),
        Price(model: "gpt-6.2-sol", input: 2, output: 10, cacheRead: 0.1, cacheWrite: 0),
        Price(model: "gpt-6.1-sol", input: 2, output: 10, cacheRead: 0.1, cacheWrite: 0),
        Price(model: "gpt-6-sol", input: 2, output: 10, cacheRead: 0.2, cacheWrite: 0),
        Price(model: "gpt-6.1-terra", input: 1, output: 5, cacheRead: 0.05, cacheWrite: 0),
        Price(model: "gpt-6-luna", input: 0.1, output: 0.5, cacheRead: 0.01, cacheWrite: 0),
    ]

    /// The listed model of this name, with or without the day it came out or Claude Code's mark for a long context. Any
    /// other name is a model of its own, even one that starts the same: `claude-opus-5-6` is no `claude-opus-5`.
    static func of(_ model: String) -> Price? {
        let name = model.replacing(/(-\d{8}|-\d{4}-\d{2}-\d{2})?(\[1m\])?$/, with: "")
        return list.first { $0.model == name }
    }
}
