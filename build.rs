fn main() {
    println!("cargo:rerun-if-changed=assets/cmp.ico");
    // Иконка и сведения о файле для exe (только при сборке под Windows).
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("windows") {
        let mut res = winresource::WindowsResource::new();
        // mpv берёт иконку окна из ресурса IDI_ICON1 главного exe,
        // поэтому одна и та же иконка будет и у файла, и у окна, и в панели задач.
        res.set_icon_with_id("assets/cmp.ico", "IDI_ICON1");
        res.set("ProductName", "CMP");
        res.set("FileDescription", "CMP");
        res.set("OriginalFilename", "CMP.exe");
        res.set("InternalName", "CMP");
        res.set("CompanyName", "CMP");
        res.compile().expect("не удалось вшить иконку (нужен rc.exe или windres)");
    }
}
