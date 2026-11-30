import SwiftUI
import UIKit
import AVFAudio
import LegatoClaude
import LegatoAgent
import LegatoAppServices
import LegatoKeyboardCore

/// Settings: a list of short pages, as on the Mac. Each page is a few settings with a one-line caption each; the words both apps
/// show come from `SettingsCopy`.
struct SettingsView: View {
    let controller: AppController
    @AppStorage("voiceIsolation.enabled") private var onlyMyVoice = false
    @State private var enrollment = VoiceEnrollmentController.shared

    var body: some View {
        Form {
            Section {
                Label("Your voice, your words.", systemImage: "waveform.circle.fill")
                    .font(.headline).foregroundStyle(.indigo).padding(.vertical, 4)
            }
            Section {
                NavigationLink { DictationSettingsPage() } label: {
                    page(SettingsCopy.Page.dictation, "text.badge.checkmark", SettingsCopy.Page.dictationSubtitle)
                }.accessibilityIdentifier("settings.page.dictation")
                NavigationLink {
                    BackgroundVoicesView(enrollment: enrollment, microphone: voiceSetupMicrophone)
                } label: {
                    page(SettingsCopy.Page.voice, "person.wave.2",
                         "\(SettingsCopy.backgroundVoices): \(onlyMyVoice ? "On" : enrollment.hasProfile ? "Off" : "Not set up")")
                }.accessibilityIdentifier("settings.backgroundVoicesLink")
                NavigationLink { KeyboardSettingsPage() } label: {
                    page("Keyboard", "keyboard", "Practice, the dictation key and feedback.")
                }.accessibilityIdentifier("settings.page.keyboard")
                NavigationLink { MicrophoneSettingsPage(controller: controller) } label: {
                    page("Microphone", "mic", "Access, background use and inputs.")
                }.accessibilityIdentifier("settings.page.microphone")
                NavigationLink { KeysSettingsPage() } label: {
                    page(SettingsCopy.Page.keys, "key.horizontal", SettingsCopy.Page.keysSubtitle)
                }.accessibilityIdentifier("settings.page.keys")
                NavigationLink { ActionButtonSettingsPage() } label: {
                    page("Action Button", "button.horizontal.top.press", "What the Action Button and Control start.")
                }.accessibilityIdentifier("settings.page.actionButton")
            }
        }
        .navigationTitle("Settings")
        .onAppear { enrollment.refresh() }
    }

    private func page(_ title: String, _ symbol: String, _ subtitle: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        } icon: { Image(systemName: symbol).foregroundStyle(.indigo) }
    }

    /// A take or a meeting keeps the microphone; a microphone only held ready (the Live Activity's keep-ready lease)
    /// is lent to the voice recording and held again afterwards.
    private var voiceSetupMicrophone: VoiceSetupMicrophone {
        let controller = controller
        return VoiceSetupMicrophone(
            busy: { controller.meetings.isActive || controller.microphone.isListening },
            releaseHeld: {
                let mic = controller.microphone
                guard !controller.meetings.isActive, !mic.isListening,
                      mic.isArmed || mic.holdsWarmInput || mic.status == "starting" else { return false }
                await controller.releaseMicrophone()
                return true
            },
            restoreHeld: { await controller.readyMicrophone() })
    }
}

/// Settings → Dictation: how the words are sent and cleaned (`DictationSendSetting`, `CleanupSettings`).
private struct DictationSettingsPage: View {
    // `CleanupSettings` reads the personal prompt from the app's standard defaults (the app cleans) and the model from the App Group.
    @AppStorage(ComposerWritingSettings.promptKey) private var personalPrompt = ""
    @AppStorage(DictationSendSetting.liveSendKey, store: AppGroup.defaults) private var liveSend = DictationSendSetting.defaultLiveSend.rawValue
    @AppStorage(DictationSendSetting.pauseSendsKey, store: AppGroup.defaults) private var pauseSends = DictationSendSetting.defaultPauseSends
    @AppStorage(DictationSendSetting.cleanupModelKey, store: AppGroup.defaults) private var cleanupModel = DictationSendSetting.defaultCleanupModel.settingValue
    #if DEBUG && canImport(llama)
    @AppStorage(LocalPilotSetting.quantKey, store: AppGroup.defaults) private var localQuant = LocalCleanupQuant.default.rawValue
    #endif
    private var send: DictationSendSetting.LiveSend { DictationSendSetting.LiveSend(rawValue: liveSend) ?? DictationSendSetting.defaultLiveSend }

