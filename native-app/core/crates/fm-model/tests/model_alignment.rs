use fm_model::*;

const ALL_TRUE: [&str; 22] = [
    "canRead",
    "canWrite",
    "canDelete",
    "canRename",
    "canMkdir",
    "canList",
    "canStat",
    "canCopy",
    "canMove",
    "canSearch",
    "canCopyFrom",
    "canCopyTo",
    "canMoveFrom",
    "canMoveTo",
    "canStream",
    "canCaptureScreenshot",
    "canArchive",
    "canRecycle",
    "canGrepContent",
    "canSymlink",
    "canChmod",
    "canChown",
];

fn flag(caps: &DeviceCapabilities, name: &str) -> bool {
    caps.boolean_flags()
        .iter()
        .find(|(key, _)| *key == name)
        .map(|(_, value)| *value)
        .unwrap_or_else(|| panic!("unknown capability flag {name}"))
}

fn false_flags(caps: &DeviceCapabilities) -> Vec<&'static str> {
    caps.boolean_flags()
        .iter()
        .filter(|(_, value)| !*value)
        .map(|(name, _)| *name)
        .collect()
}

#[test]
fn capabilities_have_exactly_22_boolean_fields() {
    let local = DeviceCapabilities::local();
    let flags = local.boolean_flags();
    assert_eq!(flags.len(), 22);
    let names: Vec<&str> = flags.iter().map(|(name, _)| *name).collect();
    assert_eq!(names, ALL_TRUE);
}

#[test]
fn capability_presets_match_capabilities_ts() {
    let local = DeviceCapabilities::local();
    assert_eq!(false_flags(&local), vec!["canCaptureScreenshot"]);
    assert_eq!(local.max_file_size, None);
    assert_eq!(local.readonly_paths, None);

    let smb = DeviceCapabilities::smb();
    assert_eq!(
        false_flags(&smb),
        vec!["canCaptureScreenshot", "canSymlink", "canChmod", "canChown"]
    );
    assert!(flag(&smb, "canRecycle"));
    assert!(flag(&smb, "canGrepContent"));

    let ssh = DeviceCapabilities::ssh();
    assert_eq!(false_flags(&ssh), vec!["canCaptureScreenshot"]);
    assert!(flag(&ssh, "canSymlink") && flag(&ssh, "canChmod") && flag(&ssh, "canChown"));
    assert_eq!(ssh.readonly_paths, None);

    let webdav = DeviceCapabilities::webdav();
    assert_eq!(
        false_flags(&webdav),
        vec!["canCaptureScreenshot", "canSymlink", "canChmod", "canChown"]
    );
    assert!(flag(&webdav, "canGrepContent"));

    let android = DeviceCapabilities::android();
    assert_eq!(false_flags(&android), vec!["canSymlink", "canChown"]);
    assert!(flag(&android, "canChmod"));
    assert_eq!(
        android.readonly_paths.as_deref(),
        Some(
            [
                "/system".to_string(),
                "/vendor".to_string(),
                "/product".to_string(),
                "/data/app".to_string()
            ]
            .as_slice()
        )
    );

    let ohos = DeviceCapabilities::ohos();
    assert_eq!(
        false_flags(&ohos),
        vec!["canStream", "canSymlink", "canChown"]
    );
    assert_eq!(
        ohos.readonly_paths.as_deref(),
        Some(["/system".to_string(), "/vendor".to_string()].as_slice())
    );

    let ios = DeviceCapabilities::ios();
    assert_eq!(
        false_flags(&ios),
        vec![
            "canCopy",
            "canMove",
            "canSearch",
            "canStream",
            "canGrepContent",
            "canSymlink",
            "canChmod",
            "canChown"
        ]
    );
    assert_eq!(ios.max_file_size, Some(2 * 1024 * 1024 * 1024));
    assert!(flag(&ios, "canCopyFrom") && flag(&ios, "canCopyTo"));
    assert!(flag(&ios, "canMoveFrom") && flag(&ios, "canMoveTo"));
    assert!(flag(&ios, "canCaptureScreenshot"));
}

#[test]
fn default_remote_capabilities_match_ts() {
    let webdav = DeviceCapabilities::default_remote(DeviceType::Webdav);
    assert!(!webdav.can_stream);
    assert!(webdav.can_grep_content);
    assert!(!webdav.can_symlink);
    assert!(!webdav.can_capture_screenshot);

    let android = DeviceCapabilities::default_remote(DeviceType::Android);
    assert!(android.can_capture_screenshot && android.can_chmod);
    assert!(!android.can_symlink && !android.can_chown);

    let ios = DeviceCapabilities::default_remote(DeviceType::Ios);
    assert!(ios.can_capture_screenshot);
    assert!(!ios.can_grep_content);
    assert!(!ios.can_symlink && !ios.can_chmod);
}

#[test]
fn readonly_paths_use_segment_boundary_semantics() {
    let android = DeviceCapabilities::android();
    assert!(android.is_path_read_only("/system"));
    assert!(android.is_path_read_only("/system/bin"));
    assert!(android.is_path_read_only("/vendor/lib64/libfoo.so"));
    assert!(!android.is_path_read_only("/system_data"));
    assert!(!android.is_path_read_only("/sdcard"));

    let smb = DeviceCapabilities::smb();
    assert!(!smb.is_path_read_only("/system"));
}

