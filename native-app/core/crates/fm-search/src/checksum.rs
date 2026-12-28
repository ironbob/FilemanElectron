//! Streaming file checksums. Compare file contents only, never credentials.
use fm_adapter::Remote;
use fm_model::{ChecksumAlgo, CoreError, FileEntry, FileKind};
use fm_transfer::CancellationToken;
use sha2::Digest;
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncReadExt};

enum Hasher {
    Md5(md5::Context),
    Sha1(sha1::Sha1),
    Sha256(sha2::Sha256),
}

impl Hasher {
    fn new(algorithm: ChecksumAlgo) -> Self {
        match algorithm {
            ChecksumAlgo::Md5 => Self::Md5(md5::Context::new()),
            ChecksumAlgo::Sha1 => Self::Sha1(sha1::Sha1::new()),
            ChecksumAlgo::Sha256 => Self::Sha256(sha2::Sha256::new()),
        }
    }
    fn update(&mut self, bytes: &[u8]) {
        match self {
            Self::Md5(h) => h.consume(bytes),
            Self::Sha1(h) => h.update(bytes),
            Self::Sha256(h) => h.update(bytes),
        }
    }
    fn finish(self) -> String {
        match self {
            Self::Md5(h) => format!("{:x}", h.finalize()),
            Self::Sha1(h) => hex::encode(h.finalize()),
            Self::Sha256(h) => hex::encode(h.finalize()),
        }
    }
}

fn failed(detail: impl ToString) -> CoreError {
    CoreError::Io {
        detail: detail.to_string(),
    }
}

/// Reads use fixed memory even if a device reports an unreasonable size.
async fn digest(
    mut input: impl AsyncRead + Unpin,
    algorithm: ChecksumAlgo,
    length: u64,
    timeout: Duration,
    mut report: impl FnMut(u64),
) -> Result<String, CoreError> {
    let mut hash = Hasher::new(algorithm);
    let mut count = 0u64;
    let mut buf = vec![0u8; 128 * 1024];
    loop {
        let n = tokio::time::timeout(timeout, input.read(&mut buf))
            .await
            .map_err(|_| failed("Checksum read timed out"))?
            .map_err(failed)?;
        if n == 0 {
            break;
        }
        count = count
            .checked_add(n as u64)
            .filter(|&n| n <= length)
            .ok_or_else(|| failed("File grew during checksum"))?;
        hash.update(&buf[..n]);
        report(count);
    }
    if count != length {
        return Err(failed("File truncated during checksum"));
    }
    if count == 0 {
        report(0);
    }
    Ok(hash.finish())
}

/// Both local and connected endpoints use the file queue's read-only adapter.
/// The producer can fail *after* delivering all bytes. Wait for its final status
/// and re-stat the source before publishing a result.
pub async fn checksum(
    io: &dyn Remote,
    file: &FileEntry,
    algorithm: ChecksumAlgo,
    cancel: &CancellationToken,
    report: impl FnMut(u64),
) -> Result<String, CoreError> {
    if file.kind != FileKind::File {
        return Err(CoreError::UnsupportedCapability {
            cap: "Checksum requires a regular file".into(),
        });
    }
    let (input, output) = tokio::io::duplex(256 * 1024);
    let run = async {
        let (_, value) = tokio::try_join!(
            io.read_into(&file.path, Box::new(output)),
            digest(input, algorithm, file.size, io.read_timeout(), report)
        )?;
        let after = tokio::time::timeout(Duration::from_secs(30), io.stat(&file.path))
            .await
            .map_err(|_| failed("Checksum metadata timed out"))??;
        if after.as_ref() != Some(file) {
            return Err(failed("File changed during checksum"));
        }
        Ok(value)
    };
    tokio::select! {
        biased;
        _ = cancel.cancelled() => Err(CoreError::Cancelled),
        result = run => result,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    const TIMEOUT: Duration = Duration::from_secs(2);

    #[tokio::test]
    async fn standard_vectors_and_empty_files() {
        for (algo, expected) in [
            (ChecksumAlgo::Md5, "900150983cd24fb0d6963f7d28e17f72"),
            (
                ChecksumAlgo::Sha1,
                "a9993e364706816aba3e25717850c26c9cd0d89d",
            ),
            (
                ChecksumAlgo::Sha256,
                "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
            ),
        ] {
            let mut bytes = vec![];
            let result = digest(&b"abc"[..], algo, 3, TIMEOUT, |n| bytes.push(n))
                .await
                .unwrap();
            assert_eq!(result, expected);
            assert_eq!(bytes, [3]);
        }
        let result = digest(tokio::io::empty(), ChecksumAlgo::Sha256, 0, TIMEOUT, |n| {
            assert_eq!(n, 0)
        })
        .await
        .unwrap();
        assert_eq!(
            result,
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
    }

    #[tokio::test]
    async fn reports_progress_and_rejects_size_changes() {
        let sample = vec![b'a'; 1_000_000];
        let mut seen = vec![];
        let hash = digest(&sample[..], ChecksumAlgo::Sha256, 1_000_000, TIMEOUT, |n| {
            seen.push(n)
        })
        .await
        .unwrap();
        assert_eq!(
            hash,
            "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"
        );
        assert!(seen.len() > 1 && seen.windows(2).all(|w| w[0] < w[1]));
        assert_eq!(seen.last(), Some(&1_000_000));
        for wrong in [2, 4] {
            assert!(
                digest(&b"abc"[..], ChecksumAlgo::Md5, wrong, TIMEOUT, |_| {})
                    .await
                    .is_err()
            );
        }
    }
}