    var body: some View {
        Form {
            Section {
                Picker(SettingsCopy.sendToField, selection: $liveSend) {
                    Text(SettingsCopy.whenITap).tag(DictationSendSetting.LiveSend.manual.rawValue)
                    Text(SettingsCopy.cleanAsISpeak).tag(DictationSendSetting.LiveSend.sentence.rawValue)
                }.accessibilityIdentifier("settings.liveSend")
            } footer: { Text(SettingsCopy.sendToFieldCaption(send)) }
            Section {
                Toggle(SettingsCopy.stopSends, isOn: $pauseSends)
                    .accessibilityIdentifier("settings.pauseSends")
            } footer: { Text(SettingsCopy.stopSendsCaption) }
            Section {
                Picker(SettingsCopy.cleanupModel, selection: $cleanupModel) {
                    ForEach(ModelChoice.cleanupChoices, id: \.settingValue) { Text($0.displayName).tag($0.settingValue) }
                    #if DEBUG && canImport(llama)
                    Text(SettingsCopy.localPilot).tag(LocalPilotSetting.engineValue)
                    #endif
                }.accessibilityIdentifier("settings.dictationCleanupModel")
                #if DEBUG && canImport(llama)
                if cleanupModel == LocalPilotSetting.engineValue {
                    Picker(SettingsCopy.localModel, selection: $localQuant) {
                        ForEach(LocalCleanupQuant.allCases.filter { LocalCleanupFiles.exists(LocalCleanupFiles.gguf($0)) }, id: \.rawValue) {
                            Text($0.label).tag($0.rawValue)
                        }
                    }.accessibilityIdentifier("settings.localCleanupQuant")
                }
                #endif
            } footer: { Text(SettingsCopy.cleanupModelCaption(cleansAsYouSpeak: send == .sentence)) }
            Section {
                NavigationLink {
                    PersonalInstructionsView(text: $personalPrompt)
                } label: {
                    LabeledContent(SettingsCopy.personalInstructions, value: personalPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Optional" : "Added")
                }.accessibilityIdentifier("settings.personalInstructionsLink")
            } footer: { Text(SettingsCopy.personalInstructionsCaption) }
        }
        .navigationTitle(SettingsCopy.Page.dictation).navigationBarTitleDisplayMode(.inline)
        #if DEBUG && canImport(llama)
        .onChange(of: cleanupModel) { LocalPilot.shared.settingsChanged() }
        .onChange(of: localQuant) { LocalPilot.shared.settingsChanged() }
        #endif
    }
}

/// Settings → Keyboard: practice, the dictation key's side, haptics and key sounds, and the way to set the keyboard up.
private struct KeyboardSettingsPage: View {
    @AppStorage(DictationKeySide.preferenceKey, store: AppGroup.defaults) private var dictationKeySide = DictationKeySide.standard
    @State private var haptics = Settings.keyboardHaptics
    @State private var clicks = Settings.keyboardClicks

    var body: some View {
        Form {
            Section {
                NavigationLink("Practice keyboard") { KeyboardPracticeView() }
            } footer: { Text("Try the keys and the dictation key here.") }
            Section {
                Picker("Dictation key", selection: $dictationKeySide) {
                    Text("Left").tag(DictationKeySide.left)
                    Text("Right").tag(DictationKeySide.right)
                }
                .accessibilityIdentifier("settings.dictationKeySide")
                Toggle("Haptic feedback", isOn: $haptics)
                Toggle("Key sounds", isOn: $clicks)
            } footer: { Text("These need Full Access.") }
            Section {
                Button { openSystemSettings() } label: { Label("Set up keyboard", systemImage: "keyboard") }
            } footer: { Text("In iOS Settings, enable Legato under Keyboards and allow Full Access.") }
        }
        .navigationTitle("Keyboard").navigationBarTitleDisplayMode(.inline)
        .onChange(of: haptics) { _, value in Settings.keyboardHaptics = value }
        .onChange(of: clicks) { _, value in Settings.keyboardClicks = value }
    }
}

/// Settings → Microphone: access, keeping a session in the background, combined inputs and releasing a held microphone.
private struct MicrophoneSettingsPage: View {
    let controller: AppController
    @State private var keepMicrophoneActive = ComposerMicrophonePreference.keepActive()
    @State private var combineMicrophoneInputs = ComposerMicrophonePreference.combineInputs()
    @State private var microphoneAllowed = AVAudioApplication.shared.recordPermission == .granted

