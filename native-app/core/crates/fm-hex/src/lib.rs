//! Read-only byte windows. The caller caches at most four windows and drops
//! in-flight reads on navigation. Offsets are absolute, including past EOF.
use fm_adapter::Remote;
use fm_model::{CoreError, FileEntry, FileKind};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncSeekExt, SeekFrom};

pub const WINDOW: u32 = 256 * 1024;
const STAGED_LIMIT: u64 = 32 * 1024 * 1024;

fn error(e: impl ToString) -> CoreError {
    CoreError::Io {
        detail: e.to_string(),
    }
}

#[derive(Debug, PartialEq)]
pub struct Chunk {
    pub offset: u64,
    pub data: Vec<u8>,
}

fn request(size: u64, offset: u64, length: u32, staged: bool) -> Result<Chunk, CoreError> {
    let offset = offset.min(size);
    let count = (length.min(WINDOW) as u64).min(size - offset) as usize;
    if staged && count > 0 && size > STAGED_LIMIT {
        return Err(CoreError::FileTooLarge {
            max_bytes: STAGED_LIMIT,
        });
    }
    Ok(Chunk {
        offset,
        data: vec![0; count],
    })
}

pub async fn local(path: &str, size: u64, offset: u64, length: u32) -> Result<Chunk, CoreError> {
    let mut chunk = request(size, offset, length, false)?;
    let mut file = tokio::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .await
        .map_err(error)?;
    let metadata = file.metadata().await.map_err(error)?;
    if !metadata.is_file() || metadata.len() != size {
        return Err(error("File changed"));
    }
    if !chunk.data.is_empty() {
        file.seek(SeekFrom::Start(chunk.offset))
            .await
            .map_err(error)?;
        file.read_exact(&mut chunk.data).await.map_err(error)?;
    }
    Ok(chunk)
}

async fn window(
    mut input: impl AsyncRead + Unpin,
    chunk: &mut Chunk,
    staged: bool,
) -> Result<(), CoreError> {
    let mut skip = (&mut input).take(chunk.offset);
    let discarded = tokio::io::copy(&mut skip, &mut tokio::io::sink())
        .await
        .map_err(error)?;
    if discarded != chunk.offset {
        return Err(error("Truncated prefix"));
    }
    input.read_exact(&mut chunk.data).await.map_err(error)?;
    if staged {
        // The adapter stages the entire file. Drain it without keeping a second copy.
        tokio::io::copy(&mut input, &mut tokio::io::sink())
            .await
            .map_err(error)?;
    }
    Ok(())
}

pub async fn remote(
    io: &dyn Remote,
    entry: &FileEntry,
    offset: u64,
    length: u32,
    staged: bool,
) -> Result<Chunk, CoreError> {
    if entry.kind != FileKind::File || entry.symlink_target.is_some() {
        return Err(error("Not a regular file"));
    }
    let mut chunk = request(entry.size, offset, length, staged)?;
    if chunk.data.is_empty() {
        return Ok(chunk);
    }
    let finish = staged || chunk.offset + chunk.data.len() as u64 == entry.size;
    {
        let (input, output) = tokio::io::duplex(64 * 1024);
        let produce = io.read_into(&entry.path, Box::new(output));
        let consume = window(input, &mut chunk, staged);
        tokio::pin!(produce, consume);
        tokio::select! {
            biased;
            result = &mut produce => { result?; consume.await?; }
            result = &mut consume => { result?; if finish { produce.await?; } }
        }
    }
    Ok(chunk)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn sparse_tail_eof_and_no_follow() {
        use std::io::{Seek, Write};
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("a.bin");
        let mut file = std::fs::File::create(&path).unwrap();
        let end = (1u64 << 34) + 13;
        file.seek(SeekFrom::Start(end - 3)).unwrap();
        file.write_all(&[0, 128, 255]).unwrap();
        let name = path.to_str().unwrap();
        assert_eq!(
            local(name, end, end - 3, 40).await.unwrap().data,
            [0, 128, 255]
        );
        assert_eq!(
            local(name, end, u64::MAX, 40).await.unwrap(),
            Chunk {
                offset: end,
                data: vec![]
            }
        );
        assert_eq!(
            local(name, end, 1, u32::MAX).await.unwrap().data.len(),
            WINDOW as usize
        );
        assert!(local(name, end - 1, 0, 1).await.is_err());
        let link = dir.path().join("alias");
        std::os::unix::fs::symlink(&path, &link).unwrap();
        assert!(local(link.to_str().unwrap(), end, 0, 1).await.is_err());
    }

    #[tokio::test]
    async fn stream_prefix_truncation_and_staged_limits() {
        let mut chunk = request(10, 3, 4, false).unwrap();
        window(&b"0123456789"[..], &mut chunk, false).await.unwrap();
        assert_eq!(chunk.data, b"3456");
        assert!(window(&b"012345"[..], &mut chunk, false).await.is_err());
        assert!(window(&b"01"[..], &mut chunk, false).await.is_err());
        assert!(request(STAGED_LIMIT, 0, 1, true).is_ok());
        assert!(matches!(
            request(STAGED_LIMIT + 1, 0, 1, true),
            Err(CoreError::FileTooLarge { .. })
        ));
        assert!(request(STAGED_LIMIT + 1, 0, 1, false).is_ok());
    }
}
