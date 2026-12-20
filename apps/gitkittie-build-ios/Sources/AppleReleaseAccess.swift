import SwiftUI

struct AppleReleaseAccess: View {
    var personalTeam: Bool? = nil
    private let enrollment = URL(string: "https://developer.apple.com/help/account/membership/enrolling-in-the-app/")!
    private let membership = URL(string: "https://developer.apple.com/account/")!
    private let connect = URL(string: "https://appstoreconnect.apple.com/")!
    private let setup = URL(string: "https://developer.apple.com/help/app-store-connect/get-started/app-store-connect-workflow/")!

    var body: some View {
        Section("App Store Publishing") {
            if personalTeam == true {
                Text("Apple returned a Personal Team for development. Join the Apple Developer Program when you’re ready to distribute this app.")
                Link("Enroll in the Developer Program", destination: enrollment)
            } else if personalTeam == false {
                Text("Apple returned a development team. Check the team’s membership, then confirm that your role can manage apps in App Store Connect.")
                Link("Open App Store Connect", destination: connect)
                Link("Set Up App Store Connect", destination: setup)
            } else {
                Text("Check your developer membership to see whether you can distribute apps or need to enroll.")
                Link("Check Developer Membership", destination: membership)
                Link("Enroll in the Developer Program", destination: enrollment)
                Link("Open App Store Connect", destination: connect)
            }
        }
    }
}