    var body: some View {
        Form {
            Section {
                HStack {
                    Label("Microphone", systemImage: "mic")
                    Spacer()
                    Text(microphoneAllowed ? "Allowed" : "Needs access").foregroundStyle(.secondary)
                }
                Button(microphoneAllowed ? "Open iOS settings" : "Allow microphone access") {
                    if AVAudioApplication.shared.recordPermission == .undetermined {
                        AVAudioApplication.requestRecordPermission { allowed in Task { @MainActor in microphoneAllowed = allowed } }
                    } else { openSystemSettings() }
                }
            } footer: { Text("Needed to dictate.") }
            Section {
                Toggle("Keep microphone active in background", isOn: $keepMicrophoneActive)
                    .accessibilityIdentifier("settings.keepMicrophoneActive")
            } footer: { Text("A microphone you started stays available in the keyboard and other apps.") }
            Section {
                Toggle("Combine phone and headset microphones", isOn: $combineMicrophoneInputs)
                    .accessibilityIdentifier("settings.combineMicrophoneInputs")
            } footer: { Text("Other apps’ music may pause while both are held. Applies the next time the microphone starts.") }
            if controller.microphone.isArmed {
                Section {
                    Button("Release microphone") { Task { await controller.releaseMicrophone() } }
                        .accessibilityIdentifier("settings.releaseMicrophone")
                } footer: { Text("Ends the microphone Legato is holding.") }
            }
        }
        .navigationTitle("Microphone").navigationBarTitleDisplayMode(.inline)
        .onChange(of: keepMicrophoneActive) { _, value in
            ComposerMicrophonePreference.setKeepActive(value)
            Task { await controller.microphone.setKeepMicrophoneActive(value) }
        }
        .onChange(of: combineMicrophoneInputs) { _, value in ComposerMicrophonePreference.setCombineInputs(value) }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            microphoneAllowed = AVAudioApplication.shared.recordPermission == .granted
        }
    }
}

/// Settings → API Keys: Claude and Soniox, kept in the Keychain.
private struct KeysSettingsPage: View {
    var body: some View {
        Form {
            Section {
                ProviderKeyRow(name: SettingsCopy.claude, detail: SettingsCopy.claudeCaption, service: "de.gruenwald.legato.claude")
                ProviderKeyRow(name: SettingsCopy.soniox, detail: SettingsCopy.sonioxCaption, service: SonioxKey.service)
            } footer: { Text(SettingsCopy.keysStored) }
        }
        .navigationTitle(SettingsCopy.Page.keys).navigationBarTitleDisplayMode(.inline)
    }
}

/// Settings → Action Button: what the Action Button and the Control Center control start.
private struct ActionButtonSettingsPage: View {
    @AppStorage(ShortcutActionSetting.key, store: AppGroup.defaults) private var shortcutAction = ShortcutActionSetting.Action.meeting.rawValue

    var body: some View {
        Form {
            Section {
                Picker("Action Button and Control", selection: $shortcutAction) {
                    Text("Meeting").tag(ShortcutActionSetting.Action.meeting.rawValue)
                    Text("Dictation").tag(ShortcutActionSetting.Action.dictation.rawValue)
                }.accessibilityIdentifier("settings.shortcutAction")
            } footer: { Text("Meeting starts or stops a recording; Dictation starts a take or readies the microphone.") }
            Section {
                Button { openSystemSettings() } label: { Label("Open iOS Settings", systemImage: "gear") }
            } footer: { Text("In iOS Settings, choose Action Button → Shortcut → Legato’s Toggle recording.") }
        }
        .navigationTitle("Action Button").navigationBarTitleDisplayMode(.inline)
    }
}

@MainActor private func openSystemSettings() {
    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
}

/// Settings → Voice: Background voices, the option, the guided voice setup, recorded settings and kept test recordings.
private struct BackgroundVoicesView: View {
    @Environment(\.scenePhase) private var scenePhase
    let enrollment: VoiceEnrollmentController
    let microphone: VoiceSetupMicrophone
    @AppStorage("voiceIsolation.enabled") private var onlyMyVoice = false
    @State private var addingSetting = false
    @State private var newSettingName = ""
    @State private var confirmingDelete = false
    @State private var confirmingDeleteRecordings = false

