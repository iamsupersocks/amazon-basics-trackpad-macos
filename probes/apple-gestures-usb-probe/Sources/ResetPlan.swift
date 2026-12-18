/// Service-mode software reset rules, kept free of IOUSBHost so `selftest`
/// can exercise them on any Swift 6 toolchain. The reset target is the
/// single pad already present, accepted only on a strict identity; the
/// waiting path then accepts only its republication: same identity, same
/// `locationID`, new `registryID`. Nothing is touched on any refusal.
/// The passive wait-forever mode applies the same strict identity to each
/// connection before anything is opened (`permanentRefusal`).
struct ResetIdentity: Equatable, Sendable {
    var conformsToHostDevice: Bool
    var productName: String?
    var vendorName: String?
    var vendorID: Int?
    var productID: Int?
    var deviceRelease: Int?
    var locationID: Int?
    var registryID: UInt64?

    var summary: String {
        let vendor = vendorID.map { value in HexCodec.number(value, digits: 4) } ?? "none"
        let product = productID.map { value in HexCodec.number(value, digits: 4) } ?? "none"
        let release = deviceRelease.map { value in HexCodec.number(value, digits: 4) } ?? "none"
        let location = locationID.map { value in HexCodec.number(value, digits: 8) } ?? "none"
        let registry = registryID.map { value in HexCodec.number(value, digits: 16) } ?? "none"
        return "class=IOUSBHostDevice:\(conformsToHostDevice) product=\"\(productName ?? "none")\" vendor=\"\(vendorName ?? "none")\" vid=\(vendor) pid=\(product) bcdDevice=\(release) location=\(location) registryID=\(registry)"
    }
}

enum ResetSelection: Equatable, Sendable {
    case absent
    case single
    case ambiguous(Int)
}

enum ConnectionDecision: Equatable {
    case wait, seize, recheck, refuse
}

enum ResetRules {
    static let hostDeviceClass = "IOUSBHostDevice"
    static let productNameKey = "USB Product Name"
    static let vendorNameKey = "USB Vendor Name"
    static let expectedProductName = "amazonbasics_touchpad"
    static let expectedVendorName = "Telink"
    static let expectedDeviceRelease = 0x0105
    static let watchdogSeconds = 10
    static let recoveryWaitSeconds = 18

    static func connection(published: [ResetIdentity], present: [ResetIdentity]?, initial: Bool,
                           recover: Bool) -> ConnectionDecision {
        if published.isEmpty || (initial && !recover) { return .wait }
        guard published.count == 1, identityRefusal(published[0]) == nil else { return .refuse }
        if recover && (present == nil || present?.isEmpty == true) { return .recheck }
        guard permanentRefusal(published: published, present: present) == nil else { return .refuse }
        return initial ? .recheck : .seize
    }

    static func canRecover(original: ResetIdentity, current: ResetIdentity, present: [ResetIdentity]?,
                           waiting: Bool, attempted: Bool) -> Bool {
        waiting && !attempted && recheckRefusal(current, original: original) == nil
            && permanentRefusal(published: [current], present: present) == nil
    }

    /// Choice among the services already present when the probe starts:
    /// none means nothing to reset, more than one is never chosen from.
    static func selection(presentCount: Int) -> ResetSelection {
        if presentCount <= 0 {
            return .absent
        }
        return presentCount == 1 ? .single : .ambiguous(presentCount)
    }

