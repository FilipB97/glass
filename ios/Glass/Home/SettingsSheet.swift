import SwiftUI

struct SettingsSheet: View {
    let home: HomeModel
    @State private var deleting = false
    @State private var previews = Store.previews
    @State private var trackpad = Store.trackpad ?? true
    @State private var reverse = Store.reverseScroll
    @State private var sound = Store.sound
    @State private var zoomToType = Store.zoomToType
    @State private var autocorrect = Store.autocorrect
    @State private var locks = AppLock.on
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if home.signedIn {
                        Label("Signed in with your passkey", systemImage: "person.badge.key")
                        Button("Sign out") { home.signOut() }
                        Button("Delete account…", role: .destructive) { deleting = true }
                            .confirmationDialog("Delete your account?", isPresented: $deleting, titleVisibility: .visible) {
                                Button("Delete account", role: .destructive) {
                                    dismiss()
                                    home.deleteAccount()
                                }
                            } message: { Text("Your list of computers goes, on all your devices. The computers themselves stay as they are. Your passkey confirms it.") }
                    } else {
                        Button(home.signingIn ? "Waiting for your passkey…" : "Sign in with a passkey", systemImage: "person.badge.key") {
                            dismiss()
                            home.signIn()
                        }
                        Button("Create an account", systemImage: "person.badge.plus") {
                            dismiss()
                            home.signIn(onPage: true)
                        }
                    }
                } header: { Text("Account") } footer: { if !home.signedIn { Text("Sign in to access your computers from any network.") } }
                Section("Remote control") {
                    Picker("Touch", systemImage: "hand.point.up.left", selection: $trackpad) {
                        Text("Move the pointer").tag(true)
                        Text("Tap directly").tag(false)
                    }
                    Toggle("Reverse scrolling", systemImage: "arrow.up.arrow.down", isOn: $reverse)
                    Toggle("Zoom while typing", systemImage: "text.magnifyingglass", isOn: $zoomToType)
                    Toggle("Auto-Correction", systemImage: "textformat.abc", isOn: $autocorrect)
                    Toggle("Sound", systemImage: "speaker.wave.2", isOn: $sound)
                    NavigationLink { DictationForm() } label: { Label("Dictation", systemImage: "mic") }
                }
                Section {
                    Toggle("Screen previews", systemImage: "photo", isOn: $previews)
                } footer: { Text("Previews are stored on this device. Turning this off removes them.") }
                NotificationSettings()
                Section {
                    Toggle("Require \(FaceUnlock.kind)", systemImage: FaceUnlock.icon, isOn: Binding { locks } set: { on in
                        locks = on
                        Task { if !(await AppLock.shared.turn(on)) { locks = !on } }
                    })
                } footer: { Text("Asks each time you open Glass.") }
                Section {
                    Link(destination: URL(string: "https://github.com/Ntarasiuk/glass")!) { Label("Glass on GitHub", systemImage: "chevron.left.forwardslash.chevron.right") }
                    Link(destination: URL(string: "https://glassdesk.dev/support")!) { Label("Help and support", systemImage: "questionmark.circle") }
                    Link(destination: URL(string: "https://glassdesk.dev/privacy")!) { Label("Privacy policy", systemImage: "hand.raised") }
                    LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                } header: { Text("About") } footer: {
                    Text("Pictures of Macs are Apple’s, sent by each Mac from its own macOS. Mac, MacBook Pro, Mac mini and the others are trademarks of Apple Inc.")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark", role: .confirm) { dismiss() } } }
        }
        .tint(.accent)
        .presentationDetents([.large])
        .onChange(of: previews) { Store.previews = previews }
        .onChange(of: trackpad) { Store.trackpad = trackpad }
        .onChange(of: reverse) { Store.reverseScroll = reverse }
        .onChange(of: sound) { Store.sound = sound }
        .onChange(of: zoomToType) { Store.zoomToType = zoomToType }
        .onChange(of: autocorrect) { Store.autocorrect = autocorrect }
    }
}
