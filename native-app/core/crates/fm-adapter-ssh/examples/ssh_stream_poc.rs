use fm_adapter_ssh::{peak_rss_bytes, SshSession, SshTarget};
use fm_transfer::CancellationToken;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

const GIB: u64 = 1024 * 1024 * 1024;

#[tokio::main]
async fn main() {
    let mut args = std::env::args().skip(1);
    let host = args.next().unwrap_or_else(|| "127.0.0.1".into());
    let port: u16 = args.next().and_then(|s| s.parse().ok()).unwrap_or(2222);
    let user = args
        .next()
        .or_else(|| std::env::var("USER").ok())
        .unwrap_or_else(|| "wtb".into());
    let key = args
        .next()
        .unwrap_or_else(|| "/tmp/sshd_test/user_key".into());
    let total: u64 = args.next().and_then(|s| s.parse().ok()).unwrap_or(GIB);

    let fingerprint = std::env::var("FILEMAN_SSH_FINGERPRINT")
        .expect("Set FILEMAN_SSH_FINGERPRINT to the verified test server fingerprint");
    let target = SshTarget::new(&host, port, &user)
        .with_private_key(&key)
        .with_fingerprint(fingerprint);
    let session = match SshSession::connect(&target).await {
        Ok(session) => session,
        Err(err) => {
            println!("SSH_POC connect_failed={err}");
            std::process::exit(2);
        }
    };
    println!(
        "SSH_POC connected={user}@{host}:{port} transport=russh+russh-sftp backend=openssh-sshd"
    );
    let remote = "/tmp/fileman_ssh_poc_1gb.bin";
    let _ = session.remove_file(remote).await;

    // 1 GiB streaming upload (fixed 256 KiB buffer, no whole-file allocation).
    let started = Instant::now();
    let written = session
        .upload_synthetic(remote, total, None, |_| {})
        .await
        .expect("upload 1GiB");
    let upload_secs = started.elapsed().as_secs_f64();
    let remote_size = session.metadata_size(remote).await.unwrap_or(0);
    println!(
        "SSH_POC upload bytes={} remote_size={} elapsed_s={:.3} mib_per_s={:.1} peak_rss_mib={:.1}",
        written,
        remote_size,
        upload_secs,
        (written as f64 / (1024.0 * 1024.0)) / upload_secs,
        peak_rss_bytes() as f64 / (1024.0 * 1024.0)
    );

    // 1 GiB streaming download.
    let started = Instant::now();
    let read = session
        .download_count(remote, None, |_| {})
        .await
        .expect("download 1GiB");
    let download_secs = started.elapsed().as_secs_f64();
    println!(
        "SSH_POC download bytes={} elapsed_s={:.3} mib_per_s={:.1} peak_rss_mib={:.1}",
        read,
        download_secs,
        (read as f64 / (1024.0 * 1024.0)) / download_secs,
        peak_rss_bytes() as f64 / (1024.0 * 1024.0)
    );

    // Mid-transfer cancel: trigger after >= 64 MiB written, measure token->return latency.
    let cancel = CancellationToken::new();
    let cancel_for_progress = cancel.clone();
    let requested_at = Arc::new(AtomicU64::new(0));
    let requested_for_progress = requested_at.clone();
    let cancel_started = Instant::now();
    let cancel_remote = "/tmp/fileman_ssh_poc_cancel.bin";
    let err = session
        .upload_synthetic(cancel_remote, total, Some(&cancel), |done| {
            if done >= 64 * 1024 * 1024 && requested_for_progress.swap(1, Ordering::SeqCst) == 0 {
                requested_for_progress.store(now_micros(), Ordering::SeqCst);
                cancel_for_progress.cancel();
            }
        })
        .await
        .expect_err("upload should cancel");
    let returned_at = now_micros();
    let latency_ms =
        (returned_at.saturating_sub(requested_at.load(Ordering::SeqCst))) as f64 / 1000.0;
    println!(
        "SSH_POC cancel_upload err={err:?} elapsed_ms={:.1} cancel_to_return_ms={:.2}",
        cancel_started.elapsed().as_secs_f64() * 1000.0,
        latency_ms
    );

    // Mid-download cancel on the 1 GiB remote file.
    let cancel = CancellationToken::new();
    let cancel_token = cancel.clone();
    let seen = Arc::new(AtomicU64::new(0));
    let seen_clone = seen.clone();
    let started = Instant::now();
    let cancel_task = tokio::spawn(async move {
        loop {
            if seen_clone.load(Ordering::SeqCst) >= 64 * 1024 * 1024 {
                cancel_token.cancel();
                return now_micros();
            }
            tokio::time::sleep(Duration::from_millis(1)).await;
        }
    });
    let err = session
        .download_count(remote, Some(&cancel), |done| {
            seen.store(done, Ordering::SeqCst);
        })
        .await
        .expect_err("download should cancel");
    let cancelled_at = cancel_task.await.unwrap();
    let latency = (now_micros().saturating_sub(cancelled_at)) as f64 / 1000.0;
    println!(
        "SSH_POC cancel_download err={err:?} bytes_before_cancel={} elapsed_ms={:.1} cancel_to_return_ms={:.2}",
        seen.load(Ordering::SeqCst),
        started.elapsed().as_secs_f64() * 1000.0,
        latency
    );

    let _ = session.remove_file(remote).await;
    session.close().await;
}

fn now_micros() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_micros() as u64)
        .unwrap_or(0)
}
