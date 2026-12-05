//! Shader sources parse and validate with naga (a typo fails `cargo test`, not the window at launch).

#![allow(clippy::panic, clippy::unwrap_used, clippy::expect_used)]

#[test]
fn tunnel_wgsl_validates() {
    let src = cv_render::tunnel_source();
    let module = match naga::front::wgsl::parse_str(&src) {
        Ok(m) => m,
        Err(e) => panic!("WGSL parse error:\n{}", e.emit_to_string(&src)),
    };
    let mut v = naga::valid::Validator::new(naga::valid::ValidationFlags::all(), naga::valid::Capabilities::all());
    if let Err(e) = v.validate(&module) {
        panic!("WGSL validation error:\n{}", e.emit_to_string(&src));
    }
    assert!(module.entry_points.iter().any(|e| e.name == "tunnel_fragment"));
    assert!(module.entry_points.iter().any(|e| e.name == "vis_fullscreen_vertex"));
}

#[test]
fn limiter_wgsl_validates() {
    let src = cv_render::limiter::LIMITER_WGSL;
    let module = match naga::front::wgsl::parse_str(src) {
        Ok(m) => m,
        Err(e) => panic!("WGSL parse error:\n{}", e.emit_to_string(src)),
    };
    let mut v = naga::valid::Validator::new(naga::valid::ValidationFlags::all(), naga::valid::Capabilities::all());
    if let Err(e) = v.validate(&module) {
        panic!("WGSL validation error:\n{}", e.emit_to_string(src));
    }
    for name in ["vis_flash_measure", "vis_limiter", "vis_flash_update", "vis_final_vertex", "vis_final_fragment"] {
        assert!(module.entry_points.iter().any(|e| e.name == name), "{name}");
    }
}
