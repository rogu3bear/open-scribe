use std::path::{Path, PathBuf};

const USAGE: &str = "usage: render-web-ssr <output-path> [/route-path] | <directory> --all";

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut arguments = std::env::args_os().skip(1);
    let output = arguments.next().map(PathBuf::from).ok_or(USAGE)?;
    let route = arguments
        .next()
        .map(|value| value.into_string().map_err(|_| "route must be UTF-8"))
        .transpose()?
        .unwrap_or_else(|| "/".to_owned());
    if arguments.next().is_some() {
        return Err(USAGE.into());
    }
    if route == "--all" {
        for route in open_scribe_web::snapshot_paths() {
            let stem = route.strip_prefix('/').ok_or("route must start at root")?;
            let name = if stem.is_empty() { "index" } else { stem };
            write_snapshot(&output.join(format!("{name}.html")), &route)?;
        }
        return Ok(());
    }
    if !route.starts_with('/') || route.starts_with("//") {
        return Err(USAGE.into());
    }

    write_snapshot(&output, &route)
}

fn write_snapshot(output: &Path, route: &str) -> Result<(), Box<dyn std::error::Error>> {
    if let Some(parent) = output.parent() {
        std::fs::create_dir_all(parent)?;
    }

    std::fs::write(output, open_scribe_web::render_ssr_snapshot_at(route))?;
    println!("SSR_HTML_WRITTEN={} route={route}", output.display());
    Ok(())
}
