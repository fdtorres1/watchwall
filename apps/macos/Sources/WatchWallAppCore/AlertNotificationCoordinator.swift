import Foundation
import UserNotifications
import WatchWallProtocol

public enum NotificationAuthorizationStatus: String, Sendable, Equatable {
    case notDetermined, authorized, denied, provisional, unavailableUnbundled
}

public enum NotificationActionKind: String, Sendable, Equatable {
    case defaultOpen, openEvent, openCamera, openPiP
}

public struct NotificationRoutePayload: Sendable, Equatable {
    public let eventId: String
    public let cameraId: CameraId
    public let occurredAtMs: UInt64
    public let kind: EventKind
    public let recordingId: String?
    public let action: NotificationActionKind

    public init(
        eventId: String, cameraId: CameraId, occurredAtMs: UInt64, kind: EventKind,
        recordingId: String? = nil, action: NotificationActionKind
    ) {
        self.eventId = eventId
        self.cameraId = cameraId
        self.occurredAtMs = occurredAtMs
        self.kind = kind
        self.recordingId = recordingId
        self.action = action
    }
}

public struct AlertNotificationRequest: Sendable, Equatable {
    public let identifier: String
    public let title: String
    public let subtitle: String
    public let body: String
    public let threadIdentifier: String
    public let categoryIdentifier: String
    public let playSound: Bool
    public let attachmentData: Data?
    public let attachmentFileExtension: String?
    public let userInfo: [String: String]

    public init(
        identifier: String, title: String, subtitle: String, body: String, threadIdentifier: String,
        categoryIdentifier: String, playSound: Bool, attachmentData: Data? = nil,
        attachmentFileExtension: String? = nil, userInfo: [String: String] = [:]
    ) {
        self.identifier = identifier
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.threadIdentifier = threadIdentifier
        self.categoryIdentifier = categoryIdentifier
        self.playSound = playSound
        self.attachmentData = attachmentData
        self.attachmentFileExtension = attachmentFileExtension
        self.userInfo = userInfo
    }

    static func imageFileExtension(for data: Data) -> String? {
        guard data.count <= 4 * 1024 * 1024 else { return nil }
        if data.starts(with: [0xFF, 0xD8, 0xFF]) { return "jpg" }
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
        return nil
    }
}

@MainActor
public protocol AlertNotificationDelivering: AnyObject {
    var isSupportedInCurrentProcess: Bool { get }
    var onAction: (@MainActor (NotificationRoutePayload) -> Void)? { get set }
    func authorizationStatus() async -> NotificationAuthorizationStatus
    func requestAuthorization() async -> NotificationAuthorizationStatus
    func registerCategories()
    func deliver(_ request: AlertNotificationRequest) async throws
}

@MainActor
public final class SystemAlertNotificationCenter: NSObject, AlertNotificationDelivering, UNUserNotificationCenterDelegate {
    fileprivate nonisolated static let categoryIdentifier = "watchwall.camera.event"
    private nonisolated static let openEventID = "OPEN_EVENT"
    private nonisolated static let openCameraID = "OPEN_LIVE"
    private nonisolated static let openPiPID = "OPEN_PIP"

    private let center: UNUserNotificationCenter?
    public var isSupportedInCurrentProcess: Bool { center != nil }
    public var onAction: (@MainActor (NotificationRoutePayload) -> Void)?

    public override init() {
        // The system raises an Objective-C exception if called by an unbundled executable.
        let bundle = Bundle.main
        center = if bundle.bundleURL.pathExtension == "app", bundle.bundleIdentifier != nil {
            UNUserNotificationCenter.current()
        } else {
            nil
        }
        super.init()
        center?.delegate = self
    }

    public func authorizationStatus() async -> NotificationAuthorizationStatus {
        guard let center else { return .unavailableUnbundled }
        let status: UNAuthorizationStatus = await withCheckedContinuation { continuation in
            center.getNotificationSettings { settings in
                continuation.resume(returning: settings.authorizationStatus)
            }
        }
        switch status {
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .authorized: return .authorized
        case .provisional: return .provisional
        @unknown default: return .denied
        }
    }

