import SwiftUI

/// Over everything while Glass is locked, and in the app switcher.
struct LockedView: View {
    let lock: AppLock

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "lock.fill").font(.largeTitle).foregroundStyle(.secondary)
            if lock.locked && !lock.asking {
                Text("Glass is locked").font(.title3.weight(.semibold))
                Button("Unlock") { lock.open() }.buttonStyle(.glassProminent).controlSize(.large).tint(.accent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.background)
    }
}
