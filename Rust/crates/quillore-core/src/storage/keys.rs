use rand::Rng;

/// 8-character Quillore/Zotero object key drawn from the 32-character alphabet
/// `23456789ABCDEFGHIJKLMNPQRSTUVWXZ` (no 0, 1, O, or Y).
pub struct ZoteroKey;

impl ZoteroKey {
    pub const ALPHABET: &'static [u8] = b"23456789ABCDEFGHIJKLMNPQRSTUVWXZ";

    pub fn generate() -> String {
        let mut rng = rand::thread_rng();
        let mut key = String::with_capacity(8);
        for _ in 0..8 {
            let idx = rng.gen_range(0..Self::ALPHABET.len());
            key.push(Self::ALPHABET[idx] as char);
        }
        key
    }

    pub fn is_valid(key: &str) -> bool {
        key.len() == 8 && key.bytes().all(|b| Self::ALPHABET.contains(&b))
    }
}
