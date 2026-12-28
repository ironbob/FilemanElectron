use fm_adapter_ios::IosLibrary;

fn main() {
    let path = std::env::var_os("FILEMAN_TEST_IOS_LIB").expect("Supply the staged iOS library");
    let library = unsafe { IosLibrary::load(std::path::Path::new(&path)) }.expect("load AFC");
    match library.device_list() {
        Ok(udids) => {
            println!(
                "IOS_PROBE devices={} backend=libimobiledevice-cffi",
                udids.len()
            );
            for udid in udids {
                println!(
                    "  udid={} pairing={:?}",
                    udid,
                    library.pairing_status(&udid)
                );
            }
        }
        Err(err) => {
            println!("IOS_PROBE error={err}");
            std::process::exit(2);
        }
    }
}
