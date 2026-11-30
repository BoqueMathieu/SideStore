//
//  AutoRefreshView.swift
//  SideStore
//
//  Auto-refresh interval, background refresh diagnostics, refresh history,
//  and an external backup folder that survives SideStore being deleted.
//

import SwiftUI
import UIKit
import CoreData
import UniformTypeIdentifiers
import UserNotifications

// MARK: - Settings

enum AutoRefreshSettings
{
    static let defaultIntervalDays = 5
    static let intervalRange = 1...6
    
    // Apps expiring within this window are always refreshed, whatever the interval.
    static let expirationSafetyInterval: TimeInterval = 36 * 60 * 60
    
    private static let intervalDaysKey = "autoRefreshIntervalDays"
    private static let lastBackgroundWakeKey = "autoRefreshLastBackgroundWake"
    
    static var intervalDays: Int {
        get {
            let value = UserDefaults.standard.integer(forKey: intervalDaysKey)
            guard value > 0 else { return defaultIntervalDays }
            return min(max(value, intervalRange.lowerBound), intervalRange.upperBound)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: intervalDaysKey)
        }
    }
    
    static var refreshCutoffDate: Date {
        return Date().addingTimeInterval(-Double(intervalDays) * 24 * 60 * 60)
    }
    
    static var expirationSafetyDate: Date {
        return Date().addingTimeInterval(expirationSafetyInterval)
    }
    
    static var lastBackgroundWake: Date? {
        return UserDefaults.standard.object(forKey: lastBackgroundWakeKey) as? Date
    }
    
    static func recordBackgroundWake()
    {
        UserDefaults.standard.set(Date(), forKey: lastBackgroundWakeKey)
    }
    
    static func isDue(refreshedDate: Date, expirationDate: Date) -> Bool
    {
        return refreshedDate < refreshCutoffDate || expirationDate < expirationSafetyDate
    }
    
    static func nextDueDate(refreshedDate: Date, expirationDate: Date) -> Date
    {
        let byInterval = refreshedDate.addingTimeInterval(Double(intervalDays) * 24 * 60 * 60)
        let byExpiration = expirationDate.addingTimeInterval(-expirationSafetyInterval)
        return min(byInterval, byExpiration)
    }
    
    private static let lastIdleWakeKey = "autoRefreshLastIdleWake"
    
    /// Summary of the last background wake where no app was due (not an error, so it is not logged as a failed refresh).
    static var lastIdleWake: String? {
        return UserDefaults.standard.string(forKey: lastIdleWakeKey)
    }
    
    static func recordIdleWake(_ summary: String?)
    {
        UserDefaults.standard.set(summary, forKey: lastIdleWakeKey)
    }
}

// MARK: - External backup folder

/// Mirrors SideStore's app backups (Backups/<bundle ID>) into a folder chosen by the user
/// (e.g. Files › On My iPhone, a USB drive...), so they are not lost when SideStore is deleted.
enum BackupMirror
{
    struct ImportTarget
    {
        let name: String
        let bundleIdentifier: String
        let resignedBundleIdentifier: String
    }
    
    private static let bookmarkKey = "backupMirrorFolderBookmark"
    private static let lastSyncKey = "backupMirrorLastSync"
    private static let lastErrorKey = "backupMirrorLastError"
    private static let syncedDatesKey = "backupMirrorSyncedDates"
    private static let queue = DispatchQueue(label: "io.sidestore.BackupMirror", qos: .utility)
    
    static var isConfigured: Bool {
        return UserDefaults.standard.data(forKey: bookmarkKey) != nil
    }
    
    static var lastSync: Date? {
        return UserDefaults.standard.object(forKey: lastSyncKey) as? Date
    }
    
    static var lastError: String? {
        return UserDefaults.standard.string(forKey: lastErrorKey)
    }
    
