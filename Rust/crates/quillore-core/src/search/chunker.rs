use crate::search::tokenizer::is_cjk;
use regex::Regex;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::sync::OnceLock;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TextChunk {
    pub chunk_id: String,
    pub attachment_key: String,
    pub page_number: usize,
    pub chunk_index: usize,
    pub text: String,
    pub embed_text: String,
    pub estimated_tokens: usize,
}

#[derive(Debug, Clone)]
pub struct ChunkerConfig {
    pub max_title_tokens: usize,
    pub target_body_tokens: usize,
    pub overlap_tokens: usize,
    pub minimum_page_characters: usize,
    pub minimum_chunk_characters: usize,
    pub max_embed_content_tokens: usize,
}

impl Default for ChunkerConfig {
    fn default() -> Self {
        Self {
            max_title_tokens: 24,
            target_body_tokens: 96,
            overlap_tokens: 16,
            minimum_page_characters: 50,
            minimum_chunk_characters: 40,
            max_embed_content_tokens: 127,
        }
    }
}

fn is_control_noise(ch: char) -> bool {
    let v = ch as u32;
    v == 0xFFFD || v == 0x7F || (v < 0x20 && v != 9 && v != 10 && v != 13)
}

pub fn strip_control(text: &str) -> String {
    text.chars().filter(|&c| !is_control_noise(c)).collect()
}

pub fn is_garbled(text: &str) -> bool {
    let total = text.chars().count();
    let noise = text.chars().filter(|&c| is_control_noise(c)).count();
    if total == 0 || noise == 0 {
        return false;
    }
    noise >= 3 || (noise as f64 / total as f64) > 0.15
}

fn likely_b64(tok: &str) -> bool {
    if tok.len() < 40 {
        return false;
    }
    let up = tok.bytes().any(|b| b.is_ascii_uppercase());
    let lo = tok.bytes().any(|b| b.is_ascii_lowercase());
    let dg = tok.bytes().any(|b| b.is_ascii_digit());
    let pu = tok.bytes().any(|b| matches!(b, b'+' | b'/' | b'='));
    up && lo && (dg || pu)
}

pub fn strip_pdf_noise(text: &str) -> String {
    static LATEXIT_BLOCK: OnceLock<Regex> = OnceLock::new();
    static LATEXIT_TAG: OnceLock<Regex> = OnceLock::new();
    static B64_RE: OnceLock<Regex> = OnceLock::new();
    static SPACES_RE: OnceLock<Regex> = OnceLock::new();

    let mut cleaned = strip_control(text);
    if cleaned.is_empty() {
        return cleaned;
    }
    let low = cleaned.to_lowercase();
    if low.contains("<latexit") || low.contains("</latexit") {
        let re_block = LATEXIT_BLOCK
            .get_or_init(|| Regex::new(r"(?is)<latexit\b[^>]*>.*?</latexit>").unwrap());
        let re_tag = LATEXIT_TAG.get_or_init(|| Regex::new(r"(?i)</?latexit\b[^>]*>").unwrap());
        cleaned = re_block.replace_all(&cleaned, " ").into_owned();
        cleaned = re_tag.replace_all(&cleaned, " ").into_owned();
    }
    if cleaned.len() >= 40 {
        let re_b64 = B64_RE.get_or_init(|| Regex::new(r"[A-Za-z0-9+/]{40,}={0,2}").unwrap());
        cleaned = re_b64
            .replace_all(&cleaned, |caps: &regex::Captures| {
                let m = caps.get(0).unwrap().as_str();
                if likely_b64(m) {
                    " ".to_string()
                } else {
                    m.to_string()
                }
            })
            .into_owned();
    }
    let re_sp = SPACES_RE.get_or_init(|| Regex::new(r"[ \t]{2,}").unwrap());
    cleaned = re_sp.replace_all(&cleaned, " ").into_owned();
    split_lines(&cleaned)
        .into_iter()
        .map(|l| l.trim_matches(' ').to_string())
        .collect::<Vec<_>>()
        .join("\n")
}

pub fn sanitize_passage(text: &str) -> String {
    strip_pdf_noise(text)
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

fn split_lines(text: &str) -> Vec<&str> {
    let mut lines = Vec::new();
    let mut start = 0;
    let bytes = text.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'\r' {
            lines.push(&text[start..i]);
            if i + 1 < bytes.len() && bytes[i + 1] == b'\n' {
                i += 2;
            } else {
                i += 1;
            }
            start = i;
        } else if bytes[i] == b'\n' {
            lines.push(&text[start..i]);
            i += 1;
            start = i;
        } else {
            i += 1;
        }
    }
    lines.push(&text[start..]);
    lines
}

