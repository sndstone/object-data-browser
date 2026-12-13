use super::*;
use crate::benchmark::benchmark_payload;
use crate::benchmark_backend::MemoryPayload;
use bytes::Bytes;
use sha2::Digest;
use std::collections::{HashMap, VecDeque};
use std::io::Write;
use std::path::PathBuf;
use std::sync::atomic::AtomicU64;
use std::sync::Mutex;
use std::{fs, io};
use tokio::io::AsyncWriteExt;
use tokio::sync::OnceCell;
use uuid::Uuid;

pub enum SelectedDigest {
    Sha256(sha2::Sha256),
    Sha1(sha1::Sha1),
    Md5(md5::Md5),
    Crc(crc_fast::Digest),
}
impl SelectedDigest {
    pub fn new(algorithm: &str) -> Self {
        match algorithm {
            "crc32" => Self::Crc(crc_fast::Digest::new(crc_fast::CrcAlgorithm::Crc32IsoHdlc)),
            "crc32c" => Self::Crc(crc_fast::Digest::new(crc_fast::CrcAlgorithm::Crc32Iscsi)),
            "md5" => Self::Md5(md5::Md5::new()),
            "sha1" => Self::Sha1(sha1::Sha1::new()),
            _ => Self::Sha256(sha2::Sha256::new()),
        }
    }
    pub fn update(&mut self, bytes: &[u8]) {
        match self {
            Self::Sha256(hash) => hash.update(bytes),
            Self::Sha1(hash) => hash.update(bytes),
            Self::Md5(hash) => hash.update(bytes),
            Self::Crc(hash) => {
                hash.update(bytes);
            }
        }
    }
    pub fn finish(self) -> String {
        let bytes = match self {
            Self::Sha256(hash) => hash.finalize().to_vec(),
            Self::Sha1(hash) => hash.finalize().to_vec(),
            Self::Md5(hash) => hash.finalize().to_vec(),
            Self::Crc(hash) => (hash.finalize() as u32).to_be_bytes().to_vec(),
        };
        bytes.iter().map(|byte| format!("{byte:02x}")).collect()
    }
}

