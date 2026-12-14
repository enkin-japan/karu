import Foundation

/// The three UI languages Karu ships. `rawValue` is the tag stored in
/// UserDefaults (`app.language`); the BCP-47 form `zh-Hans` is used for Chinese.
public enum AppLanguage: String, CaseIterable, Sendable {
    case en
    case zhHans = "zh-Hans"
    case ja

    /// Native name of the language, shown verbatim in the language picker.
    /// Deliberately *not* translated (proper nouns), so a user who cannot read
    /// the current UI language can still find their own.
    public var displayName: String {
        switch self {
        case .en: return "English"
        case .zhHans: return "简体中文"
        case .ja: return "日本語"
        }
    }
}

/// Every user-facing UI string, keyed. `CaseIterable` powers the completeness
/// test that guards against a missing translation in any of the three tables.
public enum L10nKey: String, CaseIterable, Sendable {
    case settingsImported, settingsExported
    case settingsExport, settingsImport, settingsImportAction, settingsImportConfirm, settingsInvalid, settingsVersion, settingsInvalidValue, fileDefaultsTitle, fileDefaultsSearch, fileDefaultsFormat, fileDefaultsCurrent, fileDefaultsApply, fileDefaultsRefresh, fileDefaultsInstalledOnly, fileDefaultsNotChanged, fileDefaultsUnknown, fileDefaultsHelp, fileDefaultsWorking, fileDefaultsResult

    // Language list preferences (T16.2).
    case languageListTitle, languageListHelp, languageListShowAll

    // Project folders and the cross-file index (M17 T17.12).
    case projectFoldersTitle, projectFoldersHelp, projectFoldersAdd, projectFoldersRemove, projectFoldersClear
    case projectFoldersEmpty, projectFoldersColumnFolder, projectFoldersColumnFiles, projectFoldersColumnDisk
    case projectFoldersColumnStatus, projectFoldersLimitNotice
    case projectFolderStateIndexing, projectFolderStateUpToDate, projectFolderStateOverLimit
    case projectFolderStateUnreadable, projectFolderStatePaused

    // Run current buffer (T16.3b): menu / toolbar, output panel, status lines,
    // failure messages and the Run settings sub-window.
    case menuRun, menuRunCode, menuRunStop, menuRunShowOutput, menuRunHideOutput
    case runOutputTitle, runClear, runCopy, runRerun, runCloseOutput, runEOF, runEOFTooltip, runInputPlaceholder
    case runPreparing, runOutputTruncated
    case runStatusRunning, runStatusExited, runStatusStopped, runStatusFailed, runStatusTruncated
    case runExited, runSignaled, runCompileFailed, runCompileSignaled, runStopped, runCancelled
    case runFailUnrecognized, runFailNotExecutable, runFailPlainText, runFailToolNotFound
    case runFailToolchainNotInstalled, runFailCustomInvalid, runFailCustomEmpty, runFailDeveloperTools
    case runFailJava, runFailWorkspace, runFailLaunch
    case runSettingsTitle, runSettingsHelp, runSourceAuto, runSourceManaged, runSourceSystem, runSourceCustom
    case runChoose, runDetect, runDetecting, runPathPlaceholder, runCFlags, runCppFlags, runFlagsPlaceholder
    case runNotDetected, runSourceLabel
    case runOriginCustom, runOriginManaged, runOriginLogin, runOriginSystem, runOriginFixed
    // Karu-managed toolchains in Settings › Run (T16.5).
    case runToolchainNotInstalled, runToolchainInstalled, runToolchainInstalledSize
    case runToolchainDownloading, runToolchainVerifying, runToolchainExtracting, runToolchainUninstalling
    case runToolchainFailed, runToolchainProvidedBy
    case runToolchainInstall, runToolchainUpdate, runToolchainCancel, runToolchainUninstall
    case runToolchainUninstallTitle, runToolchainUninstallInfo
    case runToolchainErrorNetwork, runToolchainErrorHTTP, runToolchainErrorInsecure, runToolchainErrorChecksum
    case runToolchainErrorExtract, runToolchainErrorMissing, runToolchainErrorFilesystem, runToolchainErrorCancelled
    case runCLTChecking, runCLTInstalled, runCLTMissing, runCLTInstall, runRustHint, runRustHintDetail

    case shortcutTitle, shortcutSearch, shortcutCommand, shortcutBinding, shortcutRecord, shortcutClear, shortcutResetAll, shortcutSequence, shortcutHelp, shortcutNone, shortcutRecordingHelp, shortcutSecondKey, shortcutSaved, shortcutConflict, shortcutResetConfirm, shortcutCancel, shortcutInsertBelow, shortcutTodo, shortcutCheck, shortcutPin