    var body: some View {
        @Bindable var enrollment = enrollment
        Form {
            Section {
                Toggle(VoiceSetupCopy.toggle, isOn: enrollment.optionBinding($onlyMyVoice))
                    .disabled(enrollment.isBusy)
                    .accessibilityIdentifier("settings.onlyMyVoice")
                if let status = VoiceSetupCopy.status(hasProfile: enrollment.hasProfile, needsUpdate: enrollment.needsUpdate) {
                    Text(status).font(.callout).foregroundStyle(.secondary)
                }
                if !enrollment.hasProfile {
                    Button(VoiceSetupCopy.setupButton) { enrollment.startFirstSetup(access: microphone) }
                        .disabled(enrollment.isBusy).accessibilityIdentifier("settings.setUpVoice")
                }
                if enrollment.needsUpdate {
                    Text(VoiceSetupCopy.modelUpdated).font(.callout).accessibilityIdentifier("settings.voiceModelUpdated")
                    Button(VoiceSetupCopy.updateVoice) { enrollment.updateVoice() }
                        .disabled(enrollment.isBusy).accessibilityIdentifier("settings.updateVoice")
                }
                notice(.voice)
            } footer: { Text(VoiceSetupCopy.about(hasProfile: enrollment.hasProfile)) }
            if enrollment.hasProfile {
                Section {
                    ForEach(enrollment.situations) { row in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.name)
                                Text(row.detail).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(VoiceSetupCopy.recordButton(row)) { enrollment.record(situationID: row.id, access: microphone) }
                                .buttonStyle(.borderless).disabled(enrollment.isBusy)
                                .accessibilityIdentifier("settings.recordSetting.\(row.id)")
                        }
                        .deleteDisabled(!row.isCustom)
                    }
                    .onDelete { offsets in
                        for index in offsets where enrollment.situations[index].isCustom { enrollment.deleteSituation(id: enrollment.situations[index].id) }
                    }
                    Button(VoiceSetupCopy.addSetting) { newSettingName = ""; enrollment.clearNotice(); addingSetting = true }
                        .disabled(enrollment.isBusy).accessibilityIdentifier("settings.addSetting")
                    notice(.settings)
                } header: { Text(VoiceSetupCopy.settingsHeader) } footer: { Text(VoiceSetupCopy.settingsAbout) }
            }
            Section {
                Toggle(VoiceSetupCopy.keepRecordings, isOn: $enrollment.keepRecordings)
                    .accessibilityIdentifier("settings.keepVoiceRecordings")
                if !enrollment.keepRecordings && !enrollment.recordings.isEmpty {
                    Text(VoiceSetupCopy.recordingsStay).font(.callout)
                        .accessibilityIdentifier("settings.voiceRecordingsStay")
                }
                if !enrollment.recordings.isEmpty {
                    NavigationLink {
                        VoiceRecordingsView(enrollment: enrollment)
                    } label: {
                        LabeledContent("Recordings", value: "\(enrollment.recordings.count)")
                    }.accessibilityIdentifier("settings.voiceRecordingsLink")
                    Button(VoiceSetupCopy.deleteRecordings, role: .destructive) { enrollment.clearNotice(); confirmingDeleteRecordings = true }
                        .disabled(enrollment.isBusy).accessibilityIdentifier("settings.deleteVoiceRecordings")
                }
                notice(.recordings)
            } footer: { Text(VoiceSetupCopy.recordingsAbout) }
            if enrollment.hasProfile || !enrollment.recordings.isEmpty {
                Section {
                    Button(VoiceSetupCopy.deleteVoice, role: .destructive) { enrollment.clearNotice(); confirmingDelete = true }
                        .disabled(enrollment.isBusy).accessibilityIdentifier("settings.deleteVoice")
                } footer: { Text(VoiceSetupCopy.deleteVoiceAbout) }
            }
        }
        .navigationTitle(SettingsCopy.Page.voice).navigationBarTitleDisplayMode(.inline)
        .onAppear { enrollment.refresh() }
        .onDisappear { enrollment.cancel() }
        .onChange(of: scenePhase) { _, phase in if phase == .background { enrollment.cancel() } }
        .sheet(isPresented: Binding(get: { enrollment.isGuidePresented }, set: { if !$0 { enrollment.closeGuide() } })) {
            VoiceRecordingGuideView(controller: enrollment).interactiveDismissDisabled()
        }
        .alert(VoiceSetupCopy.addSettingTitle, isPresented: $addingSetting) {
            TextField(VoiceSetupCopy.addSettingPlaceholder, text: $newSettingName)
            Button("Add") { enrollment.addSituation(named: newSettingName) }
                .disabled(!VoiceSetupCopy.isValidSettingName(newSettingName))
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(VoiceSetupCopy.deleteRecordings, isPresented: $confirmingDeleteRecordings, titleVisibility: .visible) {
            Button(VoiceSetupCopy.deleteRecordings, role: .destructive) { enrollment.deleteRecordings() }
        } message: { Text(VoiceSetupCopy.deleteRecordingsAbout) }
        .confirmationDialog(VoiceSetupCopy.deleteVoice, isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button(VoiceSetupCopy.deleteVoice, role: .destructive) { enrollment.deleteProfile(); onlyMyVoice = false }
        } message: { Text(VoiceSetupCopy.deleteVoiceAbout) }
    }

    @ViewBuilder private func notice(_ place: VoiceNotice.Place) -> some View {
        if let text = enrollment.notice(for: place) {
            Text(text).font(.callout).accessibilityIdentifier("settings.voiceNotice")
        }
    }
}

