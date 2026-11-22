/// Names of the app's on-disk and Keychain storage in one place. The `legacy` values are what
/// the app used under its former name before the rename; they are read only to migrate old data.
public enum StorageNames {
    public static let folderName = "Hostdeck"
    public static let legacyFolderName = "Harbor"
    public static let keychainService = "io.github.avp1975.hostdeck"
    public static let legacyKeychainService = "dev.local.harbor"
}