/// Token count estimator matching `Chunker.estimateTokenCount` and `protocol/fixtures/search-chunker.json`.
pub fn estimate_tokens(text: &str) -> usize {
    if text.is_empty() {
        return 0;
    }
    let mut e = 0.0_f64;
    for ch in text.chars() {
        let v = ch as u32;
        if is_cjk(ch) {
            e += 1.0;
        } else if v < 128 {
            if (48..=57).contains(&v) {
                e += 1.0;
            } else if (65..=90).contains(&v)
                || (97..=122).contains(&v)
                || matches!(v, 32 | 9 | 10 | 13)
            {
                e += 1.0 / 3.5;
            } else {
                e += 0.6;
            }
        } else {
            e += 1.5;
        }
    }
    ((e - 1e-12).ceil() as isize).max(1) as usize
}

pub fn make_chunk_id(attachment_key: &str, page_number: usize, chunk_index: usize) -> String {
    let payload = format!("{attachment_key}|{page_number}|{chunk_index}");
    hex::encode(Sha256::digest(payload.as_bytes()))
}

pub fn is_references_heading(line: &str) -> bool {
    static REF_RE: OnceLock<Regex> = OnceLock::new();
    if line.is_empty() || line.chars().count() > 60 {
        return false;
    }
    let re = REF_RE.get_or_init(|| {
        Regex::new(r"(?i)^(?:(?:\d+(?:\.\d+)*\.?|[IVXLCDM]+\.?)\s+)?(?:references|bibliography|works\s+cited|参考文献)\s*:?$").unwrap()
    });
    re.is_match(line)
}

pub fn is_appendix_heading(line: &str) -> bool {
    static APP_RE: OnceLock<Regex> = OnceLock::new();
    static SUP_RE: OnceLock<Regex> = OnceLock::new();
    static YEAR_RE: OnceLock<Regex> = OnceLock::new();
    static LETTER_RE: OnceLock<Regex> = OnceLock::new();

    if line.is_empty() || line.chars().count() > 100 {
        return false;
    }
    let low = line.to_lowercase();
    if low.contains("http://") || low.contains("https://") || low.contains("available at") {
        return false;
    }
    let app = APP_RE.get_or_init(|| {
        Regex::new(r"(?i)^(?:(?:[A-Z]|\d+)(?:\.\d+)*\.?\s+)?(?:appendix|appendices|附录)(?:[\s:.\-–—].{0,80})?$").unwrap()
    });
    if app.is_match(line) && (!line.ends_with('.') || line.chars().count() <= 16) {
        return true;
    }
    let sup = SUP_RE.get_or_init(|| {
        Regex::new(r"(?i)^(?:(?:[A-Z]|\d+)(?:\.\d+)*\.?\s+)?(?:supplementary|supplemental)(?:\s+(?:material|materials|information|appendix|results|experiments|details))?(?:[\s:.\-–—].{0,60})?$").unwrap()
    });
    if sup.is_match(line) && !line.ends_with('.') {
        return true;
    }
    let year_re = YEAR_RE.get_or_init(|| Regex::new(r"\b(?:19|20)\d{2}\b").unwrap());
    let letter_re = LETTER_RE.get_or_init(|| Regex::new(r"^A(?:\.\d+)?\.?\s+[A-Z]").unwrap());
    if line.chars().count() <= 80
        && !line.ends_with('.')
        && !line.ends_with(',')
        && !line.contains(", ")
        && !low.contains(" et al")
        && !year_re.is_match(line)
        && letter_re.is_match(line)
    {
        return true;
    }
    false
}

