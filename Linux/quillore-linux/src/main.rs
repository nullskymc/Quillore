mod uds_bridge;

use anyhow::Result;
use clap::Parser;
use serde_json::json;
use std::path::PathBuf;
use uds_bridge::AppServerBridge;

#[derive(Parser, Debug)]
#[command(name = "quillore-linux", version, about = "Quillore Linux desktop shell")]
struct Args {
    #[arg(long, env = "QUILLORE_VAULT", default_value = ".")]
    vault: PathBuf,
    #[arg(long, env = "QUILLORE_BIN", default_value = "../../Rust/target/debug/quillore")]
    quillore_bin: PathBuf,
    #[arg(long, env = "QUILLORE_WEBAPP_DIST", default_value = "../../WebApp/dist")]
    webapp_dist: PathBuf,
}

fn main() -> Result<()> {
    let args = Args::parse();
    let mut bridge = AppServerBridge::spawn(&args.quillore_bin, &args.vault)?;
    let status = bridge.call("library.status", json!({}))?;

    #[cfg(feature = "desktop-webview")]
    {
        use tao::event::{Event, WindowEvent};
        use tao::event_loop::{ControlFlow, EventLoop};
        use tao::window::WindowBuilder;
        use wry::WebViewBuilder;

        let event_loop = EventLoop::new();
        let window = WindowBuilder::new()
            .with_title("Quillore")
            .build(&event_loop)?;
        let index_url = format!("file://{}/index.html", args.webapp_dist.canonicalize()?.display());
        let _webview = WebViewBuilder::new()
            .with_initialization_script(
                "document.documentElement.dataset.platform='linux';document.documentElement.dataset.nativeVibrancy='false';",
            )
            .with_url(&index_url)
            .build(&window)?;

        event_loop.run(move |event, _, control_flow| {
            *control_flow = ControlFlow::Wait;
            if let Event::WindowEvent { event: WindowEvent::CloseRequested, .. } = event {
                *control_flow = ControlFlow::Exit;
            }
        });
    }

    #[cfg(not(feature = "desktop-webview"))]
    {
        let _ = &args.webapp_dist;
        println!("{}", serde_json::to_string_pretty(&status)?);
    }

    Ok(())
}
