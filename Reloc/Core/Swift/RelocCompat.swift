//
//  RelocCompat.swift
//  Reloc
//
//  iOS 15 compatibility shim layer.
//
//  Everything in this file exists for one reason: the rest of the app was written against
//  iOS 16/17-only SwiftUI + AppIntents surface area. Every symbol below is resolved at
//  runtime behind an availability check, so the same binary boots on iOS 15.0 and keeps the
//  richer behaviour on 16/17/18.
//

import SwiftUI
import UIKit
import Foundation
import Darwin
#if canImport(Security)
import Security
#endif

// MARK: - Runtime capability probe

public enum RelocRuntime {

    /// Major version of the running OS (15, 16, 17, 18 ...).
    public static let systemMajorVersion: Int = {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return v.majorVersion
    }()

    public static let systemVersionString: String = {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }()

    /// iOS 16.0+ — gates NavigationStack, presentationDetents, ViewThatFits, AppIntents.
    public static var hasIOS16SwiftUI: Bool {
        if #available(iOS 16.0, *) { return true }
        return false
    }

    /// iOS 17.0+ — gates the two-parameter `.onChange` closure and CLBackgroundActivitySession.
    public static var hasIOS17SwiftUI: Bool {
        if #available(iOS 17.0, *) { return true }
        return false
    }

    /// True when the running process carries `platform-application` (TrollStore / jailbreak
    /// installed build) or is otherwise unsandboxed. Used only to decide whether we may relax
    /// MFi certificate pinning expectations and to label the diagnostics panel honestly.
    ///
    /// Resolution is fully dynamic: if `SecTaskCreateFromSelf` is unavailable the probe
    /// degrades to a filesystem check and then to `false`. It never traps.
    public static let isPrivilegedInstall: Bool = {
        if entitlementValue("platform-application") as? Bool == true { return true }
        if entitlementValue("com.apple.private.security.no-sandbox") as? Bool == true { return true }
        // TrollStore root / rootless jailbreak markers.
        let markers = [
            "/var/jb",
            "/Applications/TrollStore.app",
            "/Applications/TrollStorePersistenceHelper.app",
            "/usr/lib/libjailbreak.dylib",
            "/var/lib/dpkg/status",
        ]
        for path in markers where FileManager.default.fileExists(atPath: path) {
            return true
        }
        return false
    }()

    /// Reads one entitlement off the current process. Dynamic lookup so the build never
    /// hard-links a private Security symbol.
    public static func entitlementValue(_ key: String) -> Any? {
        typealias SecTaskRef = CFTypeRef
        typealias CreateFromSelfFn = @convention(c) (CFAllocator?) -> SecTaskRef?
        typealias CopyValueFn = @convention(c) (SecTaskRef?, CFString, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFTypeRef>?

        guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY) else {
            return nil
        }
        defer { dlclose(handle) }
        guard let createSym = dlsym(handle, "SecTaskCreateFromSelf"),
              let copySym = dlsym(handle, "SecTaskCopyValueForEntitlement") else {
            return nil
        }
        let create = unsafeBitCast(createSym, to: CreateFromSelfFn.self)
        let copy = unsafeBitCast(copySym, to: CopyValueFn.self)
        // CFTypeRef is ARC-managed in Swift — no manual CFRelease here.
        guard let task = create(kCFAllocatorDefault) else { return nil }
        var error: Unmanaged<CFError>?
        guard let value = copy(task, key as CFString, &error) else {
            error?.release()
            return nil
        }
        return value.takeRetainedValue()
    }
}

// MARK: - Navigation container (NavigationStack on 16+, NavigationView on 15)

/// Drop-in replacement for `NavigationStack { ... }`.
///
/// iOS 15 ships `NavigationView`, which is behaviourally equivalent for the single-root,
/// push-style screens this app uses. `.navigationViewStyle(.stack)` is pinned so iPad does
/// not fall into the sidebar/detail split layout that `NavigationView` defaults to.
public struct RelocNavigationContainer<Content: View>: View {
    private let content: Content

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    public var body: some View {
        if #available(iOS 16.0, *) {
            NavigationStack {
                content
            }
        } else {
            NavigationView {
                content
            }
            .navigationViewStyle(.stack)
        }
    }
}

// MARK: - Availability-gated view modifiers

public extension View {

    /// `.presentationDetents` + drag indicator on iOS 16+, plain sheet on iOS 15.
    @ViewBuilder
    func relocSheetDetents(fraction: CGFloat) -> some View {
        if #available(iOS 16.0, *) {
            self
                .presentationDetents([.fraction(fraction), .large])
                .presentationDragIndicator(.visible)
        } else {
            self
        }
    }

    /// `.toolbarBackground(.hidden, for: .tabBar)` is iOS 16+. On 15 the tab bar keeps its
    /// default material, which is what iOS 15 apps look like anyway.
    @ViewBuilder
    func relocHideTabBarBackground() -> some View {
        if #available(iOS 16.0, *) {
            self.toolbarBackground(.hidden, for: .tabBar)
        } else {
            self
        }
    }

}

/// `ViewThatFits` replacement for the search dropdown: fits-then-scrolls on iOS 16+,
/// always scrolls on iOS 15 (same visible result, no duplicated rows).
public struct RelocFitOrScroll<Content: View>: View {
    private let content: Content

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    public var body: some View {
        if #available(iOS 16.0, *) {
            ViewThatFits(in: .vertical) {
                content
                ScrollView { content }
            }
        } else {
            ScrollView { content }
        }
    }
}

// MARK: - AppIntents bridge (iOS 16+ only)

/// The whole Shortcuts surface (AppIntents.framework) does not exist on iOS 15.
/// `AppIntents.framework` is weak-linked, and every call site routes through this shim so
/// the linker never has to resolve an AppIntents symbol on a 15.x device.
public enum RelocShortcuts {

    public static var isAvailable: Bool {
        #if RELOC_DISABLE_APPINTENTS
        return false
        #else
        if #available(iOS 16.0, *) { return true }
        return false
        #endif
    }

    /// Safe to call from any thread; no-ops on iOS 15 and on builds that compile
    /// AppIntents out entirely.
    public static func refresh() {
        #if !RELOC_DISABLE_APPINTENTS
        if #available(iOS 16.0, *) {
            RelocAppShortcuts.updateAppShortcutParameters()
        }
        #endif
    }
}