fn split_sentences(text: &str) -> Vec<String> {
    let chars: Vec<char> = text.chars().collect();
    let mut out = Vec::new();
    let mut start = 0usize;
    let mut i = 0usize;
    while i < chars.len() {
        let c = chars[i];
        if matches!(c, '。' | '！' | '？') {
            let seg: String = chars[start..=i].iter().collect();
            let trimmed = seg.trim();
            if !trimmed.is_empty() {
                out.push(trimmed.to_string());
            }
            i += 1;
            while i < chars.len() && chars[i].is_whitespace() {
                i += 1;
            }
            start = i;
        } else if matches!(c, '.' | '!' | '?') && i + 1 < chars.len() && chars[i + 1].is_whitespace() {
            let seg: String = chars[start..=i].iter().collect();
            let trimmed = seg.trim();
            if !trimmed.is_empty() {
                out.push(trimmed.to_string());
            }
            i += 1;
            while i < chars.len() && chars[i].is_whitespace() {
                i += 1;
            }
            start = i;
        } else {
            i += 1;
        }
    }
    if start < chars.len() {
        let seg: String = chars[start..].iter().collect();
        let trimmed = seg.trim();
        if !trimmed.is_empty() {
            out.push(trimmed.to_string());
        }
    }
    if out.is_empty() && !text.trim().is_empty() {
        out.push(text.trim().to_string());
    }
    out
}

pub struct Chunker {
    title: Option<String>,
    config: ChunkerConfig,
}

impl Chunker {
    pub fn new(title: Option<String>, config: ChunkerConfig) -> Self {
        let overlap = config
            .overlap_tokens
            .min(config.target_body_tokens.saturating_sub(1));
        Self {
            title,
            config: ChunkerConfig {
                target_body_tokens: config.target_body_tokens.max(1),
                overlap_tokens: overlap,
                ..config
            },
        }
    }

    pub fn with_defaults(title: Option<String>) -> Self {
        Self::new(title, ChunkerConfig::default())
    }

    fn trunc(text: &str, max_tokens: usize) -> String {
        let t = text.trim();
        if t.is_empty() || max_tokens == 0 {
            return String::new();
        }
        if estimate_tokens(t) <= max_tokens {
            return t.to_string();
        }
        let ch: Vec<char> = t.chars().collect();
        let (mut low, mut high, mut best) = (1usize, ch.len(), 0usize);
        while low <= high {
            let mid = low + (high - low) / 2;
            let cand: String = ch[..mid].iter().collect();
            if estimate_tokens(&cand) <= max_tokens {
                best = mid;
                low = mid + 1;
            } else {
                if mid == 0 {
                    break;
                }
                high = mid - 1;
            }
        }
        if best == 0 {
            return String::new();
        }
        let mut end = best;
        if end < ch.len() {
            let floor = ((end * 3) / 4).max(1);
            for i in (floor..end).rev() {
                if ch[i].is_whitespace() && i > 0 {
                    end = i;
                    break;
                }
            }
        }
        ch[..end].iter().collect::<String>().trim().to_string()
    }

    fn tail(text: &str, max_tokens: usize) -> String {
        let t = text.trim();
        if t.is_empty() || max_tokens == 0 {
            return String::new();
        }
        if estimate_tokens(t) <= max_tokens {
            return t.to_string();
        }
        let ch: Vec<char> = t.chars().collect();
        let (mut low, mut high, mut best) = (0usize, ch.len() - 1, ch.len());
        while low <= high {
            let mid = low + (high - low) / 2;
            let cand: String = ch[mid..].iter().collect();
            if estimate_tokens(&cand) <= max_tokens {
                best = mid;
                if mid == 0 {
                    break;
                }
                high = mid - 1;
            } else {
                low = mid + 1;
            }
        }
        if best >= ch.len() {
            return String::new();
        }
        let mut start = best;
        if start > 0 && !ch[start - 1].is_whitespace() {
            let mx = ch.len().min(start + ((ch.len() - start) / 3).max(1));
            for i in start..mx {
                if ch[i].is_whitespace() && i + 1 < ch.len() {
                    start = i + 1;
                    break;
                }
            }
        }
        ch[start..].iter().collect::<String>().trim().to_string()
    }

