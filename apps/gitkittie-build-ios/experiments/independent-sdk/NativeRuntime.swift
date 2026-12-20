import SwiftUI
import UIKit

@MainActor
final class NativeRuntimeDelegate: UIResponder, UIApplicationDelegate {
    static var value: Int32 = 0
    var window: UIWindow?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: RuntimeView(value: Self.value))
        window.makeKeyAndVisible()
        self.window = window
        if let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            do {
                try "SwiftUI runtime received independent Swift result: \(Self.value)\n".write(to: documents.appendingPathComponent("independent-swiftui-result.txt"), atomically: true, encoding: .utf8)
            } catch {
                NSLog("Could not record runtime receipt: %@", error.localizedDescription)
            }
        }
        return true
    }
}

private struct RuntimeView: View {
    let value: Int32
    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Text("Independent Swift")
                    .font(.title.bold())
                Text(value.formatted())
                    .font(.system(size: 64, weight: .bold, design: .rounded))
                NavigationLink("How it works") {
                    Text("The app logic was compiled without Apple's SDK. This screen is provided by our own precompiled SwiftUI runtime.")
                        .padding()
                        .navigationTitle("Native UI")
                }
            }
            .padding()
        }
    }
}

@_cdecl("gk_runtime_run")
public func nativeRuntimeRun(_ value: Int32) -> Int32 {
    MainActor.assumeIsolated {
        NativeRuntimeDelegate.value = value
        return UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(NativeRuntimeDelegate.self))
    }
}
