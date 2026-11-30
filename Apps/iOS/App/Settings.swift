import Foundation
import LegatoCore
import LegatoKeyboardCore

/// The App Group, shared with the widget extension and (later) the keyboard.
enum AppGroup {
    static let id = LinkChannel.appGroupID

    static var defaults: UserDefaults {
        #if LEGATO_INTERNAL
        if let defaults = IOSMeetingFixtureConfiguration.defaults { return defaults }
        #endif
        return UserDefaults(suiteName: id) ?? .standard
    }
    static var containerURL: URL? {
        #if LEGATO_INTERNAL
        if let root = IOSMeetingFixtureConfiguration.applicationRoot { return root }
        #endif
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id)
    }
}

/// User settings, in the App Group's `UserDefaults`.
enum Settings {
    private enum Key {
        #if LEGATO_INTERNAL
        static let airpodsIdleBuiltIn = "airpodsIdleBuiltIn"
        #endif
    }

    /// A light tap on every key of the Legato keyboard (needs Full Access). Default on. The keyboard reads
    /// the same keys (`KeyboardPreferences`).
    static var keyboardHaptics: Bool {
        get { AppGroup.defaults.object(forKey: KeyboardPreferences.hapticsKey) as? Bool ?? true }
        set { AppGroup.defaults.set(newValue, forKey: KeyboardPreferences.hapticsKey) }
    }

    /// The keyboard click on every key (needs Full Access; the system's Keyboard Clicks switch also applies). Default on.
    static var keyboardClicks: Bool {
        get { AppGroup.defaults.object(forKey: KeyboardPreferences.clicksKey) as? Bool ?? true }
        set { AppGroup.defaults.set(newValue, forKey: KeyboardPreferences.clicksKey) }
    }

    /// Device experiment (#226): the idle mic hold prefers the built-in mic so AirPods stay in music mode (stem
    /// presses keep controlling the media app), and a take prefers the headset's. Default on in internal builds
    /// until the device check passes. Absent from App Store builds (`LEGATO_INTERNAL` only), where it reads false.
    static var airpodsIdleBuiltIn: Bool {
        get {
            #if LEGATO_INTERNAL
            AppGroup.defaults.object(forKey: Key.airpodsIdleBuiltIn) as? Bool ?? true
            #else
            false
            #endif
        }
        set {
            #if LEGATO_INTERNAL
            AppGroup.defaults.set(newValue, forKey: Key.airpodsIdleBuiltIn)
            #endif
        }
    }
}
