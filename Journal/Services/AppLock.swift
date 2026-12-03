import LocalAuthentication
import Observation
import SwiftUI
import UIKit

/// Gates the app behind Face ID / passcode when the user has enabled it.
@Observable
final class AppLock {
    static let enabledKey = "lockEnabled"

    private(set) var isUnlocked = false
    /// Goes up with every unlock, so the cover can tell an unlock from a look at the app switcher.
    @ObservationIgnored private(set) var unlockCount = 0
    private(set) var isAuthenticating = false

    /// False when the device has no passcode, in which case there's nothing to lock with.
    var isAvailable: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
    }

    /// The symbol for `biometryName`.
    var biometrySymbol: String {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch context.biometryType {
        case .faceID: return "faceid"
        case .touchID: return "touchid"
        case .opticID: return "opticid"
        default: return "lock"
        }
    }

    var biometryName: String {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch context.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default: return "Passcode"
        }
    }

    func lock() {
        isUnlocked = false
    }

    /// Must be called while the app is active — LocalAuthentication refuses to prompt otherwise.
    @discardableResult
    func unlock() async -> Bool {
        guard !isAuthenticating else { return isUnlocked }
        isAuthenticating = true
        defer { isAuthenticating = false }

        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
            // Passcode was removed after enabling the lock; don't strand the user's entries.
            isUnlocked = true
            unlockCount += 1
            return true
        }
        do {
            isUnlocked = try await SystemPrompts.shared.during {
                try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Unlock your journal")
            }
            if isUnlocked { unlockCount += 1 }
        } catch {
            isUnlocked = false
        }
        return isUnlocked
    }
}

/// Tracks permission prompts the app itself is showing (location, notifications, Face ID).
/// They make the scene inactive; the privacy shield shouldn't flash up behind them.
@Observable
final class SystemPrompts {
    static let shared = SystemPrompts()
    private(set) var activeCount = 0

    var isPresenting: Bool { activeCount > 0 }

    func during<T>(_ work: () async throws -> T) async rethrows -> T {
        activeCount += 1
        // The prompt's result arrives before the app is active again (Face ID's checkmark stays up a
        // moment); hold on until it is, or the shield shows for that moment. Then a while longer: the
        // permission prompts (Photos, Calendar) answer while the app is still active, and only as
        // their alert goes away does iOS make the app inactive for a moment.
        defer {
            Task { @MainActor in
                let deadline = ContinuousClock.now + .seconds(3)
                while UIApplication.shared.applicationState != .active, ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                try? await Task.sleep(for: .seconds(1))
                activeCount -= 1
            }
        }
        return try await work()
    }
}

/// Covers the whole app — including sheets and full-screen covers — with a blur and the logo while
/// locked or in the app switcher, so iOS's own Face ID prompt is the only lock UI. Lives in its own
/// window above everything else in the scene.
final class PrivacyShield {
    private var window: UIWindow?
    private let cover = LockCoverState()
    /// `AppLock.unlockCount` when the cover went up: a different count as it goes means an unlock.
    private var unlockCountWhenShown = 0
    /// Bumped by every show and hide, so a hide that's waiting on the lock's animation is dropped
    /// when the cover is wanted again meanwhile.
    private var generation = 0
    private var observers: [NSObjectProtocol] = []
    private var hasShown = false
    /// While onboarding shows, the lock waits (it may be on from an onboarding left unfinished):
    /// the app switcher isn't covered either.
    var isSuspended = false
    /// When the logo has finished writing itself in on a fresh launch (`playIntro`), until which
    /// Face ID waits.
    private var introEnd: ContinuousClock.Instant?

    /// Waits for the logo to finish writing itself in, if it's doing so.
    func waitForIntro() async {
        guard let introEnd else { return }
        try? await Task.sleep(until: introEnd)
    }

