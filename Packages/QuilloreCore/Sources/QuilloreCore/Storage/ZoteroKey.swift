import Foundation

/// Client-generated Zotero object key.
///
/// Local items, collections, notes, and annotations are created with a legal
/// 8-character key so `library/<folder> [<key>]/` is the final path. Keys are
/// not rewritten after Zotero accepts them.
///
/// `alphabet` is the character class from the vault and sync docs:
/// `23456789ABCDEFGHIJKLMNPQRSTUVWXZ` (32 characters). It contains `I` and
/// does not contain `Y`, `0`, `1`, or `O`. `generate` draws only from this
/// alphabet; `isValid` accepts the same set.
public enum ZoteroKey {
    public static let alphabet = "23456789ABCDEFGHIJKLMNPQRSTUVWXZ"

    public static func generate(using rng: inout some RandomNumberGenerator) -> String {
        let characters = Array(alphabet)
        var key = ""
        key.reserveCapacity(8)
        for _ in 0..<8 {
            let index = Int.random(in: 0..<characters.count, using: &rng)
            key.append(characters[index])
        }
        return key
    }

    public static func isValid(_ key: String) -> Bool {
        key.count == 8 && key.allSatisfy { alphabet.contains($0) }
    }
}
