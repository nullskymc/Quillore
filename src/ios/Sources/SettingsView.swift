import QuilloreCore
import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var model: LibraryModel

    @State private var pgURL = ""
    @State private var pgToken = ""
    @State private var pgTestResult = ""
    @State private var testingPG = false
    @State private var savingPG = false

    @State private var s3Endpoint = ""
    @State private var s3Region = "auto"
    @State private var s3Bucket = ""
    @State private var s3Prefix = ""
    @State private var s3AccessKey = ""
    @State private var s3SecretKey = ""
    @State private var savingS3 = false
    @State private var clearingCache = false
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
                                    Task {
                                        do {
                                            try await model.savePostgresConfig(endpoint: legacyURL, token: "", clearToken: false)
                                            pgURL = model.postgresSyncURL ?? ""
                                            message = "Adopted sync endpoint"
                                        } catch {
                                            message = error.localizedDescription
                                        }
                                    }
                                }
                                Spacer()
                                Button("Ignore", role: .cancel) {
                                    Task {
                                        await model.dismissLegacyPostgresSyncURL()
                                    }
                                }
                            }
                        }
                    }
                    TextField(PostgresSyncDefaults.defaultEndpoint, text: $pgURL)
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

                        Button(savingPG ? "Saving…" : "Save") {
                            Task {
                                savingPG = true
                                defer { savingPG = false }
                                do {
                                    try await model.savePostgresConfig(endpoint: pgURL, token: pgToken, clearToken: false)
                                    pgToken = ""
                                    message = "Saved PostgreSQL config"
                                } catch {
                                    message = error.localizedDescription
                                }
                            }
                        }
                        .disabled(savingPG)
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
                    Button(savingS3 ? "Saving…" : "Save S3 / R2 Settings") {
                        Task {
                            savingS3 = true
                            defer { savingS3 = false }
                            do {
                                try await model.saveS3Config(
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
                    .disabled(savingS3)
                }

                Section("Offline PDF Cache") {
                    HStack {
                        Text("Cached PDFs")
                        Spacer()
                        Text(ByteCountFormatter.string(fromByteCount: model.localCacheBytes, countStyle: .file))
                            .foregroundStyle(.secondary)
                    }
                    Button(clearingCache ? "Clearing…" : "Clear Cached PDFs", role: .destructive) {
                        Task {
                            clearingCache = true
                            defer { clearingCache = false }
                            do {
                                try await model.clearPDFCache()
                                message = "Cleared PDF cache"
                            } catch {
                                message = error.localizedDescription
                            }
                        }
                    }
                    .disabled(clearingCache)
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
            .task {
                pgURL = model.postgresSyncURL ?? ""
                let settings = await model.loadS3Settings()
                s3Endpoint = settings.endpoint
                s3Region = settings.region
                s3Bucket = settings.bucket
                s3Prefix = settings.prefix
                await model.refreshCacheBytes()
            }
        }
    }
}