    fn hard_split(text: &str, max_tokens: usize, overlap: usize) -> Vec<String> {
        let t = text.trim();
        if t.is_empty() {
            return Vec::new();
        }
        if estimate_tokens(t) <= max_tokens {
            return vec![t.to_string()];
        }
        let ch: Vec<char> = t.chars().collect();
        let n = ch.len();
        let mut pieces = Vec::new();
        let mut start = 0usize;
        while start < n {
            while start < n && ch[start].is_whitespace() {
                start += 1;
            }
            if start >= n {
                break;
            }
            let (mut low, mut high, mut best) = (start + 1, n, start + 1);
            while low <= high {
                let mid = low + (high - low) / 2;
                let cand: String = ch[start..mid].iter().collect();
                if estimate_tokens(&cand) <= max_tokens {
                    best = mid;
                    low = mid + 1;
                } else {
                    if mid == 0 {
                        break;
                    }
                    high = mid - 1;
                }
            }
            let mut end = best;
            if end < n {
                let span = end - start;
                let floor = start + ((span * 3) / 4).max(1);
                for i in (floor..end).rev() {
                    if ch[i].is_whitespace() && i > start {
                        end = i;
                        break;
                    }
                }
            }
            let piece: String = ch[start..end].iter().collect::<String>().trim().to_string();
            if !piece.is_empty() {
                pieces.push(piece);
            }
            if end >= n {
                break;
            }
            if overlap > 0 && end - start > 1 {
                let (mut lo, mut hi, mut bn) = (start + 1, end, end);
                while lo <= hi {
                    let mid = lo + (hi - lo) / 2;
                    let cand: String = ch[mid..end].iter().collect();
                    if estimate_tokens(&cand) <= overlap {
                        bn = mid;
                        if mid == 0 {
                            break;
                        }
                        hi = mid - 1;
                    } else {
                        lo = mid + 1;
                    }
                }
                let mut ns = bn;
                if ns < end && ns > start && !ch[ns - 1].is_whitespace() {
                    let mx = end.min(ns + ((end - ns) / 3).max(1));
                    for i in ns..mx {
                        if ch[i].is_whitespace() && i + 1 < end {
                            ns = i + 1;
                            break;
                        }
                    }
                }
                start = (start + 1).max(ns.min(end));
            } else {
                start = (start + 1).max(end);
            }
        }
        pieces
    }

    fn overlap_tail(&self, sentences: &[(String, usize)], full: &str) -> String {
        if self.config.overlap_tokens == 0 {
            return String::new();
        }
        let mut picked = Vec::new();
        let mut total = 0usize;
        for (text, tok) in sentences.iter().rev() {
            if total + tok <= self.config.overlap_tokens {
                picked.push(text.as_str());
                total += tok;
            } else {
                break;
            }
        }
        if !picked.is_empty() {
            picked.reverse();
            return picked.join(" ");
        }
        Self::tail(full, self.config.overlap_tokens)
    }

    fn body_chunks(&self, sentences: &[String]) -> Vec<String> {
        if sentences.is_empty() {
            return Vec::new();
        }
        let target = self.config.target_body_tokens;
        let mut emitted: Vec<String> = Vec::new();
        let mut cur: Vec<(String, usize)> = Vec::new();
        let mut cur_tok = 0usize;

        for s in sentences {
            let st = estimate_tokens(s);
            if st > target {
                let mut over = s.clone();
                if !cur.is_empty() {
                    let buffered = cur
                        .iter()
                        .map(|x| x.0.as_str())
                        .collect::<Vec<_>>()
                        .join(" ");
                    if buffered.chars().count() < self.config.minimum_chunk_characters && cur_tok < 16 {
                        over = format!("{buffered} {s}");
                    } else {
                        emitted.push(buffered);
                    }
                    cur.clear();
                    cur_tok = 0;
                }
                let pieces = Self::hard_split(&over, target, self.config.overlap_tokens);
                if pieces.is_empty() {
                    continue;
                }
                emitted.extend(pieces[..pieces.len() - 1].iter().cloned());
                let last = pieces.last().unwrap().clone();
                let lt = estimate_tokens(&last);
                if (lt as f64) < (target as f64) / 2.0 {
                    cur = vec![(last, lt)];
                    cur_tok = lt;
                } else {
                    emitted.push(last);
                }
                continue;
            }
            if !cur.is_empty() && cur_tok + st > target {
                let prev = cur
                    .iter()
                    .map(|x| x.0.as_str())
                    .collect::<Vec<_>>()
                    .join(" ");
                emitted.push(prev.clone());
                let ov = self.overlap_tail(&cur, &prev);
                cur.clear();
                cur_tok = 0;
                if !ov.is_empty() {
                    let oc = estimate_tokens(&ov);
                    if oc + st <= target {
                        cur.push((ov, oc));
                        cur_tok = oc;
                    } else if target > st {
                        let sh = Self::tail(&ov, target - st);
                        if !sh.is_empty() {
                            let sc = estimate_tokens(&sh);
                            if sc + st <= target {
                                cur.push((sh, sc));
                                cur_tok = sc;
                            }
                        }
                    }
                }
            }
            cur.push((s.clone(), st));
            cur_tok += st;
        }
        if !cur.is_empty() {
            emitted.push(
                cur.iter()
                    .map(|x| x.0.as_str())
                    .collect::<Vec<_>>()
                    .join(" "),
            );
        }
        emitted
            .into_iter()
            .map(|c| {
                if estimate_tokens(&c) <= target {
                    c
                } else {
                    Self::trunc(&c, target)
                }
            })
            .collect()
    }

