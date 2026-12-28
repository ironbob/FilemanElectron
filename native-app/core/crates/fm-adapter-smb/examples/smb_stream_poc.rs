use fm_adapter_smb::{Smb2Client, SmbEndpoint};
use fm_transfer::CancellationToken;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

const GIB: u64 = 1024 * 1024 * 1024;

fn now_micros() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_micros() as u64)
        .unwrap_or(0)
}

fn peak_rss_bytes() -> u64 {
    let mut usage = std::mem::MaybeUninit::<libc::rusage>::uninit();
    let rc = unsafe { libc::getrusage(libc::RUSAGE_SELF, usage.as_mut_ptr()) };
    if rc != 0 {
        return 0;
    }
    let usage = unsafe { usage.assume_init() };
    #[cfg(target_os = "macos")]
    {
        usage.ru_maxrss.max(0) as u64
    }
    #[cfg(not(target_os = "macos"))]
    {
        (usage.ru_maxrss.max(0) as u64) * 1024
    }
}

fn main() {
    let mut args = std::env::args().skip(1);
    let server = args.next().unwrap_or_else(|| "127.0.0.1:1445".into());
    let share = args.next().unwrap_or_else(|| "share".into());
    let user = args.next().unwrap_or_default();
    let password = args.next().unwrap_or_default();
    let total: u64 = args.next().and_then(|s| s.parse().ok()).unwrap_or(GIB);

    let endpoint = SmbEndpoint::new(&server, &share, &user, &password);
    let mut client = match Smb2Client::connect(&endpoint) {
        Ok(client) => client,
        Err(err) => {
            println!("SMB_POC connect_failed={err}");
            std::process::exit(2);
        }
    };
    println!(
        "SMB_POC connected={} share={} user={:?} protocol=0x{:04x} backend=libsmb2-cffi library=libsmb2.dylib",
        server,
        share,
        user,
        client.protocol_version()
    );
    let remote = "fileman_smb_poc_1gb.bin";
    let _ = client.remove_file(remote);

    // 1 GiB streaming write through libsmb2_write (256 KiB buffer).
    let started = Instant::now();
    let written = client
        .upload_synthetic(remote, total, None, |_| {})
        .expect("smb upload 1GiB");
    let upload_secs = started.elapsed().as_secs_f64();
    println!(
        "SMB_POC upload bytes={} elapsed_s={:.3} mib_per_s={:.1} peak_rss_mib={:.1}",
        written,
        upload_secs,
        (written as f64 / (1024.0 * 1024.0)) / upload_secs,
        peak_rss_bytes() as f64 / (1024.0 * 1024.0)
    );

    // 1 GiB streaming read.
    let started = Instant::now();
    let read = client
        .download_count(remote, None, |_| {})
        .expect("smb download 1GiB");
    let download_secs = started.elapsed().as_secs_f64();
    println!(
        "SMB_POC download bytes={} elapsed_s={:.3} mib_per_s={:.1} peak_rss_mib={:.1}",
        read,
        download_secs,
        (read as f64 / (1024.0 * 1024.0)) / download_secs,
        peak_rss_bytes() as f64 / (1024.0 * 1024.0)
    );

    // Cancel mid-write after >= 64 MiB.
    let cancel = CancellationToken::new();
    let cancel_for_progress = cancel.clone();
    let requested = Arc::new(AtomicU64::new(0));
    let requested_for_progress = requested.clone();
    let remote_cancel = "fileman_smb_poc_cancel.bin";
    let started = Instant::now();
    let err = client
        .upload_synthetic(remote_cancel, total, Some(&cancel), |done| {
            if done >= 64 * 1024 * 1024 && requested_for_progress.swap(1, Ordering::SeqCst) == 0 {
                requested_for_progress.store(now_micros(), Ordering::SeqCst);
                cancel_for_progress.cancel();
            }
        })
        .expect_err("upload should cancel");
    let latency_ms =
        (now_micros().saturating_sub(requested.load(Ordering::SeqCst))) as f64 / 1000.0;
    println!(
        "SMB_POC cancel_upload err={err:?} elapsed_ms={:.1} cancel_to_return_ms={:.2}",
        started.elapsed().as_secs_f64() * 1000.0,
        latency_ms
    );

    // Cancel mid-read of the 1 GiB file.
    let cancel = CancellationToken::new();
    let cancel_token = cancel.clone();
    let seen = Arc::new(AtomicU64::new(0));
    let seen_clone = seen.clone();
    let cancel_task = std::thread::spawn(move || loop {
        if seen_clone.load(Ordering::SeqCst) >= 64 * 1024 * 1024 {
            cancel_token.cancel();
            return now_micros();
        }
        std::thread::sleep(Duration::from_micros(500));
    });
    let started = Instant::now();
    let err = client
        .download_count(remote, Some(&cancel), |done| {
            seen.store(done, Ordering::SeqCst);
        })
        .expect_err("download should cancel");
    let cancelled_at = cancel_task.join().unwrap();
    let latency_ms = (now_micros().saturating_sub(cancelled_at)) as f64 / 1000.0;
    println!(
        "SMB_POC cancel_download err={err:?} bytes_before_cancel={} elapsed_ms={:.1} cancel_to_return_ms={:.2}",
        seen.load(Ordering::SeqCst),
        started.elapsed().as_secs_f64() * 1000.0,
        latency_ms
    );

    let _ = client.remove_file(remote);
}