    static func setFolder(_ url: URL) throws
    {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
        
        let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        UserDefaults.standard.set(bookmark, forKey: bookmarkKey)
        
        for key in [syncedDatesKey, lastSyncKey, lastErrorKey]
        {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
    
    static func clearFolder()
    {
        for key in [bookmarkKey, syncedDatesKey, lastSyncKey, lastErrorKey]
        {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
    
    static func resolveFolder() -> URL?
    {
        guard let bookmark = UserDefaults.standard.data(forKey: bookmarkKey) else { return nil }
        
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &isStale) else { return nil }
        
        if isStale
        {
            let didAccess = url.startAccessingSecurityScopedResource()
            defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
            
            if let refreshedBookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            {
                UserDefaults.standard.set(refreshedBookmark, forKey: bookmarkKey)
            }
        }
        
        return url
    }
    
    static func syncInBackground()
    {
        guard self.isConfigured else { return }
        
        queue.async {
            _ = try? BackupMirror.performSync(force: false)
        }
    }
    
    static func sync(force: Bool, completion: @escaping (Result<Int, Error>) -> Void)
    {
        queue.async {
            completion(Result { try BackupMirror.performSync(force: force) })
        }
    }
    
    static func importBackups(for apps: [ImportTarget], completion: @escaping (Result<[String], Error>) -> Void)
    {
        queue.async {
            completion(Result { try BackupMirror.performImport(for: apps) })
        }
    }
    
    private static func performSync(force: Bool) throws -> Int
    {
        guard let folder = resolveFolder() else { throw CocoaError(.fileNoSuchFile) }
        
        let fileManager = FileManager.default
        guard let backupsDirectory = fileManager.appBackupsDirectory, fileManager.fileExists(atPath: backupsDirectory.path) else {
            UserDefaults.standard.set(Date(), forKey: lastSyncKey)
            UserDefaults.standard.removeObject(forKey: lastErrorKey)
            return 0
        }
        
        let didAccess = folder.startAccessingSecurityScopedResource()
        defer { if didAccess { folder.stopAccessingSecurityScopedResource() } }
        
        do
        {
            var syncedDates = (UserDefaults.standard.dictionary(forKey: syncedDatesKey) as? [String: Date]) ?? [:]
            var copiedCount = 0
            
            let resourceKeys: [URLResourceKey] = [.contentModificationDateKey, .isDirectoryKey]
            let items = try fileManager.contentsOfDirectory(at: backupsDirectory, includingPropertiesForKeys: resourceKeys, options: [.skipsHiddenFiles])
            
            for item in items where item.lastPathComponent != "Temp"
            {
                let values = try? item.resourceValues(forKeys: Set(resourceKeys))
                guard values?.isDirectory == true else { continue }
                
                let name = item.lastPathComponent
                let modificationDate = values?.contentModificationDate ?? Date()
                let destinationURL = folder.appendingPathComponent(name, isDirectory: true)
                
                if !force, let syncedDate = syncedDates[name], syncedDate >= modificationDate, fileManager.fileExists(atPath: destinationURL.path)
                {
                    continue
                }
                
                try replaceDirectory(at: destinationURL, withCopyOf: item)
                syncedDates[name] = modificationDate
                copiedCount += 1
            }
            
            UserDefaults.standard.set(syncedDates, forKey: syncedDatesKey)
            UserDefaults.standard.set(Date(), forKey: lastSyncKey)
            UserDefaults.standard.removeObject(forKey: lastErrorKey)
            
            return copiedCount
        }
        catch
        {
            UserDefaults.standard.set(error.localizedDescription, forKey: lastErrorKey)
            throw error
        }
    }
    
    private static func performImport(for apps: [ImportTarget]) throws -> [String]
    {
        guard let folder = resolveFolder() else { throw CocoaError(.fileNoSuchFile) }
        
        let fileManager = FileManager.default
        guard let backupsDirectory = fileManager.appBackupsDirectory else { throw CocoaError(.fileNoSuchFile) }
        
        let didAccess = folder.startAccessingSecurityScopedResource()
        defer { if didAccess { folder.stopAccessingSecurityScopedResource() } }
        
        try fileManager.createDirectory(at: backupsDirectory, withIntermediateDirectories: true, attributes: nil)
        
        let names = try fileManager.contentsOfDirectory(atPath: folder.path).filter { !$0.hasSuffix(".bak") && !$0.hasSuffix(".partial") && !$0.hasPrefix(".") }
        
        var importedApps: [String] = []
        for app in apps
        {
            // Same signed bundle ID first, otherwise the same app signed with another team ID ("<bundle ID>.<TEAMID>").
            let matchingName = names.first(where: { $0 == app.resignedBundleIdentifier }) ?? names.first(where: { name in
                guard name.hasPrefix(app.bundleIdentifier + ".") else { return name == app.bundleIdentifier }
                return !name.dropFirst(app.bundleIdentifier.count + 1).contains(".")
            })
            
            guard let name = matchingName else { continue }
            
            let sourceURL = folder.appendingPathComponent(name, isDirectory: true)
            let destinationURL = backupsDirectory.appendingPathComponent(app.resignedBundleIdentifier, isDirectory: true)
            try replaceDirectory(at: destinationURL, withCopyOf: sourceURL)
            
            importedApps.append(app.name)
        }
        
        return importedApps
    }
    
    private static func replaceDirectory(at destinationURL: URL, withCopyOf sourceURL: URL) throws
    {
        // Copy next to the destination first so an interrupted copy never destroys the previous copy.
        let fileManager = FileManager.default
        let partialURL = destinationURL.deletingLastPathComponent().appendingPathComponent(destinationURL.lastPathComponent + ".partial", isDirectory: true)
        
        if fileManager.fileExists(atPath: partialURL.path)
        {
            try fileManager.removeItem(at: partialURL)
        }
        
        try fileManager.copyItem(at: sourceURL, to: partialURL)
        
        if fileManager.fileExists(atPath: destinationURL.path)
        {
            try fileManager.removeItem(at: destinationURL)
        }
        
        try fileManager.moveItem(at: partialURL, to: destinationURL)
    }
}

// MARK: - View Model

struct AutoRefreshCheck: Identifiable
{
    enum Status
    {
        case ok
        case warning
        case error
        case unknown
    }
    
    let id: String
    let title: String
    let detail: String
    let status: Status
}

struct AutoRefreshAppRow: Identifiable
{
    var id: String { resignedBundleIdentifier }
    
    let name: String
    let bundleIdentifier: String
    let resignedBundleIdentifier: String
    let refreshedDate: Date
    let expirationDate: Date
    let backupDate: Date?
    let isActive: Bool
    let exclusionReason: String?
    
    var isDue: Bool { exclusionReason == nil }
}

struct AutoRefreshAttemptRow: Identifiable
{
    let id: NSManagedObjectID
    let date: Date
    let isSuccess: Bool
    let errorDescription: String?
    
    // Older builds logged "nothing due" wakes as failures.
    var isNothingToDo: Bool {
        return !isSuccess && (errorDescription?.localizedCaseInsensitiveContains("no active sideloaded apps") ?? false)
    }
}

@MainActor
final class AutoRefreshViewModel: ObservableObject
{
    @Published var isEnabled: Bool = UserDefaults.standard.isBackgroundRefreshEnabled {
        didSet {
            UserDefaults.standard.isBackgroundRefreshEnabled = isEnabled
            Task { await self.reloadChecks() }
        }
    }
    
    @Published var intervalDays: Int = AutoRefreshSettings.intervalDays {
        didSet {
            AutoRefreshSettings.intervalDays = intervalDays
            self.reloadApps()
        }
    }
    
    @Published var checks: [AutoRefreshCheck] = []
    @Published var isCheckingConnection = false
    @Published var apps: [AutoRefreshAppRow] = []
    @Published var attempts: [AutoRefreshAttemptRow] = []
    @Published var isTesting = false
    @Published var isSyncing = false
    @Published var message: String?
    
    @Published var mirrorFolderName: String?
    @Published var mirrorLastSync: Date?
    @Published var mirrorLastError: String?
    
    var hasProblem: Bool {
        return checks.contains { $0.status == .error || $0.status == .warning }
    }
    
    func reload()
    {
        self.reloadApps()
        self.reloadAttempts()
        self.reloadMirror()
        Task { await self.reloadChecks() }
    }
    
    func reloadApps()
    {
        let context = DatabaseManager.shared.viewContext
        let candidates = InstalledApp.autoRefreshCandidates(in: context)
        
        self.apps = candidates.map { candidate in
            let app = candidate.app
            let backupURL = FileManager.default.backupDirectoryURL(for: app)
            let backupDate = backupURL.flatMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
            
            return AutoRefreshAppRow(name: app.name,
                                     bundleIdentifier: app.bundleIdentifier,
                                     resignedBundleIdentifier: app.resignedBundleIdentifier,
                                     refreshedDate: app.refreshedDate,
                                     expirationDate: app.expirationDate,
                                     backupDate: backupDate,
                                     isActive: app.isActive,
                                     exclusionReason: candidate.exclusionReason)
        }
    }
    
    func reloadAttempts()
    {
        let fetchRequest = RefreshAttempt.fetchRequest() as NSFetchRequest<RefreshAttempt>
        fetchRequest.sortDescriptors = [NSSortDescriptor(keyPath: \RefreshAttempt.date, ascending: false)]
        fetchRequest.fetchLimit = 30
        
        let results = (try? DatabaseManager.shared.viewContext.fetch(fetchRequest)) ?? []
        self.attempts = results.map { AutoRefreshAttemptRow(id: $0.objectID, date: $0.date, isSuccess: $0.isSuccess, errorDescription: $0.errorDescription) }
    }
    
    func reloadMirror()
    {
        self.mirrorFolderName = BackupMirror.resolveFolder()?.lastPathComponent
        self.mirrorLastSync = BackupMirror.lastSync
        self.mirrorLastError = BackupMirror.lastError
    }
    
    func reloadChecks() async
    {
        var checks: [AutoRefreshCheck] = []
        
        checks.append(AutoRefreshCheck(id: "enabled",
                                       title: "Auto-refresh dans SideStore",
                                       detail: self.isEnabled ? "Activé" : "Désactivé : activez l'interrupteur ci-dessus.",
                                       status: self.isEnabled ? .ok : .error))
        
        #if !os(tvOS)
        switch UIApplication.shared.backgroundRefreshStatus
        {
        case .available:
            checks.append(AutoRefreshCheck(id: "backgroundRefresh", title: "Actualisation en arrière-plan (iOS)", detail: "Autorisée", status: .ok))
        case .denied:
            checks.append(AutoRefreshCheck(id: "backgroundRefresh", title: "Actualisation en arrière-plan (iOS)", detail: "Refusée : Réglages iOS › Général › Actualisation en arrière-plan, activez-la puis activez SideStore.", status: .error))
        case .restricted:
            checks.append(AutoRefreshCheck(id: "backgroundRefresh", title: "Actualisation en arrière-plan (iOS)", detail: "Restreinte (Temps d'écran ou profil de gestion).", status: .error))
        @unknown default:
            checks.append(AutoRefreshCheck(id: "backgroundRefresh", title: "Actualisation en arrière-plan (iOS)", detail: "État inconnu", status: .unknown))
        }
        #endif
        
        let isLowPowerModeEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
        checks.append(AutoRefreshCheck(id: "lowPower",
                                       title: "Mode économie d'énergie",
                                       detail: isLowPowerModeEnabled ? "Activé : iOS suspend les tâches en arrière-plan." : "Désactivé",
                                       status: isLowPowerModeEnabled ? .warning : .ok))
        
        let backgroundModes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        let supportsBackgroundFetch = backgroundModes.contains("fetch")
        checks.append(AutoRefreshCheck(id: "backgroundModes",
                                       title: "Capacité « fetch » de l'app",
                                       detail: supportsBackgroundFetch ? "Présente" : "Absente de l'Info.plist",
                                       status: supportsBackgroundFetch ? .ok : .error))
        
        let isSignedIn = AuthManager.shared.currentAppleID != nil
        checks.append(AutoRefreshCheck(id: "account",
                                       title: "Compte Apple dans SideStore",
                                       detail: isSignedIn ? "Connecté" : "Non connecté : Réglages SideStore › Sign in.",
                                       status: isSignedIn ? .ok : .error))
        
        if let lastWake = AutoRefreshSettings.lastBackgroundWake
        {
            let formatter = RelativeDateTimeFormatter()
            let isRecent = Date().timeIntervalSince(lastWake) < 48 * 60 * 60
            var detail = formatter.localizedString(for: lastWake, relativeTo: Date()) + (isRecent ? "" : " : ouvrez SideStore plus souvent et ne le fermez pas depuis le sélecteur d'apps.")
            if let idle = AutoRefreshSettings.lastIdleWake
            {
                detail += "\n" + idle
            }
            checks.append(AutoRefreshCheck(id: "lastWake",
                                           title: "Dernier réveil par iOS",
                                           detail: detail,
                                           status: isRecent ? .ok : .warning))
        }
        else
        {
            checks.append(AutoRefreshCheck(id: "lastWake",
                                           title: "Dernier réveil par iOS",
                                           detail: "Jamais enregistré pour l'instant (normal juste après l'installation). Laissez SideStore en arrière-plan, iOS le réveillera de lui-même.",
                                           status: .unknown))
        }
        
        let expiringSoon = self.apps.filter { $0.isActive && $0.expirationDate < Date().addingTimeInterval(24 * 60 * 60) }
        checks.append(AutoRefreshCheck(id: "expiration",
                                       title: "Expiration des apps",
                                       detail: expiringSoon.isEmpty ? "Aucune app n'expire dans les 24 h" : "Expire bientôt : " + expiringSoon.map { $0.name }.joined(separator: ", ") + ". Rafraîchissez-la manuellement (My Apps › Refresh All).",
                                       status: expiringSoon.isEmpty ? .ok : .error))
        
        let inactiveApps = self.apps.filter { !$0.isActive }
        checks.append(AutoRefreshCheck(id: "inactive",
                                       title: "Apps marquées inactives",
                                       detail: inactiveApps.isEmpty ? "Aucune : toutes les apps sont suivies par l'auto-refresh" : inactiveApps.map { $0.name }.joined(separator: ", ") + " : jamais rafraîchies. My Apps › appui long › Activer, ou activez « Disable App Limit » (Lara / SparseBox).",
                                       status: inactiveApps.isEmpty ? .ok : .error))
        
        let dueApps = self.apps.filter { $0.isDue }
        checks.append(AutoRefreshCheck(id: "due",
                                       title: "Apps rafraîchies au prochain réveil",
                                       detail: dueApps.isEmpty ? "Aucune pour l'instant (voir la raison sous chaque app)" : dueApps.map { $0.name }.joined(separator: ", "),
                                       status: .ok))
        
        checks.append(AutoRefreshCheck(id: "backupFolder",
                                       title: "Dossier de sauvegarde externe",
                                       detail: BackupMirror.isConfigured ? "Configuré" : "Non configuré : vos sauvegardes disparaîtront si SideStore est supprimé.",
                                       status: BackupMirror.isConfigured ? .ok : .warning))
        
        let notificationSettings = await UNUserNotificationCenter.current().notificationSettings()
        switch notificationSettings.authorizationStatus
        {
        case .authorized, .provisional, .ephemeral:
            checks.append(AutoRefreshCheck(id: "notifications", title: "Notifications", detail: "Autorisées (résultat de chaque refresh notifié)", status: .ok))
        case .denied:
            checks.append(AutoRefreshCheck(id: "notifications", title: "Notifications", detail: "Refusées : vous ne serez pas prévenu du résultat des refresh.", status: .warning))
        default:
            checks.append(AutoRefreshCheck(id: "notifications", title: "Notifications", detail: "Pas encore autorisées", status: .unknown))
        }
        
        self.checks = checks
        self.isCheckingConnection = true
        
        let minimuxerResult = await isMinimuxerReady()
        
        switch minimuxerResult
        {
        case .success:
            checks.append(AutoRefreshCheck(id: "vpn", title: "VPN local + fichier de pairing", detail: "Prêts", status: .ok))
        case .failure(let error):
            checks.append(AutoRefreshCheck(id: "vpn",
                                           title: "VPN local + fichier de pairing",
                                           detail: "Non prêts (\(error.localizedDescription)). Le refresh en arrière-plan échoue si LocalDevVPN / StosVPN n'est pas connecté.",
                                           status: .error))
        }
        
        self.checks = checks
        self.isCheckingConnection = false
    }
    
    func testNow()
    {
        guard !self.isTesting else { return }
        
        let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        let installedApps = context.performAndWait { InstalledApp.fetchAppsDueForAutoRefresh(in: context) }
        
        guard !installedApps.isEmpty else {
            let reasons = self.apps.compactMap { app in app.exclusionReason.map { "• \(app.name) : \($0)" } }
            self.message = "Aucune app à rafraîchir.\n" + reasons.joined(separator: "\n")
            return
        }
        
        self.isTesting = true
        
        do
        {
            _ = try AppManager.shared.backgroundRefresh(installedApps, presentsNotifications: true) { result in
                let text: String
                do
                {
                    let results = try result.get()
                    let failures = results.values.compactMap { appResult -> String? in
                        guard case .failure(let error) = appResult else { return nil }
                        return error.localizedDescription
                    }
                    
                    text = failures.isEmpty ? "Succès : \(results.count) app(s) rafraîchie(s)." : "Échec : " + failures.joined(separator: "\n")
                }
                catch
                {
                    text = "Échec : \(error.localizedDescription)"
                }
                
                Task { @MainActor in
                    self.isTesting = false
                    self.message = text
                    self.reload()
                }
            }
        }
        catch
        {
            self.isTesting = false
            self.message = "Échec : \(error.localizedDescription)"
        }
    }
    
    func diagnosticReport() -> String
    {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        
        var lines: [String] = []
        lines.append("SideStore auto-refresh — " + formatter.string(from: Date()))
        lines.append("Refresh en arrière-plan : \(self.isEnabled ? "activé" : "désactivé") · intervalle : \(self.intervalDays) j")
        lines.append("App limit désactivée : \(UserDefaults.standard.isAppLimitDisabled) · limite : \(UserDefaults.standard.activeAppsLimit.map { "\($0)" } ?? "aucune")")
        lines.append("")
        lines.append("Conditions :")
        for check in self.checks
        {
            lines.append("- [\(check.status)] \(check.title) : \(check.detail)")
        }
        lines.append("")
        lines.append("Apps :")
        for app in self.apps
        {
            lines.append("- \(app.name) (\(app.bundleIdentifier)) actif=\(app.isActive) refresh=\(formatter.string(from: app.refreshedDate)) expire=\(formatter.string(from: app.expirationDate))")
            lines.append("  → " + (app.exclusionReason ?? "sera rafraîchie au prochain réveil"))
        }
        lines.append("")
        lines.append("Historique :")
        for attempt in self.attempts.prefix(10)
        {
            let state = attempt.isSuccess ? "succès" : (attempt.isNothingToDo ? "rien à faire" : "échec")
            lines.append("- " + formatter.string(from: attempt.date) + " " + state + (attempt.errorDescription.map { " : \($0)" } ?? ""))
        }
        return lines.joined(separator: "\n")
    }
    
    func setMirrorFolder(_ url: URL)
    {
        do
        {
            try BackupMirror.setFolder(url)
            self.reloadMirror()
            self.syncMirror(force: true)
        }
        catch
        {
            self.message = "Impossible d'utiliser ce dossier : \(error.localizedDescription)"
        }
    }
    
    func clearMirrorFolder()
    {
        BackupMirror.clearFolder()
        self.reload()
    }
    
    func syncMirror(force: Bool)
    {
        self.isSyncing = true
        
        BackupMirror.sync(force: force) { result in
            let text: String
            switch result
            {
            case .success(let count): text = count == 0 ? "Sauvegardes déjà à jour (ou aucune sauvegarde à copier)." : "\(count) sauvegarde(s) copiée(s) dans le dossier externe."
            case .failure(let error): text = "Échec de la copie : \(error.localizedDescription)"
            }
            
            Task { @MainActor in
                self.isSyncing = false
                self.message = text
                self.reloadMirror()
                await self.reloadChecks()
            }
        }
    }
    
    func importFromMirror()
    {
        let targets = self.apps.map { BackupMirror.ImportTarget(name: $0.name, bundleIdentifier: $0.bundleIdentifier, resignedBundleIdentifier: $0.resignedBundleIdentifier) }
        self.isSyncing = true
        
        BackupMirror.importBackups(for: targets) { result in
            let text: String
            switch result
            {
            case .success(let names) where names.isEmpty: text = "Aucune sauvegarde du dossier ne correspond aux apps installées."
            case .success(let names): text = "Sauvegarde importée pour : " + names.joined(separator: ", ") + ".\n\nPour remettre les données dans l'app : My Apps › appui long sur l'app › Restore Backup."
            case .failure(let error): text = "Échec de l'import : \(error.localizedDescription)"
            }
            
            Task { @MainActor in
                self.isSyncing = false
                self.message = text
                self.reloadApps()
            }
        }
    }
}

// MARK: - View

struct AutoRefreshView: View
{
    @StateObject private var viewModel = AutoRefreshViewModel()
    @State private var showingFolderPicker = false
    @State private var showingImportConfirmation = false
    
    private static let dateFormatter: DateFormatter = {
        let dateFormatter = DateFormatter()
        dateFormatter.dateStyle = .short
        dateFormatter.timeStyle = .short
        return dateFormatter
    }()
    
    var body: some View {
        Form {
            SwiftUI.Section(header: Text("Rafraîchissement automatique"),
                            footer: Text("iOS choisit le moment où SideStore est réveillé en arrière-plan. À chaque réveil, les apps rafraîchies il y a plus de \(viewModel.intervalDays) jour(s) sont rafraîchies, ainsi que celles qui expirent dans moins de 36 h.")) {
                Toggle("Refresh en arrière-plan", isOn: $viewModel.isEnabled)
                
                Stepper(value: $viewModel.intervalDays, in: AutoRefreshSettings.intervalRange) {
                    HStack {
                        Text("Rafraîchir tous les")
                        Spacer()
                        Text("\(viewModel.intervalDays) j")
                            .foregroundColor(.secondary)
                    }
                }
                
                SwiftUI.Button(action: { viewModel.testNow() }) {
                    HStack {
                        Text("Tester maintenant")
                        Spacer()
                        if viewModel.isTesting
                        {
                            ProgressView()
                        }
                    }
                }
                .disabled(viewModel.isTesting)
            }
            
            SwiftUI.Section(header: Text("Diagnostic des conditions")) {
                if !viewModel.checks.isEmpty
                {
                    HStack {
                        Image(systemName: viewModel.hasProblem ? "exclamationmark.triangle.fill" : "checkmark.seal.fill")
                            .foregroundColor(viewModel.hasProblem ? .orange : .green)
                        Text(viewModel.hasProblem ? "Certaines conditions ne sont pas réunies" : "Toutes les conditions sont réunies")
                            .bold()
                    }
                }
                
                ForEach(viewModel.checks) { check in
                    AutoRefreshCheckRow(check: check)
                }
                
                if viewModel.isCheckingConnection
                {
                    HStack {
                        ProgressView()
                        Text("Vérification du VPN et du pairing…")
                            .foregroundColor(.secondary)
                    }
                }
                
                SwiftUI.Button("Revérifier") {
                    viewModel.reload()
                }
            }
            
            SwiftUI.Section(header: Text("Apps"),
                            footer: Text("Sous chaque app : pourquoi elle sera ou ne sera pas rafraîchie au prochain réveil d'iOS.")) {
                if viewModel.apps.isEmpty
                {
                    Text("Aucune app installée par SideStore")
                        .foregroundColor(.secondary)
                }
                
                ForEach(viewModel.apps) { app in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(app.name)
                                .bold()
                            Spacer()
                            if app.isDue
                            {
                                Text("À rafraîchir")
                                    .font(.caption)
                                    .foregroundColor(.orange)
                            }
                            else if !app.isActive
                            {
                                Text("Inactive")
                                    .font(.caption)
                                    .foregroundColor(.red)
                            }
                        }
                        
                        Text(app.exclusionReason ?? "Sera rafraîchie au prochain réveil par iOS.")
                            .font(.caption)
                            .foregroundColor(app.isActive ? (app.isDue ? Color.green : Color.secondary) : Color.red)
                        
                        Text("Dernier refresh : " + Self.dateFormatter.string(from: app.refreshedDate))
                            .font(.caption)
                            .foregroundColor(.secondary)
                        
                        Text("Expire le : " + Self.dateFormatter.string(from: app.expirationDate))
                            .font(.caption)
                            .foregroundColor(.secondary)
                        
                        Text(app.backupDate.map { "Dernière sauvegarde : " + Self.dateFormatter.string(from: $0) } ?? "Aucune sauvegarde (My Apps › appui long › Back Up)")
                            .font(.caption)
                            .foregroundColor(app.backupDate == nil ? .orange : .secondary)
                    }
                    .padding(.vertical, 2)
                }
            }
            
            SwiftUI.Section(header: Text("Historique des refresh en arrière-plan")) {
                if viewModel.attempts.isEmpty
                {
                    Text("Aucune tentative enregistrée pour l'instant.")
                        .foregroundColor(.secondary)
                }
                
                ForEach(viewModel.attempts) { attempt in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Image(systemName: attempt.isSuccess ? "checkmark.circle.fill" : (attempt.isNothingToDo ? "moon.zzz.fill" : "xmark.octagon.fill"))
                                .foregroundColor(attempt.isSuccess ? Color.green : (attempt.isNothingToDo ? Color.secondary : Color.red))
                            Text(attempt.isSuccess ? "Succès" : (attempt.isNothingToDo ? "Rien à rafraîchir" : "Échec"))
                            Spacer()
                            Text(Self.dateFormatter.string(from: attempt.date))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        
                        if let errorDescription = attempt.errorDescription, !attempt.isNothingToDo
                        {
                            Text(errorDescription)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                
                SwiftUI.Button("Copier le diagnostic complet") {
                    UIPasteboard.general.string = viewModel.diagnosticReport()
                    viewModel.message = "Diagnostic copié : collez-le dans le chat."
                }
            }
            
            SwiftUI.Section(header: Text("Sauvegardes hors de SideStore (sans iCloud)"),
                            footer: Text("Les sauvegardes (My Apps › appui long › Back Up) sont stockées dans SideStore et disparaissent si SideStore est supprimé. Choisissez un dossier, par exemple Fichiers › Sur mon iPhone › « Sauvegardes SideStore » ou une clé USB : chaque sauvegarde y est recopiée automatiquement. Après une réinstallation, choisissez à nouveau ce dossier puis « Importer ».")) {
                if let folderName = viewModel.mirrorFolderName
                {
                    HStack {
                        Text("Dossier")
                        Spacer()
                        Text(folderName)
                            .foregroundColor(.secondary)
                    }
                    
                    HStack {
                        Text("Dernière copie")
                        Spacer()
                        Text(viewModel.mirrorLastSync.map { Self.dateFormatter.string(from: $0) } ?? "Jamais")
                            .foregroundColor(.secondary)
                    }
                    
                    if let lastError = viewModel.mirrorLastError
                    {
                        Text(lastError)
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                    
                    SwiftUI.Button("Copier les sauvegardes maintenant") {
                        viewModel.syncMirror(force: true)
                    }
                    .disabled(viewModel.isSyncing)
                    
                    SwiftUI.Button("Importer les sauvegardes de ce dossier") {
                        showingImportConfirmation = true
                    }
                    .disabled(viewModel.isSyncing)
                    
                    SwiftUI.Button("Changer de dossier") {
                        showingFolderPicker = true
                    }
                    
                    SwiftUI.Button("Ne plus utiliser ce dossier", role: .destructive) {
                        viewModel.clearMirrorFolder()
                    }
                }
                else
                {
                    SwiftUI.Button("Choisir un dossier de sauvegarde…") {
                        showingFolderPicker = true
                    }
                }
            }
        }
        .onAppear {
            viewModel.reload()
        }
        .sheet(isPresented: $showingFolderPicker) {
            DocumentPickerView(contentTypes: [.folder]) { url in
                showingFolderPicker = false
                guard let url = url else { return }
                viewModel.setMirrorFolder(url)
            }
        }
        .confirmationDialog("Importer les sauvegardes ?", isPresented: $showingImportConfirmation, titleVisibility: .visible) {
            SwiftUI.Button("Importer", role: .destructive) {
                viewModel.importFromMirror()
            }
            SwiftUI.Button("Annuler", role: .cancel) {}
        } message: {
            Text("Les sauvegardes du dossier remplaceront celles actuellement stockées dans SideStore pour les mêmes apps.")
        }
        .alert("Auto-Refresh", isPresented: Binding(get: { viewModel.message != nil }, set: { if !$0 { viewModel.message = nil } })) {
            SwiftUI.Button("OK", role: .cancel) {}
        } message: {
            Text(viewModel.message ?? "")
        }
    }
}

private struct AutoRefreshCheckRow: View
{
    let check: AutoRefreshCheck
    
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: self.iconName)
                .foregroundColor(self.iconColor)
                .frame(width: 22)
            
            VStack(alignment: .leading, spacing: 2) {
                Text(check.title)
                Text(check.detail)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
    
    private var iconName: String {
        switch check.status
        {
        case .ok: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        case .unknown: return "questionmark.circle"
        }
    }
    
    private var iconColor: Color {
        switch check.status
        {
        case .ok: return .green
        case .warning: return .orange
        case .error: return .red
        case .unknown: return .gray
        }
    }
}