pub const HISTORY_LIMIT: usize = 10_000;
#[derive(Debug, Default)]
pub struct Metrics {
    pub retries: AtomicU64,
    pub errors: AtomicU64,
}
#[derive(Default)]
struct Cache {
    entries: VecDeque<(String, Arc<MemoryPayload>)>,
    bytes: usize,
}
pub struct Resources {
    pub metrics: Arc<Metrics>,
    cache: Mutex<Cache>,
    fixed: HashMap<usize, OnceCell<Arc<MemoryPayload>>>,
    budget: usize,
    max_entry: usize,
    in_memory: bool,
    pub csv: Mutex<Option<io::BufWriter<fs::File>>>,
}
impl Resources {
    pub fn new(config: &Value) -> Self {
        let budget = config["dataCacheMb"].as_u64().unwrap_or(64).min(1024) as usize * 1024 * 1024;
        let workers = config["concurrentThreads"]
            .as_u64()
            .unwrap_or(1)
            .clamp(1, 64)
            .min(config["maxPoolConnections"].as_u64().unwrap_or(10).max(1))
            as usize;
        // Identical data needs only one immutable buffer per size, independent
        // of parallelism. Reserve only when the entire fixed set fits. All
        // other configurations retain the bounded per-worker spill policy.
        let in_memory = config["inMemoryData"].as_bool().unwrap_or(true);
        let mut fixed = HashMap::new();
        if in_memory && config["randomData"] == false {
            let mut remaining = budget;
            for size in config["objectSizes"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(Value::as_u64)
            {
                let size = size as usize;
                if fixed.contains_key(&size) {
                    continue;
                }
                if size > remaining {
                    fixed.clear();
                    break;
                }
                remaining -= size;
                fixed.insert(size, OnceCell::new());
            }
        }
        Self {
            fixed,
            metrics: Arc::new(Metrics::default()),
            cache: Mutex::new(Cache::default()),
            csv: Mutex::new(None),
            budget,
            max_entry: (budget / workers).max(256 * 1024),
            in_memory,
        }
    }
    pub fn cache_bytes(&self) -> usize {
        self.cache.lock().unwrap().bytes
            + self
                .fixed
                .iter()
                .filter_map(|(size, cell)| cell.get().map(|_| *size))
                .sum::<usize>()
    }

    pub fn fixed_sha256(&self, size: usize) -> Option<String> {
        Some(self.fixed.get(&size)?.get()?.sha256().to_owned())
    }
    pub fn flush_records(&self) -> Result<(), SidecarError> {
        if let Some(writer) = self.csv.lock().unwrap().as_mut() {
            writer.flush().map_err(io_error)?;
        }
        Ok(())
    }
    pub async fn payload(
        &self,
        run: &str,
        key: &str,
        size: usize,
        random: bool,
    ) -> Result<Payload, SidecarError> {
        if let Some(cell) = self.fixed.get(&size).filter(|_| !random) {
            let data = cell
                .get_or_try_init(|| async move {
                    // Initializing a large signed payload can take longer than a
                    // network round trip. Keep the async executor responsive.
                    tokio::task::spawn_blocking(move || {
                        Arc::new(MemoryPayload::new(Bytes::from(benchmark_payload(
                            "", "", size, false,
                        ))))
                    })
                    .await
                    .map_err(io_error)
                })
                .await?;
            return Ok(Payload::Memory(data.clone()));
        }
        if self.fixed.is_empty() && self.in_memory && size <= self.max_entry {
            // Fixed payloads are all the same byte, independent of object key.
            let identity = if random {
                format!("{run}\0{key}\0{size}")
            } else {
                size.to_string()
            };
            {
                let mut cache = self.cache.lock().unwrap();
                if let Some(index) = cache.entries.iter().position(|v| v.0 == identity) {
                    let entry = cache.entries.remove(index).unwrap();
                    let bytes = entry.1.clone();
                    cache.entries.push_back(entry);
                    return Ok(Payload::Memory(bytes));
                }
            }
            let bytes = Arc::new(MemoryPayload::new(Bytes::from(benchmark_payload(
                run, key, size, random,
            ))));
            let mut cache = self.cache.lock().unwrap();
            if size <= self.budget {
                // Another worker may have filled the same entry in the meantime.
                if !random {
                    if let Some((_, existing)) =
                        cache.entries.iter().find(|entry| entry.0 == identity)
                    {
                        return Ok(Payload::Memory(existing.clone()));
                    }
                }
                while cache.bytes + size > self.budget {
                    if let Some((_, old)) = cache.entries.pop_front() {
                        cache.bytes -= old.bytes().len();
                    } else {
                        break;
                    }
                }
                cache.bytes += size;
                cache.entries.push_back((identity, bytes.clone()));
            }
            return Ok(Payload::Memory(bytes));
        }
        let path = std::env::temp_dir().join(format!(
            "object-browser-benchmark-{}.payload",
            Uuid::new_v4()
        ));
        let payload = Payload::File(path.clone());
        let mut file = tokio::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&path)
            .await
            .map_err(io_error)?;
        let pattern = pattern(run, key, size, random);
        let mut buffer = vec![0; 256 * 1024];
        let mut offset = 0;
        while offset < size {
            let count = buffer.len().min(size - offset);
            fill(&mut buffer[..count], &pattern, offset);
            file.write_all(&buffer[..count]).await.map_err(io_error)?;
            offset += count;
        }
        file.flush().await.map_err(io_error)?;
        Ok(payload)
    }
}
fn io_error(error: impl std::fmt::Display) -> SidecarError {
    SidecarError::new("engine_unavailable", error.to_string())
}
pub enum Payload {
    Memory(Arc<MemoryPayload>),
    File(PathBuf),
}
impl Drop for Payload {
    fn drop(&mut self) {
        if let Self::File(path) = self {
            let _ = fs::remove_file(path);
        }
    }
}
pub fn pattern(run: &str, key: &str, size: usize, random: bool) -> Vec<u8> {
    if !random {
        return vec![b'A'];
    }
    let seed = format!("{run}:{key}:{size}").into_bytes();
    (0..(seed.len() * 8).clamp(64, 4096))
        .map(|i| (seed[i % seed.len()] as usize + i * 17) as u8)
        .collect()
}
pub fn fill(bytes: &mut [u8], pattern: &[u8], offset: usize) {
    if let [byte] = pattern {
        bytes.fill(*byte);
        return;
    }
    let mut written = 0;
    while written < bytes.len() {
        let start = (offset + written) % pattern.len();
        let count = (bytes.len() - written).min(pattern.len() - start);
        bytes[written..written + count].copy_from_slice(&pattern[start..start + count]);
        written += count;
    }
}
pub fn validate(config: &Value) -> Result<(), SidecarError> {
    if !matches!(
        config["checksumAlgorithm"].as_str().unwrap_or("sha256"),
        "sha256" | "sha1" | "md5" | "crc32" | "crc32c"
    ) {
        return Err(SidecarError::new(
            "invalid_config",
            "Choose SHA256, SHA1, MD5, CRC32 or CRC32C for benchmark checksum validation.",
        ));
    }
    if !(1..=100_000).contains(&config["objectCount"].as_u64().unwrap_or(100))
        || !(1..=64).contains(&config["concurrentThreads"].as_u64().unwrap_or(1))
        || config["dataCacheMb"].as_i64().unwrap_or(64) < 0
        || config["dataCacheMb"].as_u64().unwrap_or(64) > 1024
    {
        return Err(SidecarError::new(
            "invalid_config",
            "Benchmark requires 1–100000 objects, 1–64 workers and 0–1024 MiB cache.",
        ));
    }
    if config["objectSizes"].as_array().is_some_and(|sizes| {
        sizes
            .iter()
            .any(|v| !(1..=512 * 1024 * 1024).contains(&v.as_u64().unwrap_or(0)))
    }) {
        return Err(SidecarError::new(
            "invalid_config",
            "Benchmark object sizes must be 1 byte–512 MiB.",
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn disk_payload_is_repeatable_and_removed_after_use() {
        let resources = Resources::new(&json!({"inMemoryData":false,"dataCacheMb":1}));
        let payload = resources.payload("run", "key", 524301, true).await.unwrap();
        let path = match &payload {
            Payload::File(path) => path.clone(),
            _ => panic!("expected disk payload"),
        };
        let expected = benchmark_payload("run", "key", 524301, true);
        for _ in 0..2 {
            let bytes = tokio::fs::read(&path).await.unwrap();
            assert_eq!(bytes, expected);
        }
        assert_eq!(resources.cache_bytes(), 0);
        drop(payload);
        assert!(!path.exists());
    }
    #[tokio::test]
    async fn only_identical_fixed_payloads_share_cache_entries_across_keys() {
        let resources = Resources::new(&json!({"inMemoryData":true,"dataCacheMb":1}));
        for (key, size, random, expected) in [
            ("a", 128, false, 128),
            ("b", 128, false, 128),
            ("b", 64, false, 192),
            ("a", 128, true, 320),
            ("b", 128, true, 448),
        ] {
            let payload = resources.payload("run", key, size, random).await.unwrap();
            let Payload::Memory(bytes) = &payload else {
                panic!("expected a cached payload")
            };
            assert_eq!(
                bytes.bytes().as_ref(),
                benchmark_payload("run", key, size, random)
            );
            assert_eq!(resources.cache_bytes(), expected);
        }
    }

    #[tokio::test]
    async fn fixed_payloads_share_one_allocation_within_the_total_budget() {
        let config = json!({"inMemoryData":true,"randomData":false,"concurrentThreads":16,
            "dataCacheMb":1,"objectSizes":[786432,262144,786432]});
        let resources = Resources::new(&config);
        assert!(resources.fixed_sha256(786432).is_none());
        let (a, b) = tokio::join!(
            resources.payload("run", "a", 786432, false),
            resources.payload("run", "b", 786432, false)
        );
        let (a, b) = (a.unwrap(), b.unwrap());
        let (Payload::Memory(first), Payload::Memory(second)) = (&a, &b) else {
            panic!("expected shared payload")
        };
        assert!(Arc::ptr_eq(first, second));
        let mut hash = SelectedDigest::new("sha256");
        hash.update(first.bytes());
        assert_eq!(resources.fixed_sha256(786432), Some(hash.finish()));
        assert_eq!(resources.cache_bytes(), 786432);
        let _small = resources.payload("run", "c", 262144, false).await.unwrap();
        assert_eq!(resources.cache_bytes(), 1048576);
        for field in [
            json!({"randomData":true}),
            json!({"inMemoryData":false}),
            json!({"objectSizes":[786432,262145]}),
            json!({"dataCacheMb":0}),
        ] {
            let mut settings = config.clone();
            settings
                .as_object_mut()
                .unwrap()
                .extend(field.as_object().unwrap().clone());
            let other = Resources::new(&settings);
            assert!(other.fixed.is_empty());
            let body = other
                .payload("run", "a", 786432, settings["randomData"] == true)
                .await
                .unwrap();
            assert!(matches!(body, Payload::File(_)));
        }
    }

    #[tokio::test]
    async fn cache_evicts_entries_at_the_configured_byte_budget() {
        let resources =
            Resources::new(&json!({"inMemoryData":true,"dataCacheMb":1,"concurrentThreads":1}));
        for index in 0..4 {
            let payload = resources
                .payload("run", &format!("key-{index}"), 600_000, true)
                .await
                .unwrap();
            assert!(matches!(payload, Payload::Memory(_)));
            assert_eq!(resources.cache_bytes(), 600_000);
        }
    }
}
