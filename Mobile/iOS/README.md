# Quillore Mobile (iOS Read-Only Reader)

SwiftUI + PDFKit read-only mobile reader powered by `quillore-mobile-ffi` (Rust C-ABI).
- Syncs via read-only BlobStore pull (`quillore_mobile_sync_pull`)
- Downloads PDFs on demand into local cache (`quillore_mobile_fetch_pdf_blob`)
- Renders PDFs natively with iOS `PDFKit` and overlays normalized `[0,1]` highlights

Run `./build-xcframework.sh` on macOS with Xcode to build `QuilloreMobileFFI.xcframework`.
