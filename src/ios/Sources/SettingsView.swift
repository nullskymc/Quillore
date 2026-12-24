import QuilloreCore
import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var model: LibraryModel

    @State private var pgURL = ""
    @State private var pgToken = ""
    @State private var pgTestResult = ""
    @State private var testingPG = false

    @State private var s3Endpoint = ""
    @State private var s3Region = "auto"
    @State private var s3Bucket = ""
    @State private var s3Prefix = ""
    @State private var s3AccessKey = ""
    @State private var s3SecretKey = ""
    @State private var message = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("PostgreSQL Metadata Sync") {
                    if let legacyURL = model.pendingLegacyPostgresSyncURL {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("This vault contains a legacy sync endpoint (\(legacyURL)). For your security, vault-embedded endpoints are not trusted automatically.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            HStack {
                                Button("Adopt Endpoint") {
                                    do {
                                        try model.savePostgresConfig(endpoint: legacyURL, token: "", clearToken: false)
                                        pgURL = model.postgresSyncURL ?? ""
                                        message = "Adopted sync endpoint"
                                    } catch {
                                        message = error.localizedDescription
                                    }
                                }
                                Spacer()
                                Button("Ignore", role: .cancel) {
                                    model.dismissLegacyPostgresSyncURL()
                                }
                            }
                        }
                    }
                    TextField("https://quillore-sync.nullskymc.site", text: $pgURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField(
                        model.postgresTokenConfigured ? "JWT saved (leave blank to keep)" : "Bearer JWT Token",
                        text: $pgToken
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                    HStack {
                        Button(testingPG ? "Testing…" : "Test Connection") {
                            Task {
                                testingPG = true
                                defer { testingPG = false }
                                do {
                                    let status = try await model.testPostgresConnection(endpoint: pgURL, token: pgToken)
                                    pgTestResult = "OK · v\(status.schemaVersion) · seq \(status.latestSeq)"
                                } catch {
                                    pgTestResult = error.localizedDescription
                                }
                            }
                        }
                        .disabled(testingPG || pgURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        Spacer()

                        Button("Save") {
                            do {
                                try model.savePostgresConfig(endpoint: pgURL, token: pgToken, clearToken: false)
                                pgToken = ""
                                message = "Saved PostgreSQL config"
                            } catch {
                                message = error.localizedDescription
                            }
                        }
                    }

                    if !pgTestResult.isEmpty {
                        Text(pgTestResult).font(.caption).foregroundStyle(.secondary)
                    }
                    Text("Local cursor seq: \(model.lastSeq)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("S3 / Cloudflare R2 (PDF Blobs)") {
                    TextField("Endpoint URL", text: $s3Endpoint)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Region (e.g. auto)", text: $s3Region)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Bucket", text: $s3Bucket)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Key Prefix (optional)", text: $s3Prefix)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Access Key ID", text: $s3AccessKey)
                    SecureField("Secret Access Key", text: $s3SecretKey)
                    Button("Save S3 / R2 Settings") {
                        do {
                            try model.saveS3Config(
                                endpoint: s3Endpoint,
                                region: s3Region,
                                bucket: s3Bucket,
                                prefix: s3Prefix,
                                accessKey: s3AccessKey,
                                secretKey: s3SecretKey
                            )
                            s3AccessKey = ""
                            s3SecretKey = ""
                            message = "Saved S3/R2 config"
                        } catch {
                            message = error.localizedDescription
                        }
                    }
                }

                Section("Offline PDF Cache") {
                    HStack {
                        Text("Cached PDFs")
                        Spacer()
                        Text(ByteCountFormatter.string(fromByteCount: model.localCacheBytes, countStyle: .file))
                            .foregroundStyle(.secondary)
                    }
                    Button("Clear Cached PDFs", role: .destructive) {
                        do {
                            try model.clearPDFCache()
                            message = "Cleared PDF cache"
                        } catch {
                            message = error.localizedDescription
                        }
                    }
                }

                if !message.isEmpty {
                    Section {
                        Text(message).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                pgURL = model.postgresSyncURL ?? ""
                let svc = S3BlobStore.keychainService
                s3Endpoint = (try? model.keychain.copyPassword(service: svc, account: "endpoint")) ?? ""
                s3Region = (try? model.keychain.copyPassword(service: svc, account: "region")) ?? "auto"
                s3Bucket = (try? model.keychain.copyPassword(service: svc, account: "bucket")) ?? ""
                s3Prefix = (try? model.keychain.copyPassword(service: svc, account: "keyPrefix")) ?? ""
            }
        }
    }
}
