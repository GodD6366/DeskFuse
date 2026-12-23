import AppKit
@preconcurrency import CoreLocation
import CoreWLAN
import DeskFuseCore
import Foundation

/// Location authorization is required by macOS to reveal an associated Wi-Fi SSID;
/// DeskFuse never starts location updates or scans nearby networks.
public enum NativeWifiPermissionState: Equatable, Sendable {
    case granted
    case notDetermined
    case denied
    case restricted
    case servicesDisabled

    public init(authorization: CLAuthorizationStatus, servicesEnabled: Bool) {
        guard servicesEnabled else {
            self = .servicesDisabled
            return
        }
        switch authorization {
        case .authorizedAlways, .authorizedWhenInUse:
            self = .granted
        case .denied:
            self = .denied
        case .restricted:
            self = .restricted
        default:
            self = .notDetermined
        }
    }

    public var isGranted: Bool { self == .granted }

    public var label: String {
        switch self {
        case .granted: "已允许"
        case .notDetermined: "尚未授权"
        case .denied: "已拒绝"
        case .restricted: "受系统限制"
        case .servicesDisabled: "定位服务已关闭"
        }
    }
}

/// Observes Location authorization and reads the currently associated Wi-Fi SSID via CoreWLAN.
@MainActor
public final class NativeWifiEnvironmentObserver: NSObject, CLLocationManagerDelegate {
    public var onUpdate: @MainActor (String?, NativeWifiPermissionState) -> Void = { _, _ in }
    public private(set) var permissionState: NativeWifiPermissionState = .notDetermined
    public private(set) var observedSSID: String?

    private let manager = CLLocationManager()
    private var hasRequestedAuthorization = false
    private var pollTask: Task<Void, Never>?
    private var started = false

    public override init() {
        super.init()
        manager.delegate = self
        refreshState(notify: false)
    }

    public func start() {
        guard !started else { return }
        started = true
        refreshState(notify: true)
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self, !Task.isCancelled else { return }
                self.refreshState(notify: true)
            }
        }
    }

    public func stop() {
        started = false
        pollTask?.cancel()
        pollTask = nil
    }

    public func refreshNow() {
        refreshState(notify: true)
    }

    @discardableResult
    public func authorize() -> Bool {
        refreshState(notify: false)
        if permissionState == .notDetermined && !hasRequestedAuthorization {
            hasRequestedAuthorization = true
            NSApp.activate(ignoringOtherApps: true)
            manager.requestWhenInUseAuthorization()
            // Never startUpdatingLocation or scan nearby networks.
            return true
        }
        return Self.openLocationSettings()
    }

    @discardableResult
    public static func openLocationSettings() -> Bool {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_LocationServices") else {
            return false
        }
        return NSWorkspace.shared.open(url)
    }

    public static func currentPermissionState() -> NativeWifiPermissionState {
        let manager = CLLocationManager()
        return NativeWifiPermissionState(
            authorization: manager.authorizationStatus,
            servicesEnabled: CLLocationManager.locationServicesEnabled()
        )
    }

    public static func readCurrentSSID() -> String? {
        let raw = CWWiFiClient.shared().interface()?.ssid()
        return InputSharingEnvironmentRules.sanitizedSSID(raw)
    }

    private func refreshState(notify: Bool) {
        let nextPermission = NativeWifiPermissionState(
            authorization: manager.authorizationStatus,
            servicesEnabled: CLLocationManager.locationServicesEnabled()
        )
        let nextSSID = Self.readCurrentSSID()
        let changed = nextPermission != permissionState || nextSSID != observedSSID
        permissionState = nextPermission
        observedSSID = nextSSID
        if notify && changed {
            onUpdate(nextSSID, nextPermission)
        }
    }

    public nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in
            self?.refreshState(notify: true)
        }
    }
}
