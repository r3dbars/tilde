import SwiftUI

struct CloudPauseThinkerToggleRow: View {
    @ObservedObject var model: TildeSettingsViewModel
    @State private var confirmEnableCloudPause = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle("Cloud Pause Thinker", isOn: Binding(
                get: { model.cloudPauseThinkerEnabled },
                set: { enabled in
                    if enabled {
                        confirmEnableCloudPause = true
                    } else {
                        model.setCloudPauseThinkerEnabled(false)
                    }
                }
            ))

            if model.cloudPauseThinkerEnabled {
                Picker("Cloud model", selection: Binding(
                    get: { model.cloudPauseBackend },
                    set: { model.setCloudPauseBackend($0) }
                )) {
                    ForEach(CloudPauseBackendChoice.allCases) { choice in
                        Text(choice.displayName).tag(choice)
                    }
                }

                Toggle("Sounds for @@", isOn: Binding(
                    get: { model.instructedReplySoundsEnabled },
                    set: { model.setInstructedReplySoundsEnabled($0) }
                ))

                Toggle("Talk to @@", isOn: Binding(
                    get: { model.instructedReplyVoiceEnabled },
                    set: { model.setInstructedReplyVoiceEnabled($0) }
                ))
                Text(model.instructedReplyVoiceStatus ?? model.instructedReplyVoiceExplanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(model.cloudPauseThinkerExplanation)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .confirmationDialog(
            "Turn on Cloud Pause Thinker?",
            isPresented: $confirmEnableCloudPause
        ) {
            Button("Turn On") { model.setCloudPauseThinkerEnabled(true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("When on, Tilde uses your selected local Antigravity (Google Gemini 4 Hydrogen / Neon) or Codex (OpenAI) subscription with local Transcripted embeddings on empty actionable replies, 500 ms silent pauses, and background reply preparation when an unanswered incoming message is on screen. Secrets are scrubbed locally, Personal History is never sent off-device, and Secure Input and ignored apps are always honored.")
        }
    }
}

struct PrivacyAndDataView: View {
    @ObservedObject var model: TildeSettingsViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var showIgnoredApps = false
    @State private var showLocalData = false

    var body: some View {
        Form {
            Section("Privacy & Data") {
                Text(model.privacySummaryText)
                    .fixedSize(horizontal: false, vertical: true)

                // The Screen Memory covenant's mandatory master toggle. It
                // is bound exactly like the suggestions and personalization
                // toggles, and its caption states the real consequence
                // rather than a softer one.
                VStack(alignment: .leading, spacing: 5) {
                    Toggle("Screen Memory", isOn: Binding(
                        get: { model.screenMemoryEnabled },
                        set: { model.setScreenMemoryEnabled($0) }
                    ))

                    Text(model.screenMemoryExplanation)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                LabeledContent(
                    "Cloud Pause Thinker",
                    value: model.cloudPauseThinkerEnabled
                        ? "On (\(model.cloudPauseBackend.displayName))"
                        : "Off (100% local)"
                )

                LabeledContent("Exact Screen Text", value: model.exactScreenTextGranted ? "On" : "Off")
                if !model.exactScreenTextGranted {
                    Button("Enable Exact Screen Text…") { model.enableExactScreenText() }
                    Text("With Accessibility access Tilde reads the window's text exactly instead of recognizing it from pixels. Reading only; Tilde never types through Accessibility.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Button("Apps Tilde Ignores…") { showIgnoredApps = true }
                Button("Manage Local Data…") { showLocalData = true }
            }

            Section {
                HStack {
                    Spacer()
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 440)
        .sheet(isPresented: $showIgnoredApps) {
            IgnoredAppsView(model: model)
        }
        .sheet(isPresented: $showLocalData) {
            LocalDataView(model: model)
        }
    }
}

struct IgnoredAppsView: View {
    @ObservedObject var model: TildeSettingsViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Apps Tilde Ignores")
                .font(.title2.weight(.semibold))
            Text("Tilde never reads or suggests inside these apps.")
                .foregroundStyle(.secondary)

            if model.excludedApplications.isEmpty {
                ContentUnavailableView(
                    "No Ignored Apps",
                    systemImage: "checkmark.shield",
                    description: Text("Sensitive apps such as password managers are always ignored.")
                )
                .frame(maxHeight: .infinity)
            } else {
                List(model.excludedApplications) { application in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(application.name)
                            Text(application.bundleIdentifier)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            model.removeExcludedApplication(application)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.plain)
                        .help("Stop ignoring this app")
                    }
                }
            }

            HStack {
                Button("Add App…") { model.chooseApplicationToExclude() }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 460, height: 400)
    }
}

struct LocalDataView: View {
    @ObservedObject var model: TildeSettingsViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirmDeleteLearning = false
    @State private var confirmDeleteOCREvaluation = false

    var body: some View {
        Form {
            Section("Personalization Data") {
                LabeledContent("Stored on this Mac", value: model.learningDataSize)
                Button("Delete Personalization Data…", role: .destructive) {
                    confirmDeleteLearning = true
                }
                .disabled(model.isDeletingLearningData || model.learningDataSize == "No learning data")
            }

            if model.hasLocalOCREvaluationSamples {
                Section("Developer Evaluation Data") {
                    LabeledContent("Stored on this Mac", value: model.localOCREvaluationData)
                    Button("Reveal in Finder") { model.revealLocalOCREvaluationData() }
                    Button("Delete Evaluation Data…", role: .destructive) {
                        confirmDeleteOCREvaluation = true
                    }
                    .disabled(model.isDeletingOCREvaluationData)
                }
            }

            Section {
                HStack {
                    Spacer()
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: model.hasLocalOCREvaluationSamples ? 360 : 260)
        .confirmationDialog(
            "Delete all personalization data?",
            isPresented: $confirmDeleteLearning
        ) {
            Button("Delete", role: .destructive) { model.deleteLearningData() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes your encrypted writing history, the local word diary, and learning signals. Tilde and its model are preserved.")
        }
        .confirmationDialog(
            "Delete all evaluation data?",
            isPresented: $confirmDeleteOCREvaluation
        ) {
            Button("Delete", role: .destructive) { model.deleteLocalOCREvaluationData() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently removes locally stored raw OCR evaluation samples.")
        }
    }
}

struct TroubleshootingView: View {
    @ObservedObject var model: TildeSettingsViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirmDeleteModel = false

    var body: some View {
        Form {
            Section("Status") {
                LabeledContent("Tilde", value: model.simpleStatusText)
                LabeledContent("Screen Access", value: model.screenAccessNeedsAttention ? "Needs attention" : "Ready")
                if model.screenAccessNeedsAttention {
                    Button("Fix Screen Access") { model.enableScreenAccess() }
                }
            }

            Section("Model") {
                LabeledContent(model.modelDescription, value: model.modelStatusText)
                if let progress = model.modelProgress {
                    ProgressView(value: progress.fraction)
                    Text(progress.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button("Redownload Model…", role: .destructive) {
                    confirmDeleteModel = true
                }
                .disabled(!model.canDeleteModel || model.isDeletingModel)
            }

            Section("Help") {
                // Both accept keys, in the one place a puzzled user looks.
                // The tilde key has always accepted the whole suggestion and
                // has never been written down anywhere they would find it.
                LabeledContent(
                    TildeAcceptKeys.wordLabel,
                    value: TildeAcceptKeys.wordShortcut
                )
                LabeledContent(
                    TildeAcceptKeys.wholeSuggestionLabel,
                    value: TildeAcceptKeys.wholeSuggestionShortcut
                )
                Text("\(TildeAcceptKeys.wholeSuggestionKeyDescription) is Tilde's own key.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Run Setup Again…") { model.runSetupAgain() }
                Button("Export Diagnostics…") { model.exportDiagnostics() }
                LabeledContent("Version", value: model.versionText)
            }

            Section {
                HStack {
                    Spacer()
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 580)
        .confirmationDialog(
            "Redownload the local model?",
            isPresented: $confirmDeleteModel
        ) {
            Button("Redownload", role: .destructive) { model.deleteModel() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Tilde will remove the current model and open setup to download it again. Your writing and personalization data stay on this Mac.")
        }
    }
}
