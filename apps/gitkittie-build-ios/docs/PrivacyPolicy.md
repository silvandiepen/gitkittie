# GitKittie Build privacy policy — draft for publisher review

This policy is intended for GitKittie Build on iPhone and iPad. It requires publisher review and publication before the public policy URL and App Store privacy declarations are finalized.

## Local projects

GitKittie Build saves your app projects, plans, source files, build artifacts, history and annotated feedback on your device. You can export project files and share builds when you choose. GitKittie Build does not require a GitKittie account or a GitKittie-hosted project workspace.

## ChatGPT and Codex

Connecting a ChatGPT account and allowing Codex data sharing lets GitKittie Build request assistance from OpenAI. The information sent depends on the feature you use, and may include your ideas, messages, source files, project context, build or tool results, screenshots and feedback. These requests are processed against your ChatGPT account. OpenAI may retain information as described in its own policies, subject to your account settings and applicable workspace policies. GitKittie Build uses the pinned Codex CLI with optional analytics and OpenTelemetry exporters disabled.

You can turn off future Codex data sharing or sign out in the ChatGPT account panel. This preserves your local projects. Manage conversation history, training preferences and deletion requests through your OpenAI account. [OpenAI consumer privacy](https://openai.com/consumer-privacy/) and [ChatGPT data controls](https://help.openai.com/en/articles/7730893-data-controls-in-chatgpt).

## GitHub repositories

If you connect GitHub, GitKittie Build uses GitPont to read the account's repositories you select. When you choose to create a repository, save a checkpoint, or enable repository backups or a shared task board, the relevant project files, plans, feedback and board data may be transmitted to the selected repository under your GitHub account. GitHub stores this information according to its own terms and privacy practices. Access credentials are stored in the device Keychain. You can disconnect GitHub in Accounts, and manage or delete remote repositories and revoke the application's authorization through GitHub. [GitHub privacy statement](https://docs.github.com/en/site-policy/privacy-policies/github-general-privacy-statement).

## Apple account, signing and device features

Personal development signing and provisioning use your connected Apple Account. Apple receives the information necessary to authenticate your account and process development requests, which can include device and development-team identifiers, app identifiers and signing certificate information. GitKittie Build stores the development session on your device. You can remove that session in Accounts. Local signing keys are retained to support future updates to your test apps.

If you use dictation or hands-free conversation, the app requests microphone and speech-recognition permission through iOS. Apple provides speech recognition and the operating system controls its permissions. The recognized text is used as your idea or feedback, and may be sent to OpenAI when you request Codex assistance. The system Photos and Files pickers allow access to the items you select. [Apple privacy policy](https://www.apple.com/legal/privacy/).

## Managing your information

You can revoke operating-system permissions in Settings, turn off Codex data sharing, disconnect your accounts, and export your local projects. Existing provider-side copies and account information are governed by the relevant provider's controls. Removing GitKittie Build from the device removes its app container; exports, remote copies and separately installed test apps are managed independently. Disconnecting an account does not itself delete content already stored by a provider.

## Contact

For questions or privacy-related requests, use the GitKittie [support page](https://gitkittie.hakobs.com/support).

## Publication review

Before publication, confirm the publisher's legal identity, the effective date, jurisdiction-specific rights and retention requirements, the public policy URL and provider agreements. Verify the data paths and App Store disclosure categories against the actual distributed build, including all embedded runtime service and diagnostic behavior. Do not publish this draft until those details have been reviewed.