/// Kept voice recordings, each exportable on its own or all together (AirDrop to a Mac for the replay tool).
private struct VoiceRecordingsView: View {
    let enrollment: VoiceEnrollmentController
    var body: some View {
        List {
            Section {
                let all = enrollment.exportAll()
                ShareLink(item: all, preview: all.preview) {
                    Label(VoiceSetupCopy.exportAll, systemImage: "square.and.arrow.up")
                }.accessibilityIdentifier("settings.exportVoiceRecordings")
            }
            Section {
                ForEach(enrollment.recordings) { entry in
                    let export = enrollment.export(entry)
                    ShareLink(item: export, preview: export.preview) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(VoiceSetupCopy.recordingTitle(entry)).foregroundStyle(.primary)
                            Text(VoiceSetupCopy.recordingDetail(entry)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } footer: { Text("Tap a recording to share it with its sentences.") }
        }
        .navigationTitle("Recordings").navigationBarTitleDisplayMode(.inline)
    }
}

private struct PersonalInstructionsView: View {
    @Binding var text: String
    @FocusState private var focused: Bool
    var body: some View {
        Form {
            Section {
                TextField(SettingsCopy.personalInstructionsPlaceholder, text: $text, axis: .vertical)
                    .lineLimit(8...20).focused($focused)
                    .accessibilityIdentifier("settings.personalInstructions")
            } footer: { Text(SettingsCopy.personalInstructionsCaption) }
        }
        .navigationTitle(SettingsCopy.personalInstructions).navigationBarTitleDisplayMode(.inline)
        // In the navigation bar, not a keyboard toolbar: that one sat over the tab bar.
        .toolbar { if focused { ToolbarItem(placement: .confirmationAction) { Button("Done") { focused = false } } } }
        .scrollDismissesKeyboard(.interactively)
    }
}

private struct ProviderKeyRow: View {
    let name: String
    let detail: String
    let service: String
    @State private var configured = false
    var body: some View {
        NavigationLink {
            ProviderKeyEditor(name: name, service: service, configured: $configured)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Label(configured ? "Key saved" : "Add key", systemImage: configured ? "checkmark.shield.fill" : "plus.circle")
                    .font(.subheadline).foregroundStyle(configured ? Color.secondary : .indigo)
            }
        }
        .task { configured = ((try? KeychainKeyStore(service: service).apiKey()) ?? "").isEmpty == false }
    }
}

private struct ProviderKeyEditor: View {
    let name: String
    let service: String
    @Binding var configured: Bool
    @State private var replacement = ""
    @State private var message: String?
    @FocusState private var focused: Bool
    private var trimmedKey: String { replacement.trimmingCharacters(in: .whitespacesAndNewlines) }
    var body: some View {
        Form {
            Section {
                Label(configured ? "A key is saved on this device" : "No key saved yet", systemImage: configured ? "checkmark.shield.fill" : "key")
                    .foregroundStyle(configured ? Color.secondary : .indigo)
                SecureField(configured ? "Paste replacement key" : "Paste API key", text: $replacement)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().focused($focused)
                    .accessibilityIdentifier("settings.\(name.lowercased())Key")
                Button(configured ? "Replace \(name) key" : "Save \(name) key") {
                    guard !trimmedKey.isEmpty else { return }
                    do {
                        try KeychainKeyStore(service: service).save(apiKey: trimmedKey)
                        configured = true; replacement = ""; focused = false; message = "\(name) key saved."
                    } catch { message = "Could not save the key. Please try again." }
                }
                .disabled(trimmedKey.isEmpty)
                if let message { Text(message).font(.footnote).accessibilityIdentifier("settings.keyMessage") }
            } footer: { Text("Your saved key is never shown. Saving changes only your \(name) key.") }
        }
        .navigationTitle("\(name) API key").navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done") { focused = false } } }
        .onDisappear { replacement = "" }
    }
}