    // App menu (carry the app name per macOS convention).
    case appAbout, appCheckForUpdates, appSettings, appHide, appQuit
    // File menu.
    case menuFile, menuNew, menuOpen, menuClose, menuSave, menuSaveAs
    // Dock icon context menu.
    case dockNewWindow
    // Reopen-with-encoding submenu + its alerts.
    case menuReopenWithEncoding
    case reopenConfirmMessage, reopenConfirmInfo, reopenDiscardButton
    case encodingDecodeFailedTitle, encodingDecodeFailedMessage
    // Edit menu.
    case menuEdit, menuUndo, menuRedo, menuCut, menuCopy, menuPaste, menuSelectAll
    // Find submenu.
    case menuFind, menuFindEllipsis, menuFindAndReplace, menuFindNext, menuFindPrevious, menuUseSelectionForFind
    // Jump-to-symbol navigator.
    case menuJumpToSymbol, symbolFilterPlaceholder, symbolNone
    // Workspace symbols navigator (M17 T17.14, ⌘T): search the project
    // folder's index; disabled states.
    case menuWorkspaceSymbols, workspaceSymbolPlaceholder, workspaceSymbolNone
    case workspaceSymbolNotInFolder, workspaceSymbolIndexOff, workspaceSymbolIndexing
    // Go-to-line panel.
    case menuGoToLine, goToLinePlaceholder
    // Title-bar rename (filename capsule) errors.
    case renameErrorTitle, renameErrorEmpty, renameErrorInvalid, renameErrorExists, renameErrorGeneric
    // Edit menu — comment toggle + line operations.
    case menuToggleComment
    case menuMoveLineUp, menuMoveLineDown, menuCopyLineUp, menuCopyLineDown, menuDeleteLine
    // Edit menu — jump to matching bracket (⌘⇧\).
    case menuJumpToMatchingBracket
    // Edit menu — show completions (M17 T17.6, ⌥⎋ by default) and the
    // completion list's category labels.
    case menuShowCompletions
    case completionKindParameter, completionKindLocal, completionKindMember, completionKindFunction
    case completionKindType, completionKindVariable, completionKindKeyword, completionKindBuiltin
    case completionKindModule, completionKindFile, completionKindWord
    // Format menu.
    case menuFormat, menuFormatDocument
    // Convert-line-endings submenu.
    case menuConvertLineEndings
    // View menu — font zoom.
    case menuView, viewZoomIn, viewZoomOut, viewActualSize
    // View menu — command palette (⌘⇧P).
    case menuCommandPalette, commandPalettePlaceholder, commandPaletteEmpty
    // View menu — code folding (T12.12).
    case menuFoldCurrent, menuUnfoldCurrent, menuFoldAll, menuUnfoldAll
    // Scratchpad (T15.1): panel title + status-bar menu entry.
    case scratchpadTitle, statusScratchpad
    // Scratchpad title-bar buttons (T15.6): to-do cycle + pin, both carrying
    // their key equivalent in the tooltip (the pad has no menu to show it in).
    case scratchpadTodoTooltip, scratchpadPinTooltip
    // Scratchpad load failures (R02): an undecodable file set aside, or a file
    // that could not be read at all (the pad then refuses to open).
    case scratchpadKeptAsideTitle, scratchpadKeptAsideMessage, scratchpadShowInFinder, scratchpadNoticeOK
    case scratchpadLoadFailedTitle, scratchpadLoadFailedMessage
    // Hovering a detected URL (T15.8): the ⌘ modifier is undiscoverable without it.
    case linkOpenTooltip
    // Language menu.
    case menuLanguage, languageAuto
    // Toolbar labels / tooltips.
    case toolbarFeatureModulesTooltip, toolbarSettingsLabel
    case formatAction
    // Find bar.
    case findPlaceholder, replacePlaceholder
    case findRegexTooltip, findCaseTooltip
    case findPrevTooltip, findNextTooltip
    case findReplaceTooltip, findReplaceAll, findReplaceAllTooltip
    case findDone, findDoneTooltip
    case findNoResults, findReplacedCount, findFoundCount, findMatchPosition, findMatchLineTooltip
    case findShowReplace, findHideReplace
    // Search budgets (R03): truncated results and timeouts.
    case findMatchPositionMore, findFoundCountMore, findIncompleteTimedOut, findIncompleteMatchLimit
    case findTimedOut, findTimedOutTooltip, findReplaceTimedOutTooltip
    // Alerts / editor chrome.
    case formatFailedTitle, formatErrorLine
    // Formatting refused at a limit (F7): nesting depth, result size.
    case formatTooDeep, formatTooLarge
    case closeConfirmMessage, closeConfirmInfo
    case dontSave, cancel, untitled
    // iCloud download (opening a not-yet-synced ubiquitous file).
    case downloadingTitle, downloadTimeoutTitle, downloadTimeoutMessage
    // Preferences.
    case prefTitle, prefModules, prefEditor
    case prefIndentWidthLabel, prefInsertSpaces, prefIndentRainbow, prefAutoClosePairs, prefCaretScrollMargin, prefFontSizeLabel
    case prefBracketPairColours
    case prefAutoSaveOnFocusLoss
    case prefLanguageLabel, prefLanguageSystem
    case prefAppearanceLabel, prefAppearanceSystem, prefAppearanceLight, prefAppearanceDark
    // Settings window toolbar tabs and the Code page's module row label.
    case settingsTabGeneral, settingsTabEditing, settingsTabCode, settingsTabRun, settingsTabShortcuts
    case prefModulesLabel
    // Preferences — scratchpad hot-key recorder (T15.1).
    case prefScratchpadHotkeyLabel, prefHotkeyRecording, prefHotkeyReset
    // Preferences — scratchpad font size (independent of the editor's, T15.3).
    case prefScratchpadFontSizeLabel
    // Banner above the editor after a focus-loss auto-save failed (T12.14; a status-bar note before).
    case saveFailedBanner, saveFailedRetry
    // A crash-draft checkpoint could not be written (R05): one status-bar
    // note per run of consecutive failures.
    case draftCheckpointFailed
    // The file changed on disk since it was opened or saved (R01 / F1b): the
    // manual-save question, the auto-save band's conflict mode, and the status
    // notes from the check made when the window becomes key.
    case saveConflictMessage, saveConflictInfo, saveConflictOverwrite
    case saveConflictBanner, saveConflictBannerSave
    case externalChangeReloaded, externalChangeKeptEdits, externalChangeReloadFailed
    // Language suggestions: the band above the editor and the header of the
    // language menus' suggestion section (detection has candidates but no
    // confident answer).
    case languageSuggestionLabel, languageSuggestionOther, languageSuggestionDismiss
    case languageSuggestionAccessibility
    // Transient status-bar notes for crash-draft recovery (T14.11; R07 / D4:
    // a conflicting draft comes back as an untitled copy beside the file).
    case draftRestored, draftRestoredAsUntitled, draftRestoredAsCopy, draftCopyOpenedSeparately
    // Feature-module display names.
    case moduleHighlight, moduleCompletion, moduleFormat, moduleRun
    case moduleTypeInference, moduleCrossFileIndex
    // Status bar.
    case statusLnCol, statusCharOne, statusCharMany
    case statusSelection, statusSelectionSingleLine
}