    /// On a fresh launch, locked: as in onboarding's welcome, the logo writes itself in alone at the
    /// center, then slides down a little as the lock fades in above it, and only then is Face ID
    /// asked. Not when the app is reopened, where it's all already there.
    private func playIntro() {
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        cover.isWritten = false
        cover.isLockShown = false
        introEnd = .now + .milliseconds(2900)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            withAnimation(.easeInOut(duration: 1.4)) { cover.isWritten = true }
            try? await Task.sleep(for: .milliseconds(1700))
            withAnimation(.smooth(duration: 0.8)) { cover.isLockShown = true }
        }
    }

    /// On a fresh launch with the lock off: the same cover, the logo writing itself in alone at the
    /// center, with no lock, and then it fades away. A tap ends it early.
    func playSplash(lock: AppLock) {
        guard !hasShown, let window = window ?? makeWindow(lock: lock) else { return }
        self.window = window
        hasShown = true
        generation += 1
        let current = generation
        cover.showsLock = false
        cover.isOpen = false
        cover.isLockShown = false
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        cover.isWritten = reduceMotion
        window.layer.removeAllAnimations()
        window.alpha = 1
        window.isHidden = false
        window.layoutIfNeeded()

        let end = { [weak self] in
            guard let self, current == generation else { return }
            cover.skipSplash = nil
            fadeOut(window, generation: current)
        }
        cover.skipSplash = end
        Task { @MainActor in
            if !reduceMotion {
                try? await Task.sleep(for: .milliseconds(400))
                withAnimation(.easeInOut(duration: 1.4)) { cover.isWritten = true }
            }
            // Written, and a moment to be read.
            try? await Task.sleep(for: .milliseconds(reduceMotion ? 900 : 1900))
            end()
        }
    }

    private func fadeOut(_ window: UIWindow, generation current: Int) {
        UIView.animate(withDuration: 0.6, delay: 0, options: .curveEaseInOut, animations: { window.alpha = 0 }) { [weak self] finished in
            guard let self, finished, current == generation else { return }
            window.isHidden = true
            cover.isOpen = false
            cover.showsLock = true
            cover.isLockShown = true
        }
    }

    /// Covers the app the moment it starts to leave, straight from UIKit. SwiftUI's scene phase (and
    /// so `setVisible`) comes a moment later, and a quick swipe up to the app switcher took its
    /// snapshot before then, uncovered. The window is made now, so it's ready to show at once.
    func watch(lock: AppLock) {
        guard observers.isEmpty else { return }
        if window == nil { window = makeWindow(lock: lock) }
        let cover: (Notification) -> Void = { [weak self] note in
            MainActor.assumeIsolated {
                guard UserDefaults.standard.bool(forKey: AppLock.enabledKey), self?.isSuspended == false else { return }
                // Our own permission prompts make the app inactive too; they leave it uncovered.
                if note.name == UIApplication.willResignActiveNotification,
                   lock.isUnlocked, SystemPrompts.shared.isPresenting { return }
                self?.setVisible(true, lock: lock)
            }
        }
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil, using: cover))
        }
        // Back, still unlocked: uncovered. The cover above comes straight from UIKit, but it's taken
        // away by the scene phase, which a moment's trip to inactive may never change.
        observers.append(NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                if lock.isUnlocked { self?.setVisible(false, lock: lock) }
            }
        })
    }

    func setVisible(_ visible: Bool, lock: AppLock) {
        if visible {
            let window = window ?? makeWindow(lock: lock)
            self.window = window
            generation += 1
            // Locking (or the app switcher) while the launch splash shows: the lock is back, whole.
            if !cover.showsLock {
                cover.skipSplash = nil
                cover.showsLock = true
                cover.isLockShown = true
                cover.isWritten = true
            }
            if window?.isHidden != false || window?.alpha != 1 || cover.isOpen {
                unlockCountWhenShown = lock.unlockCount
                cover.isOpen = false
            }
            if !hasShown {
                hasShown = true
                if !lock.isUnlocked { playIntro() }
            }
            window?.layer.removeAllAnimations()
            window?.alpha = 1
            window?.isHidden = false
            // Drawn now, not on the next pass, which may come after the app switcher's snapshot.
            window?.layoutIfNeeded()
        } else if let window, !window.isHidden {
            generation += 1
            let current = generation
            let fade = { [weak self] in
                guard let self, current == generation else { return }
                fadeOut(window, generation: current)
            }
            // Just unlocked: the lock opens, then the cover fades. Otherwise (back from a look at the
            // app switcher) it only fades.
            guard lock.unlockCount != unlockCountWhenShown else { return fade() }
            unlockCountWhenShown = lock.unlockCount
            cover.isOpen = true
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(550))
                fade()
            }
        }
    }

    private func makeWindow(lock: AppLock) -> UIWindow? {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first
        else { return nil }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.overrideUserInterfaceStyle = Appearance.current.userInterfaceStyle
        let host = UIHostingController(rootView: LockCover(state: cover).environment(lock))
        // Clear, so the blur shows the app beneath.
        host.view.backgroundColor = .clear
        window.backgroundColor = .clear
        window.rootViewController = host
        return window
    }
}

