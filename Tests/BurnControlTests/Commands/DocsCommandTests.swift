// Every `burn <command>` the docs, the guide, the FAQ and the brew formula name is a real command in
// ControlCommandList, so what a person or agent reads cannot drift from the binary.
import Foundation
import Testing
@testable import BurnControl

struct DocsCommandTests {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    /// The first word after `burn ` inside inline code or a fenced block. The page's own words and Ruby strings
    /// have no code marks, so there every lowercase `burn ` counts.
    static func quotedCommands(in text: String, prose: Bool = false) -> Set<String> {
        var code: [Substring] = []
        var fenced = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") { fenced.toggle(); continue }
            if fenced || prose { code.append(line); continue }
            let parts = line.split(separator: "`", omittingEmptySubsequences: false)
            code += parts.enumerated().filter { $0.offset % 2 == 1 }.map(\.element)
        }
        var names: Set<String> = []
        for span in code {
            for match in span.matches(of: #/\bburn(?:-control)?(?: +|", *")([a-z][a-z-]*)/#) { names.insert(String(match.1)) }
        }
        return names
    }

    @Test func everyQuotedCommandExists() throws {
        let known = Set(ControlCommandList.all.map(\.name))
        var seen: Set<String> = []
        for file in ["INSTALL.md", "AGENTS.md", "README.md", "SPEC.md", "CONTRIBUTING.md", "docs/control.md", "docs/logic.md",
                     "docs/settings.md", "web/page/faq.ts", "web/page/Guide.tsx", "Formula/burn.rb"] {
            let url = Self.root.appending(path: file)
            let text = try String(contentsOf: url, encoding: .utf8)
            let names = Self.quotedCommands(in: text, prose: file.hasPrefix("web/") || file.hasSuffix(".rb"))
            seen.formUnion(names)
            for name in names {
                #expect(known.contains(name), "\(file) names `burn \(name)`, which is not a command")
            }
            #expect(!text.contains("—"), "\(file): no em dashes")
        }
        #expect(seen.isSuperset(of: ["uninstall", "status", "allow", "config"]), "the main commands are named")
    }

    /// README.md and INSTALL.md both open with the line a person gives their agent: the same line, once each.
    @Test func theSetupLineIsTheSameInBothGuides() throws {
        var setupLines: [String: [String]] = [:]
        for file in ["INSTALL.md", "AGENTS.md", "README.md", "docs/settings.md"] {
            let text = try String(contentsOf: Self.root.appending(path: file), encoding: .utf8)
            let lines = text.split(separator: "\n").filter { $0.contains("Set up Burn Tracker on this Mac") }
            if !lines.isEmpty { setupLines[file] = lines.map(String.init) }
        }
        #expect(Set(setupLines.keys) == ["README.md", "INSTALL.md"])
        #expect(setupLines["README.md"]?.count == 1 && setupLines["README.md"] == setupLines["INSTALL.md"])
    }

    @Test func theExtractorFindsOnlyCode() {
        let text = "Run `burn status --json`.\nThe burn-control binary is here.\n```\n$ burn doctor --json\n```\n"
        #expect(Self.quotedCommands(in: text) == ["status", "doctor"])
        #expect(Self.quotedCommands(in: "run burn allow switching", prose: true) == ["allow"])
        let formula = """
            def caveats = "Run `burn setup` to install Burn into ~/Applications."
            test do
              assert_match "x", shell_output("HOME=#{testpath} #{bin}/burn statsu 2>&1", 1)
              system bin/"burn", "docter"
            end
            """
        #expect(Self.quotedCommands(in: formula, prose: true) == ["setup", "statsu", "docter"])
    }
}