/// Lightweight, in-code localization: three string tables selected at runtime by
/// a UserDefaults preference, with live switching over a notification.
///
/// Deliberately avoids `.lproj` / `Bundle` localization: SPM resource bundles add
/// build complexity and bundle weight, and cannot switch language without a
/// relaunch. This table-based scheme keeps the bundle at one binary and flips
/// language instantly (ARCHITECTURE.md size red lines).
public enum L10n {
    /// Posted (object: nil) after `set(_:)` so menus / windows can re-pull strings.
    public static let didChangeNotification = Notification.Name("L10nDidChange")

    /// UserDefaults key holding the chosen `AppLanguage.rawValue`. Absent = follow
    /// the system.
    public static let defaultsKey = "app.language"

    /// App name embedded into the App-menu items (About / Hide / Quit). Kept here
    /// so a single literal drives every "%@"-carrying menu title.
    public static let appName = "Karu"

    private static let defaults: UserDefaults = .standard

    // MARK: - Current language

    /// The active language: the stored override, or the mapped system default.
    public static var current: AppLanguage {
        if let raw = defaults.string(forKey: defaultsKey),
           let language = AppLanguage(rawValue: raw) {
            return language
        }
        return systemDefault
    }

    /// The system's language mapped onto our three-way set.
    public static var systemDefault: AppLanguage {
        mappedLanguage(fromPreferred: Locale.preferredLanguages)
    }

    /// Maps the first preferred language code onto `AppLanguage`; anything that is
    /// neither Chinese nor Japanese falls back to English. Pure (takes the codes
    /// as input) so it is unit-testable without touching global state.
    static func mappedLanguage(fromPreferred codes: [String]) -> AppLanguage {
        guard let first = codes.first?.lowercased() else { return .en }
        if first.hasPrefix("zh") { return .zhHans }
        if first.hasPrefix("ja") { return .ja }
        return .en
    }

    /// Sets (or clears, with `nil` = follow system) the language override and
    /// broadcasts the change so open UI re-reads its strings.
    public static func set(_ language: AppLanguage?) {
        if let language {
            defaults.set(language.rawValue, forKey: defaultsKey)
        } else {
            defaults.removeObject(forKey: defaultsKey)
        }
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    // MARK: - Lookup

    /// Localized string for `key` in the current language, formatting in `args`
    /// (via `String(format:)`) when the value carries `%@` / `%d` placeholders.
    public static func t(_ key: L10nKey, _ args: CVarArg...) -> String {
        format(key, language: current, args: args)
    }

    /// Same as `t`, but against an explicit language — used by tests for
    /// determinism and by pure helpers that must not read global state.
    public static func string(_ key: L10nKey, language: AppLanguage, _ args: CVarArg...) -> String {
        format(key, language: language, args: args)
    }

    /// The full table for a language (exposed for the completeness test).
    public static func table(for language: AppLanguage) -> [L10nKey: String] {
        switch language {
        case .en: return enTable
        case .zhHans: return zhHansTable
        case .ja: return jaTable
        }
    }

    private static func format(_ key: L10nKey, language: AppLanguage, args: [CVarArg]) -> String {
        let raw = table(for: language)[key] ?? enTable[key] ?? key.rawValue
        return args.isEmpty ? raw : String(format: raw, arguments: args)
    }
}
