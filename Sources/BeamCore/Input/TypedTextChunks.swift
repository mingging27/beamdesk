/// A keyboard event can carry only a few characters, so longer text is typed in several events.
public enum TypedTextChunks {
    public static func split(_ text: String, maxUTF16Units: Int) -> [String] {
        var chunks = [""]
        func append(_ piece: String) {
            if chunks[chunks.count - 1].utf16.count + piece.utf16.count > maxUTF16Units { chunks.append("") }
            chunks[chunks.count - 1] += piece
        }
        for character in text {
            if character.utf16.count <= maxUTF16Units {
                append(String(character))
            } else {
                character.unicodeScalars.forEach { append(String($0)) }
            }
        }
        return chunks.filter { !$0.isEmpty }
    }
}