#[test]
fn cross_device_transfer_rules() {
    let local = DeviceCapabilities::local();
    let ios = DeviceCapabilities::ios();
    let smb = DeviceCapabilities::smb();
    assert!(DeviceCapabilities::can_copy_between(&local, &smb));
    assert!(DeviceCapabilities::can_copy_between(&ios, &smb));
    assert!(DeviceCapabilities::can_move_between(&ios, &local));
    assert!(DeviceCapabilities::can_copy_between(&ios, &local));
    assert!(smb.can_copy_to);
}

#[test]
fn file_operation_type_has_all_13_variants_and_wire_names() {
    assert_eq!(FileOperationType::ALL.len(), 13);
    let names: Vec<&str> = FileOperationType::ALL
        .iter()
        .map(|t| t.wire_name())
        .collect();
    assert_eq!(
        names,
        vec![
            "copy",
            "move",
            "delete",
            "rename",
            "mkdir",
            "touch",
            "batch-rename",
            "recycle",
            "restore",
            "archive",
            "image-convert",
            "video-convert",
            "app-install"
        ]
    );
}

#[test]
fn serde_shapes_match_shared_types() {
    let value = serde_json::to_value(FileOperationType::BatchRename).unwrap();
    assert_eq!(value, serde_json::json!("batch-rename"));
    let value = serde_json::to_value(FileOperationType::AppInstall).unwrap();
    assert_eq!(value, serde_json::json!("app-install"));

    let caps = DeviceCapabilities::local();
    let json = serde_json::to_value(&caps).unwrap();
    assert_eq!(json["canRead"], serde_json::json!(true));
    assert_eq!(json["canGrepContent"], serde_json::json!(true));
    assert!(json.get("maxFileSize").is_some());

    let entry = FileEntry::file("report.pdf", "/tmp/report.pdf", 42, "2026-12-23T00:00:00Z");
    let json = serde_json::to_value(&entry).unwrap();
    assert_eq!(json["extension"], serde_json::json!("pdf"));
    assert_eq!(json["kind"], serde_json::json!("file"));
    assert_eq!(
        json["modifiedTime"],
        serde_json::json!("2026-12-23T00:00:00Z")
    );

    let dir =
        serde_json::to_value(FileEntry::dir("docs", "/tmp/docs", "2026-12-23T00:00:00Z")).unwrap();
    assert_eq!(dir["kind"], serde_json::json!("dir"));
    let device = Device::local("Mac", "/");
    let json = serde_json::to_value(&device).unwrap();
    assert_eq!(json["type"], serde_json::json!("local"));
    assert_eq!(json["status"], serde_json::json!("connected"));
}

#[test]
fn core_error_variants_and_codes() {
    let errors = [
        (CoreError::NotFound { path: "/x".into() }, "not_found"),
        (
            CoreError::PermissionDenied {
                detail: "denied".into(),
            },
            "permission_denied",
        ),
        (
            CoreError::AuthRequired {
                device_id: "nas".into(),
            },
            "auth_required",
        ),
        (
            CoreError::DeviceOffline {
                device_id: "nas".into(),
            },
            "device_offline",
        ),
        (
            CoreError::PairingRequired {
                device_id: "ios".into(),
            },
            "pairing_required",
        ),
        (
            CoreError::ReadOnlyPath {
                path: "/system".into(),
            },
            "read_only_path",
        ),
        (CoreError::FileTooLarge { max_bytes: 10 }, "file_too_large"),
        (
            CoreError::UnsupportedCapability {
                cap: "canStream".into(),
            },
            "unsupported_capability",
        ),
        (
            CoreError::ToolMissing {
                tool_name: "7zz".into(),
            },
            "tool_missing",
        ),
        (CoreError::Cancelled, "cancelled"),
        (
            CoreError::Io {
                detail: "eof".into(),
            },
            "io",
        ),
        (
            CoreError::Protocol {
                detail: "bad".into(),
            },
            "protocol",
        ),
    ];
    for (error, expected) in errors {
        assert_eq!(error.code(), expected);
        assert!(!error.to_string().is_empty());
    }
}

#[test]
fn task_snapshot_fraction_and_eta() {
    let task = FileTaskSnapshot {
        id: "t1".into(),
        op_type: FileOperationType::Copy,
        status: FileOperationStatus::Running,
        progress: FileOperationProgress {
            current_percent: None,
            current_file: "a.mkv".into(),
            current_file_index: 1,
            total_files: 4,
            bytes_transferred: 50,
            total_bytes: 200,
            speed: 25.0,
            item_results: vec![],
        },
        source_device_id: Some("local".into()),
        target_device_id: Some("nas".into()),
        target_path: Some("/media".into()),
        source_paths: vec!["/tmp/a.mkv".into()],
        created_at: 1_797_990_000,
        started_at: None,
        completed_at: None,
        error: None,
    };
    assert!((task.progress.fraction() - 0.25).abs() < f64::EPSILON);
    assert_eq!(task.eta_seconds(), Some(6.0));
}
