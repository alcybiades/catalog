import Foundation

/// A small, language-agnostic highlighter for code blocks in notes:
/// comments, strings, numbers and keywords of the common languages, as
/// segments of the original text. Not a parser: it's for colour, and it
/// errs towards plain text.
public enum CodeHighlighter {
    public enum Kind: String, Equatable, Sendable { case plain, keyword, string, comment, number }

    public struct Segment: Equatable, Sendable {
        public var text: String
        public var kind: Kind
        public init(_ text: String, _ kind: Kind) {
            self.text = text
            self.kind = kind
        }
    }

    /// Words that are keywords in at least one of Swift, Python, JavaScript /
    /// TypeScript, Go, Rust, C-family, Ruby and shell.
    public static let keywords: Set<String> = [
        "func", "let", "var", "if", "else", "for", "while", "return", "import", "struct", "class", "enum", "case", "switch",
        "default", "break", "continue", "in", "guard", "true", "false", "nil", "null", "None", "True", "False", "self", "Self",
        "def", "lambda", "from", "as", "with", "try", "catch", "except", "finally", "throw", "throws", "raise", "async", "await",
        "function", "const", "new", "this", "typeof", "export", "public", "private", "static", "protocol", "extension",
        "package", "type", "interface", "fn", "impl", "pub", "mut", "use", "mod", "match", "loop", "where", "elif", "pass",
        "do", "end", "then", "fi", "echo", "void", "int", "bool", "string", "undefined", "yield", "and", "or", "not", "is",
        "go", "defer", "chan", "select", "init", "deinit", "some", "any", "override", "final", "inout", "repeat",
    ]

    /// `#` starts a comment in these languages (and in unlabelled shell-ish code).
    static let hashComments: Set<String> = ["python", "py", "ruby", "rb", "sh", "bash", "zsh", "shell", "yaml", "yml", "toml", "perl", "r"]

    public static func segments(_ code: String, language: String? = nil) -> [Segment] {
        let language = language?.lowercased()
        let hash = language.map { hashComments.contains($0) } ?? false
        let characters = Array(code)
        var segments: [Segment] = []
        var plain = ""
        func flush() {
            if !plain.isEmpty { segments.append(Segment(plain, .plain)); plain = "" }
        }
        func emit(_ text: String, _ kind: Kind) {
            flush()
            if let last = segments.last, last.kind == kind { segments[segments.count - 1].text += text } else { segments.append(Segment(text, kind)) }
        }
        var index = 0
        let count = characters.count
        func rest(_ length: Int) -> String { String(characters[index..<min(count, index + length)]) }
        while index < count {
            let character = characters[index]
            // Comments.
            if rest(2) == "//" || (hash && character == "#") || (language == "sql" && rest(2) == "--") {
                var end = index
                while end < count, characters[end] != "\n" { end += 1 }
                emit(String(characters[index..<end]), .comment)
                index = end
                continue
            }
            if rest(2) == "/*" {
                var end = index + 2
                while end < count, !(characters[end] == "*" && end + 1 < count && characters[end + 1] == "/") { end += 1 }
                end = min(count, end + 2)
                emit(String(characters[index..<end]), .comment)
                index = end
                continue
            }
            // Strings (one line, with escapes; backticks may span lines).
            if character == "\"" || character == "'" || character == "`" {
                // An apostrophe inside a word (it's, don't) isn't a quote.
                if character == "'", index > 0, characters[index - 1].isLetter {
                    plain.append(character); index += 1; continue
                }
                var end = index + 1
                while end < count, characters[end] != character {
                    if characters[end] == "\\" { end += 1 } else if characters[end] == "\n", character != "`" { break }
                    end += 1
                }
                end = min(count, end + (end < count && characters[end] == character ? 1 : 0))
                emit(String(characters[index..<end]), .string)
                index = end
                continue
            }
            // Numbers not inside a word.
            if character.isNumber, index == 0 || !(characters[index - 1].isLetter || characters[index - 1] == "_") {
                var end = index
                while end < count, characters[end].isNumber || characters[end] == "." || characters[end] == "_"
                    || characters[end].isHexDigit || characters[end] == "x" { end += 1 }
                emit(String(characters[index..<end]), .number)
                index = end
                continue
            }
            // Words.
            if character.isLetter || character == "_" {
                var end = index
                while end < count, characters[end].isLetter || characters[end].isNumber || characters[end] == "_" { end += 1 }
                let word = String(characters[index..<end])
                if keywords.contains(word) { emit(word, .keyword) } else { plain += word }
                index = end
                continue
            }
            plain.append(character)
            index += 1
        }
        flush()
        return segments
    }
}