/// Whether the cover's lock shows open, as it does for a moment after an unlock.
@Observable
private final class LockCoverState {
    var isOpen = false
    /// False while the logo is about to write itself in (`PrivacyShield.playIntro`).
    var isWritten = true
    /// False until the logo has written itself in, on a fresh launch: it stands alone at the center,
    /// then makes room for the lock.
    var isLockShown = true
    /// False for the launch splash when the lock is off (`PrivacyShield.playSplash`): only the logo.
    var showsLock = true
    /// Ends the launch splash early, on a tap.
    @ObservationIgnored var skipSplash: (() -> Void)?
}

/// The app blurred past reading, with a lock over the handwritten logo in the middle, behind Face ID
/// and in the app switcher. A tap asks again after Face ID was cancelled or failed. On an unlock the
/// lock opens before the cover fades.
private struct LockCover: View {
    let state: LockCoverState
    @Environment(AppLock.self) private var lock
    @State private var lockHeight: CGFloat = 0

    var body: some View {
        ZStack {
            CoverBlur()
            VStack(spacing: Spacing.l) {
                Image(systemName: state.isOpen ? "lock.open" : "lock")
                    .font(Typography.lockIcon)
                    // The shackle lifts out of the same lock, rather than one symbol swapped for another.
                    .contentTransition(.symbolEffect(.replace.magic(fallback: .downUp.byLayer)))
                    .animation(.smooth(duration: 0.45), value: state.isOpen)
                    // Comes into focus as it fades in, rather than popping up from smaller.
                    .blur(radius: state.isLockShown ? 0 : 8)
                    .opacity(state.isLockShown ? 1 : 0)
                    .scaleEffect(state.isLockShown ? 1 : 0.94)
                    // Kept for the layout, so the logo can make room for it, but not drawn in the
                    // launch splash without the lock.
                    .opacity(state.showsLock ? 1 : 0)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { lockHeight = $0 }
                Image("Signature")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 200)
                    // Wiped in from the left, as if being written, as in onboarding's welcome.
                    .mask(alignment: .leading) {
                        GeometryReader { proxy in
                            Rectangle().frame(width: state.isWritten ? proxy.size.width : 0)
                        }
                    }
            }
            // Alone, the logo is at the center: everything raised by half the lock and its gap.
            .offset(y: state.isLockShown && state.showsLock ? 0 : -(lockHeight + Spacing.l) / 2)
            .foregroundStyle(Theme.primaryText)
            // A little see-through, like the blur under it.
            .opacity(0.7)
            .accessibilityHidden(true)
        }
        .ignoresSafeArea()
        .contentShape(.rect)
        .onTapGesture {
            if state.showsLock {
                Task { await lock.unlock() }
            } else {
                state.skipSplash?()
            }
        }
        .accessibilityElement()
        .accessibilityLabel(state.showsLock ? "Locked" : "Today")
        .accessibilityHint(state.showsLock ? "Unlocks with \(lock.biometryName)" : "")
        .accessibilityAddTraits(state.showsLock ? .isButton : [])
    }
}

/// UIKit's blur, which blurs the app's windows beneath the shield's.
private struct CoverBlur: UIViewRepresentable {
    func makeUIView(context: Context) -> UIVisualEffectView {
        UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
    }

    func updateUIView(_ view: UIVisualEffectView, context: Context) {}
}
