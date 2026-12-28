use fm_adapter_android::{AdbClient, ADB_DEFAULT_ADDR};
use std::time::Instant;

#[tokio::main]
async fn main() {
    let addr = std::env::args()
        .nth(1)
        .unwrap_or_else(|| ADB_DEFAULT_ADDR.to_string());
    let client = AdbClient::new(&addr);
    let started = Instant::now();
    match client.host_version().await {
        Ok(version) => {
            let devices = client.host_devices().await.unwrap_or_default();
            println!(
                "ADB_PROBE addr={} version=0x{:x} ({}) devices={} elapsed_ms={:.3}",
                addr,
                version,
                version,
                devices.len(),
                started.elapsed().as_secs_f64() * 1000.0
            );
            for device in devices {
                println!(
                    "  serial={} state={:?} model={:?} authorized={}",
                    device.serial,
                    device.state,
                    device.model,
                    device.is_authorized()
                );
            }
        }
        Err(err) => {
            println!("ADB_PROBE addr={addr} error={err}");
            std::process::exit(2);
        }
    }
}