    public func requestAuthorization() async -> NotificationAuthorizationStatus {
        guard let center else { return .unavailableUnbundled }
        _ = await withCheckedContinuation { continuation in
            center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                continuation.resume(returning: granted)
            }
        }
        return await authorizationStatus()
    }

    public func registerCategories() {
        guard let center else { return }
        let actions = [
            UNNotificationAction(identifier: Self.openEventID, title: "View Event", options: .foreground),
            UNNotificationAction(identifier: Self.openCameraID, title: "Open Camera", options: .foreground),
            UNNotificationAction(identifier: Self.openPiPID, title: "Open in PiP", options: .foreground),
        ]
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.categoryIdentifier, actions: actions, intentIdentifiers: [])
        ])
    }

    public func deliver(_ request: AlertNotificationRequest) async throws {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = request.title
        content.subtitle = request.subtitle
        content.body = request.body
        content.threadIdentifier = request.threadIdentifier
        content.categoryIdentifier = request.categoryIdentifier
        content.sound = request.playSound ? .default : nil
        content.userInfo = request.userInfo
        if let data = request.attachmentData, let attachment = Self.makeAttachment(data) {
            content.attachments = [attachment]
        }
        let notificationRequest = UNNotificationRequest(identifier: request.identifier, content: content, trigger: nil)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            center.add(notificationRequest) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard let payload = Self.routePayload(
            userInfo: response.notification.request.content.userInfo, actionID: response.actionIdentifier
        ) else { return }
        await MainActor.run { onAction?(payload) }
    }

    private nonisolated static func routePayload(
        userInfo: [AnyHashable: Any], actionID: String
    ) -> NotificationRoutePayload? {
        let action: NotificationActionKind
        switch actionID {
        case UNNotificationDefaultActionIdentifier: action = .defaultOpen
        case openEventID: action = .openEvent
        case openCameraID: action = .openCamera
        case openPiPID: action = .openPiP
        default: return nil
        }
        guard let eventId = userInfo["eventId"] as? String,
              let cameraId = userInfo["cameraId"] as? String,
              let timestamp = userInfo["occurredAtMs"] as? String, let occurredAtMs = UInt64(timestamp),
              let rawKind = userInfo["kind"] as? String, let kind = EventKind(rawValue: rawKind) else { return nil }
        return NotificationRoutePayload(
            eventId: eventId, cameraId: cameraId, occurredAtMs: occurredAtMs, kind: kind,
            recordingId: userInfo["recordingId"] as? String, action: action
        )
    }

    private static func makeAttachment(_ data: Data) -> UNNotificationAttachment? {
        guard let fileExtension = AlertNotificationRequest.imageFileExtension(for: data) else { return nil }
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("watchwall-notification-attachments", isDirectory: true)
        let dateKey = URLResourceKey.contentModificationDateKey
        let cutoff = Date.now.addingTimeInterval(-600)
        let file = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(fileExtension)
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let entries = try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: [dateKey])
            for entry in entries ?? [] {
                if let modified = try? entry.resourceValues(forKeys: [dateKey]).contentModificationDate, modified < cutoff {
                    try? files.removeItem(at: entry)
                }
            }
            try data.write(to: file, options: .atomic)
            return try UNNotificationAttachment(identifier: "snapshot", url: file)
        } catch {
            try? files.removeItem(at: file)
            return nil
        }
    }
}

@MainActor
public final class AlertNotificationCoordinator {
    private struct CooldownKey: Hashable {
        let cameraId: CameraId
        let kind: EventKind
    }

    private let deliverer: any AlertNotificationDelivering
    private let now: @Sendable () -> Date
    private let snapshotTimeout: Duration
    private var notifiedEventIDs: [String] = []
    private var lastNotifiedAt: [CooldownKey: Date] = [:]
    private var sessionGeneration = 0

    public init(
        deliverer: any AlertNotificationDelivering, now: @escaping @Sendable () -> Date = Date.init,
        snapshotTimeout: Duration = .seconds(3)
    ) {
        self.deliverer = deliverer
        self.now = now
        self.snapshotTimeout = snapshotTimeout
    }

    public func shouldNotify(event: EventRecord, preferences: WallPreferences) -> Bool {
        shouldNotify(event: event, preferences: preferences, at: now())
    }