    /// Refusal reason, or nil when every identity field is readable and
    /// matches exactly, `locationID` and `registryID` included.
    static func identityRefusal(_ identity: ResetIdentity) -> String? {
        guard identity.conformsToHostDevice else {
            return "service does not conform to \(hostDeviceClass)"
        }
        guard let productName = identity.productName else {
            return "\(productNameKey) unreadable"
        }
        guard productName == expectedProductName else {
            return "\(productNameKey) \"\(productName)\" is not \"\(expectedProductName)\""
        }
        guard let vendorName = identity.vendorName else {
            return "\(vendorNameKey) unreadable"
        }
        guard vendorName == expectedVendorName else {
            return "\(vendorNameKey) \"\(vendorName)\" is not \"\(expectedVendorName)\""
        }
        guard let vendorID = identity.vendorID else {
            return "idVendor unreadable"
        }
        guard vendorID == ProbeLayout.vendorID else {
            return "idVendor \(HexCodec.number(vendorID, digits: 4)) is not \(HexCodec.number(ProbeLayout.vendorID, digits: 4))"
        }
        guard let productID = identity.productID else {
            return "idProduct unreadable"
        }
        guard productID == ProbeLayout.productID else {
            return "idProduct \(HexCodec.number(productID, digits: 4)) is not \(HexCodec.number(ProbeLayout.productID, digits: 4))"
        }
        guard let deviceRelease = identity.deviceRelease else {
            return "bcdDevice unreadable"
        }
        guard deviceRelease == expectedDeviceRelease else {
            return "bcdDevice \(HexCodec.number(deviceRelease, digits: 4)) is not \(HexCodec.number(expectedDeviceRelease, digits: 4))"
        }
        guard identity.locationID != nil else {
            return "locationID unreadable"
        }
        guard identity.registryID != nil else {
            return "registryID unreadable"
        }
        return nil
    }

    /// Re-check just before the reset: still the same strict identity,
    /// the same `registryID` and the same `locationID` as the target.
    static func recheckRefusal(_ current: ResetIdentity, original: ResetIdentity) -> String? {
        if let refusal = identityRefusal(current) {
            return refusal
        }
        guard current.registryID == original.registryID else {
            return "registryID changed since the target was chosen"
        }
        guard current.locationID == original.locationID else {
            return "locationID changed since the target was chosen"
        }
        return nil
    }

    /// Refusal reason, or nil when a later publication is the republished
    /// target: strict identity, same `locationID`, different `registryID`.
    /// The old service itself (same `registryID`) is always refused.
    static func republishRefusal(_ candidate: ResetIdentity, original: ResetIdentity) -> String? {
        if let refusal = identityRefusal(candidate) {
            return refusal
        }
        guard let location = candidate.locationID, let originalLocation = original.locationID, location == originalLocation else {
            return "locationID differs from the reset target"
        }
        guard let registry = candidate.registryID, let originalRegistry = original.registryID, registry != originalRegistry else {
            return "same registryID as the reset target (old service, not republished)"
        }
        return nil
    }

    /// Service wait-forever (passive, never resets) connection rule.
    /// `published` is the whole batch delivered by one publish notification;
    /// `present` is a fresh registry snapshot of every same-VID/PID
    /// `IOUSBHostDevice`, or nil when it could not be taken. Nil result only
    /// when exactly one service was published, it carries the strict
    /// identity, and it is the one and only same-pair service present in the
    /// registry (same `registryID`, strict identity there too). Anything
    /// ambiguous or incoherent is refused and nothing is opened.
    static func permanentRefusal(published: [ResetIdentity], present: [ResetIdentity]?) -> String? {
        guard !published.isEmpty else {
            return "no service published"
        }
        guard published.count == 1 else {
            return "\(published.count) services published together, refusing to choose"
        }
        let candidate = published[published.startIndex]
        if let refusal = identityRefusal(candidate) {
            return refusal
        }
        guard let present else {
            return "registry snapshot unavailable"
        }
        guard !present.isEmpty else {
            return "published service absent from the registry snapshot (incoherent)"
        }
        guard present.count == 1 else {
            return "\(present.count) same-VID/PID devices present, refusing to choose"
        }
        let registered = present[present.startIndex]
        guard registered.registryID == candidate.registryID else {
            return "registry snapshot holds another registryID than the publication (incoherent)"
        }
        if let refusal = identityRefusal(registered) {
            return "registry snapshot identity refused: \(refusal)"
        }
        guard registered.locationID == candidate.locationID else {
            return "locationID differs between publication and registry snapshot (incoherent)"
        }
        return nil
    }
}
