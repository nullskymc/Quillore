use jieba_rs::Jieba;
use std::sync::OnceLock;

static JIEBA: OnceLock<Jieba> = OnceLock::new();

fn jieba() -> &'static Jieba {
    JIEBA.get_or_init(Jieba::new)
}

pub fn is_cjk(ch: char) -> bool {
    let v = ch as u32;
    (0x3400..=0x4DBF).contains(&v)
        || (0x4E00..=0x9FFF).contains(&v)
        || (0xF900..=0xFAFF).contains(&v)
        || (0x20000..=0x2EBEF).contains(&v)
        || (0x2F800..=0x2FA1F).contains(&v)
        || (0x30000..=0x323AF).contains(&v)
        || (0x3040..=0x309F).contains(&v)
        || (0x30A0..=0x30FF).contains(&v)
        || (0x31F0..=0x31FF).contains(&v)
        || (0x1100..=0x11FF).contains(&v)
        || (0x3130..=0x318F).contains(&v)
}

/// Unified Chinese + English tokenizer backed by `jieba-rs`.
#[derive(Debug, Default, Clone, Copy)]
pub struct UnifiedTokenizer;

impl UnifiedTokenizer {
    pub fn new() -> Self {
        Self
    }

    /// Segments CJK runs with `jieba-rs` (`cut_for_search`) while preserving ASCII words/numbers.
    pub fn tokenize(&self, text: &str) -> Vec<String> {
        let mut tokens = Vec::new();
        let mut run = String::new();
        let mut run_is_cjk: Option<bool> = None;

        let flush = |run: &mut String, is_cjk_run: Option<bool>, out: &mut Vec<String>| {
            if run.is_empty() {
                return;
            }
            if is_cjk_run == Some(true) {
                for seg in jieba().cut_for_search(run, true) {
                    let t = seg.trim();
                    if !t.is_empty() {
                        out.push(t.to_string());
                    }
                }
            } else {
                for word in run.split(|c: char| !c.is_alphanumeric() && c != '_' && c != '-') {
                    let t = word.trim();
                    if !t.is_empty() {
                        out.push(t.to_lowercase());
                    }
                }
            }
            run.clear();
        };

        for ch in text.chars() {
            let cjk = is_cjk(ch);
            if run_is_cjk.is_some() && run_is_cjk != Some(cjk) {
                flush(&mut run, run_is_cjk, &mut tokens);
            }
            run_is_cjk = Some(cjk);
            run.push(ch);
        }
        flush(&mut run, run_is_cjk, &mut tokens);
        tokens
    }

    /// Produces a whitespace-separated string suitable for SQLite FTS5 `unicode61` indexing.
    pub fn tokenize_for_index(&self, text: &str) -> String {
        self.tokenize(text).join(" ")
    }
}
