enum BuildVariant {
    #if OFFLINE
    static let isOffline = true
    static let displayName = "MacShot"
    #else
    static let isOffline = false
    static let displayName = "MacShot"
    #endif
}