    private func shouldNotify(event: EventRecord, preferences: WallPreferences, at timestamp: Date) -> Bool {
        guard preferences.notificationsEnabled, preferences.notifiedEventKinds.contains(event.kind),
              !notifiedEventIDs.contains(event.id) else { return false }
        let key = CooldownKey(cameraId: event.cameraId, kind: event.kind)
        guard let last = lastNotifiedAt[key] else { return true }
        return timestamp.timeIntervalSince(last) >= Double(preferences.notificationCooldownSecs)
    }

    public func notify(
        event: EventRecord, cameraName: String, preferences: WallPreferences,
        fetchSnapshot: @escaping @Sendable () async -> Data?
    ) async {
        let timestamp = now()
        guard deliverer.isSupportedInCurrentProcess, shouldNotify(event: event, preferences: preferences, at: timestamp) else {
            return
        }
        notifiedEventIDs.append(event.id)
        if notifiedEventIDs.count > 256 { notifiedEventIDs.removeFirst() }
        lastNotifiedAt[CooldownKey(cameraId: event.cameraId, kind: event.kind)] = timestamp

        let generation = sessionGeneration
        let snapshot = preferences.notificationIncludeSnapshots ? await snapshotBeforeTimeout(fetchSnapshot) : nil
        guard !Task.isCancelled, generation == sessionGeneration else { return }
        let imageExtension = snapshot.flatMap(AlertNotificationRequest.imageFileExtension(for:))
        var userInfo = [
            "eventId": event.id, "cameraId": event.cameraId,
            "occurredAtMs": String(event.occurredAtMs), "kind": event.kind.rawValue,
        ]
        userInfo["recordingId"] = event.recordingId
        try? await deliverer.deliver(AlertNotificationRequest(
            identifier: "watchwall.event.\(event.id)", title: Self.eventTitle(event.kind), subtitle: cameraName,
            body: "Open WatchWall for event details.", threadIdentifier: event.cameraId,
            categoryIdentifier: SystemAlertNotificationCenter.categoryIdentifier, playSound: preferences.notificationSoundEnabled,
            attachmentData: imageExtension == nil ? nil : snapshot, attachmentFileExtension: imageExtension, userInfo: userInfo
        ))
    }

    public func sendTestNotification(camera: CameraInfo, snapshotData: Data?, preferences: WallPreferences) async throws {
        let snapshot = preferences.notificationIncludeSnapshots ? snapshotData : nil
        let imageExtension = snapshot.flatMap(AlertNotificationRequest.imageFileExtension(for:))
        try await deliverer.deliver(AlertNotificationRequest(
            identifier: "watchwall.test.\(UUID().uuidString)", title: "WatchWall Test Alert", subtitle: camera.name,
            body: "Camera alerts will appear here.", threadIdentifier: camera.id, categoryIdentifier: "",
            playSound: preferences.notificationSoundEnabled, attachmentData: imageExtension == nil ? nil : snapshot,
            attachmentFileExtension: imageExtension
        ))
    }

    public func resetSessionState() {
        sessionGeneration += 1
        notifiedEventIDs.removeAll()
        lastNotifiedAt.removeAll()
    }

    nonisolated func snapshotBeforeTimeout(_ fetch: @escaping @Sendable () async -> Data?) async -> Data? {
        let (results, continuation) = AsyncStream<Data?>.makeStream(bufferingPolicy: .bufferingOldest(1))
        // Delivery must be able to continue even if the fetch ignores cancellation.
        let fetchTask = Task { _ = continuation.yield(await fetch()) }
        let timeoutTask = Task { [snapshotTimeout] in
            do { try await Task.sleep(for: snapshotTimeout) } catch { return }
            _ = continuation.yield(nil)
        }
        defer {
            continuation.finish()
            fetchTask.cancel()
            timeoutTask.cancel()
        }
        var iterator = results.makeAsyncIterator()
        return await iterator.next() ?? nil
    }

    private static func eventTitle(_ kind: EventKind) -> String {
        switch kind {
        case .person: "Person Detected"
        case .ring: "Doorbell Rang"
        case .motion: "Motion Detected"
        case .pet: "Pet Detected"
        case .vehicle: "Vehicle Detected"
        case .crying: "Crying Detected"
        case .batteryLow: "Camera Battery Low"
        case .cameraOffline: "Camera Offline"
        case .cameraOnline: "Camera Online"
        case .sound: "Sound Detected"
        case .unknown: "Camera Event"
        }
    }
}
