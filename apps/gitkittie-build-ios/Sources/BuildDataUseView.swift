import SwiftUI

struct BuildDataUseView: View {
    var body: some View {
        List {
            Group {
                Section("On Your iPhone") {
                    Text("Project files, plans, build history, feedback and generated apps are stored in your local workspace. A connected repository may also hold copies you choose to back up or share.")
                    Text("The Photos and Files pickers give GitKittie Build access to the items you select. Microphone access is used when you start dictation or hands-free conversation.")
                }
                Section("ChatGPT and Codex") {
                    Text("When you allow Codex data sharing, the content you ask Codex to work on is sent to OpenAI through your connected ChatGPT account. This can include prompts, project source, plans, feedback, screenshots and tool results.")
                    Text("You can stop future Codex data sharing or sign out in Accounts. OpenAI’s account settings control its handling of conversation data, including model training and deletion.")
                    Link("OpenAI privacy controls", destination: URL(string: "https://openai.com/consumer-privacy/")!)
                    Link("ChatGPT data controls", destination: URL(string: "https://help.openai.com/en/articles/7730893-data-controls-in-chatgpt")!)
                }
                Section("GitHub") {
                    Text("If you connect GitHub, GitPont uses your account to read your selected repositories. Backups and shared boards may send source, plans, feedback and attachments to the repositories you choose. You can disconnect GitHub in Accounts. Disconnecting does not delete existing remote repositories.")
                    Link("GitHub privacy statement", destination: URL(string: "https://docs.github.com/en/site-policy/privacy-policies/github-general-privacy-statement")!)
                }
                Section("Apple Services") {
                    Text("Apple provides speech recognition and developer account services when you use those features.")
                    #if BARISTORE_RUNTIME
                    Text("Personal signing requests may include the device, app identifier and signing certificate information. You can disconnect a saved developer session in Accounts. Your local signing keys are retained for future rebuilds.")
                    #else
                    Text("You can export your projects and use Apple’s developer tools to sign or publish them.")
                    #endif
                    Link("Apple privacy policy", destination: URL(string: "https://www.apple.com/legal/privacy/")!)
                }
            }
            .themedRows()
        }
        .themedList()
        .navigationTitle("Privacy and Data Use")
        .navigationBarTitleDisplayMode(.inline)
    }
}