    fn prep_title(&self) -> Option<String> {
        if self.config.max_title_tokens == 0 {
            return None;
        }
        let s = sanitize_passage(self.title.as_deref()?);
        if s.is_empty() {
            return None;
        }
        let t = Self::trunc(&s, self.config.max_title_tokens);
        if t.is_empty() {
            None
        } else {
            Some(t)
        }
    }

    fn embed_text(
        &self,
        body: &str,
        title: Option<&str>,
        page_index: usize,
        chunk_index: usize,
    ) -> String {
        let prefix = match title {
            Some(t) => {
                !(page_index == 0
                    && chunk_index == 0
                    && body.to_lowercase().contains(&t.to_lowercase()))
            }
            None => false,
        };
        let cand = match (prefix, title) {
            (true, Some(t)) => format!("{t}\n{body}"),
            _ => body.to_string(),
        };
        if estimate_tokens(&sanitize_passage(&cand)) <= self.config.max_embed_content_tokens {
            return cand;
        }
        if let (true, Some(t)) = (prefix, title) {
            let pt = estimate_tokens(t) + 1;
            let rem = self.config.max_embed_content_tokens.saturating_sub(pt).max(1);
            let bounded = format!("{t}\n{}", Self::trunc(body, rem));
            if estimate_tokens(&sanitize_passage(&bounded)) <= self.config.max_embed_content_tokens {
                return bounded;
            }
        }
        Self::trunc(&cand, self.config.max_embed_content_tokens)
    }

    pub fn chunk(&self, pages: &[String], attachment_key: &str) -> Vec<TextChunk> {
        if pages.is_empty() {
            return Vec::new();
        }
        let title = self.prep_title();
        let ref_start = ((pages.len() as f64 * 0.25) as usize).max(1).min(4);
        let mut in_refs = false;
        let mut out = Vec::new();

        for (pi, raw) in pages.iter().enumerate() {
            let mut kept = Vec::new();
            for line in split_lines(raw) {
                if is_garbled(line) {
                    continue;
                }
                let trimmed = strip_control(line);
                let trimmed = trimmed.trim();
                if !in_refs {
                    if pi >= ref_start && is_references_heading(trimmed) {
                        in_refs = true;
                        continue;
                    }
                    kept.push(line);
                } else if is_appendix_heading(trimmed) {
                    in_refs = false;
                    kept.push(line);
                }
            }
            let filtered = kept.join("\n");
            let san = sanitize_passage(&filtered);
            if san.is_empty() {
                continue;
            }
            if san.chars().count() < self.config.minimum_page_characters && estimate_tokens(&san) < 16 {
                continue;
            }
            let sentences = split_sentences(&san);
            let pieces = self.body_chunks(&sentences);
            let mut ci = 0usize;
            for rp in &pieces {
                let text = rp.trim();
                if text.is_empty() {
                    continue;
                }
                if text.chars().count() < self.config.minimum_chunk_characters
                    && estimate_tokens(text) < 16
                    && pieces.len() > 1
                {
                    continue;
                }
                if text.chars().count() < self.config.minimum_chunk_characters
                    && estimate_tokens(text) < 16
                    && san.chars().count() < self.config.minimum_page_characters
                {
                    continue;
                }
                let emb = self.embed_text(text, title.as_deref(), pi, ci);
                let est = estimate_tokens(&sanitize_passage(&emb));
                let cid = make_chunk_id(attachment_key, pi + 1, ci);
                out.push(TextChunk {
                    chunk_id: cid,
                    attachment_key: attachment_key.to_string(),
                    page_number: pi + 1,
                    chunk_index: ci,
                    text: text.to_string(),
                    embed_text: emb,
                    estimated_tokens: est,
                });
                ci += 1;
            }
        }
        out
    }
}
