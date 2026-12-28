//! Optional SDK cross-check. Reads a local release APK without installing it.
use std::{env, fs::File, io::Read, path::PathBuf, process::Command};

#[test]
#[ignore = "requires FILEMAN_REAL_APK and Android SDK aapt"]
fn published_metadata_matches_sdk() {
    let path = PathBuf::from(env::var_os("FILEMAN_REAL_APK").unwrap())
        .canonicalize()
        .unwrap();
    let dump = Command::new(env::var_os("FILEMAN_AAPT").unwrap_or_else(|| "aapt".into()))
        .args(["dump", "badging"])
        .arg(&path)
        .output()
        .unwrap();
    assert!(dump.status.success());
    let text = String::from_utf8(dump.stdout).unwrap();
    let package = text.lines().find(|s| s.starts_with("package: ")).unwrap();
    let field = |prefix: &str| {
        text.lines()
            .find_map(|s| s.strip_prefix(prefix))
            .and_then(|value| value.strip_prefix('\'')?.strip_suffix('\''))
    };
    for language in ["en", "zh-CN"] {
        let app = fm_mobile::inspect(&path, language).unwrap();
        assert!(package.contains(&format!("name='{}'", app.package)));
        assert!(package.contains(&format!("versionName='{}'", app.version_name.unwrap())));
        assert!(package.contains(&format!("versionCode='{}'", app.version_code.unwrap())));
        for (name, sdk) in [
            ("sdkVersion:", app.min_sdk),
            ("targetSdkVersion:", app.target_sdk),
        ] {
            assert_eq!(field(name).unwrap().parse::<u32>().unwrap(), sdk.unwrap());
        }
        let label = field(&format!("application-label-{language}:"))
            .or_else(|| field("application-label:"))
            .unwrap();
        assert_eq!(app.label.as_deref(), Some(label));
        // aapt badging may list an adaptive XML icon for every density. In that
        // case supply the highest density bitmap from aapt2 dump resources.
        if let Ok(bitmap) = env::var("FILEMAN_APK_PNG") {
            let mut zip = zip::ZipArchive::new(File::open(&path).unwrap()).unwrap();
            let mut expected = Vec::new();
            zip.by_name(&bitmap)
                .unwrap()
                .take(256 * 1024 + 1)
                .read_to_end(&mut expected)
                .unwrap();
            assert!(app.icon.as_ref() == Some(&expected));
        }
        println!("FILEMAN_APK_RELEASE_PASS {language} {}", app.package);
    }
}
