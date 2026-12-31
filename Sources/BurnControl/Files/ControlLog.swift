import Foundation

/// A line as the log takes it: control and format characters (newlines, escapes, bidi marks)
/// become spaces, so an answer or status message can never split or forge a log line.
func loggable(_ text: String) -> String {
    let unsafe = CharacterSet.controlCharacters.union(.newlines)
    return String(String.UnicodeScalarView(text.unicodeScalars.map { unsafe.contains($0) ? " " : $0 }))
}

/// One line per event on stdout, which the LaunchAgent sends to a log file.
func log(_ line: String) {
    print("\(Date().ISO8601Format()) \(loggable(line))")
    fflush(stdout)
}
