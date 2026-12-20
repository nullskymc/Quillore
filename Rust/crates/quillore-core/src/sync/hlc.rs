use std::cmp::Ordering;

/// Lexicographically sortable Hybrid Logical Clock matching Swift `BlobMetadataSync.swift`:
/// `%016lld:%04d:<deviceID>` (e.g. `00001765850000000:0000:devA`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HlcTimestamp {
    pub wall_millis: i64,
    pub counter: u16,
    pub device_id: String,
}

impl HlcTimestamp {
    pub fn new(wall_millis: i64, counter: u16, device_id: impl Into<String>) -> Self {
        Self {
            wall_millis: wall_millis.max(0),
            counter: counter.min(9999),
            device_id: device_id.into(),
        }
    }

    pub fn raw_value(&self) -> String {
        let ms = self.wall_millis.max(0);
        let c = self.counter.min(9999);
        format!("{ms:016}:{c:04}:{}", self.device_id)
    }
}

impl PartialOrd for HlcTimestamp {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl Ord for HlcTimestamp {
    fn cmp(&self, other: &Self) -> Ordering {
        self.raw_value().cmp(&other.raw_value())
    }
}

pub struct HybridLogicalClock;

impl HybridLogicalClock {
    pub fn parse(raw: &str) -> Option<HlcTimestamp> {
        let mut parts = raw.splitn(3, ':');
        let ms: i64 = parts.next()?.parse().ok()?;
        let counter: u16 = parts.next()?.parse().ok()?;
        let device_id = parts.next()?;
        if ms < 0 || counter > 9999 || device_id.is_empty() {
            return None;
        }
        Some(HlcTimestamp::new(ms, counter, device_id))
    }

    fn advance_counter(wall_millis: i64, counter: u16) -> (i64, u16) {
        if counter >= 9999 {
            (wall_millis.saturating_add(1), 0)
        } else {
            (wall_millis, counter + 1)
        }
    }

    pub fn tick(last: Option<&str>, now_millis: i64, device_id: &str) -> String {
        if let Some(prev) = last.and_then(Self::parse) {
            if now_millis > prev.wall_millis {
                HlcTimestamp::new(now_millis, 0, device_id).raw_value()
            } else {
                let (w, c) = Self::advance_counter(prev.wall_millis, prev.counter);
                HlcTimestamp::new(w, c, device_id).raw_value()
            }
        } else {
            HlcTimestamp::new(now_millis, 0, device_id).raw_value()
        }
    }

    pub fn observe(last: Option<&str>, remote: &str, now_millis: i64, device_id: &str) -> String {
        let prev = last.and_then(Self::parse);
        let Some(rem) = Self::parse(remote) else {
            return Self::tick(last, now_millis, device_id);
        };
        let prev_wall = prev.as_ref().map(|p| p.wall_millis).unwrap_or(0);
        let max_wall = now_millis.max(prev_wall).max(rem.wall_millis);
        let (final_wall, counter) = if max_wall == prev_wall && max_wall == rem.wall_millis {
            let base = prev.as_ref().map(|p| p.counter).unwrap_or(0).max(rem.counter);
            Self::advance_counter(max_wall, base)
        } else if max_wall == prev_wall {
            let base = prev.as_ref().map(|p| p.counter).unwrap_or(0);
            Self::advance_counter(max_wall, base)
        } else if max_wall == rem.wall_millis {
            Self::advance_counter(max_wall, rem.counter)
        } else {
            (max_wall, 0)
        };
        HlcTimestamp::new(final_wall, counter, device_id).raw_value()
    }
}

/// Matches `BlobMetadataSync.shouldApply` and `protocol/fixtures/blobstore-sync.json`:
/// returns `false` if local HLC >= remote HLC, or if this device has an unsent local outbox edit
/// with `updated_at` strictly greater than `remote_updated_at`.
pub fn should_apply(
    local_hlc: Option<&str>,
    remote_hlc: &str,
    pending_local_updated_at: Option<i64>,
    remote_updated_at: i64,
) -> bool {
    if let Some(local) = local_hlc {
        let local_wins = match (
            HybridLogicalClock::parse(local),
            HybridLogicalClock::parse(remote_hlc),
        ) {
            (Some(l), Some(r)) => {
                (l.wall_millis, l.counter, l.device_id.as_str())
                    >= (r.wall_millis, r.counter, r.device_id.as_str())
            }
            _ => local >= remote_hlc,
        };
        if local_wins {
            return false;
        }
    }
    if let Some(pending_at) = pending_local_updated_at {
        if pending_at > remote_updated_at {
            return false;
        }
    }
    true
}
