import AppKit
import Combine
import Foundation
import SwiftUI

/// App-level observable state. Holds the libghostty `App`, the tab list,
/// the focused tab, and command-palette visibility. Pinned to main.
@MainActor
final class AppState: ObservableObject {
    @Published var tabs: [Tab] = []
    @Published var selectedID: UUID? {
        didSet { syncSurfaceOcclusion() }
    }
    @Published var paletteOpen: Bool = false
    @Published var settingsOpen: Bool = false
    /// Section the Settings panel should open to (a `SettingsPanel.Section`
    /// rawValue), set by the command palette's settings search.
    /// SettingsPanel reads + clears it on appear / change.
    @Published var requestedSettingsSection: String?
    /// A tab id whose This-tab theme scope Settings should honor
    /// (set by the tab menu's "More in Settings…"). The picker reads
    /// it on appear and whenever it changes.
    @Published var requestedThemeTabID: UUID?
    private var themeFromConfigSub: AnyCancellable?
    @Published var launchOverlayVisible: Bool = false

    /// Index of the focused row in the palette (0-based). Updated by the
    /// event monitor on up/down; consumed by CommandPalette for rendering
    /// and by Enter to invoke the focused command.
    @Published var paletteFocusedIndex: Int = 0

    /// Suggestion-tray keyboard state. The tray is a horizontal zone
    /// above the command list: ←/→ move within it, ↓ drops into the
    /// list, ↑ from the list's top row climbs back in. Lives here
    /// (not palette-local) because arrow keys arrive via the
    /// AppDelegate event monitor.
    @Published var paletteTrayFocused: Bool = false
    @Published var paletteTrayIndex: Int = 0
    /// Number of tray items currently visible; 0 hides the zone
    /// (non-commands mode or a non-empty query). Kept in sync by
    /// CommandPalette.
    var paletteTrayCount: Int = 0

    /// One ↑/↓ step across the palette's two zones.
    func paletteMoveVertical(_ delta: Int) {
        if paletteTrayCount > 0, paletteTrayFocused {
            // Leaving the tray: ↓ lands on the list's first row, ↑
            // wraps to its last (clampFocus resolves the -1).
            paletteTrayFocused = false
            paletteFocusedIndex = delta > 0 ? 0 : -1
            return
        }
        if paletteTrayCount > 0, delta < 0, paletteFocusedIndex == 0 {
            paletteTrayFocused = true
            return
        }
        paletteFocusedIndex += delta
    }

    /// ←/→ within the tray. Returns false when the tray isn't focused
    /// so the event falls through to the text field's caret.
    func paletteMoveHorizontal(_ delta: Int) -> Bool {
        guard paletteTrayCount > 0, paletteTrayFocused else { return false }
        var i = (paletteTrayIndex + delta) % paletteTrayCount
        if i < 0 { i += paletteTrayCount }
        paletteTrayIndex = i
        return true
    }
    /// While `false`, palette rows ignore `onHover` events so the
    /// (often hidden) cursor sitting on top of a row can't snap focus
    /// back when the user is navigating with arrow keys. Re-armed
    /// the moment the mouse moves (see `AppDelegate` monitors).
    @Published var paletteHoverArmed: Bool = true
    /// Bumped each time the event monitor fires Enter while the palette
    /// is open. CommandPalette watches it and runs the focused command.
    @Published var paletteRunTick: Int = 0
    /// Bumped each time the event monitor fires Esc while the palette
    /// is open — lets the palette unwind one mode level at a time
    /// (edit → list → command-root → closed).
    @Published var paletteEscTick: Int = 0
    /// Bumped on ⌘⌫ while palette open — palette interprets it
    /// contextually (delete focused note in list mode, delete current
    /// note in edit mode).
    @Published var paletteDeleteTick: Int = 0

    /// Notification-center glass panel (bell button next to search).
    @Published var notificationsOpen: Bool = false

    /// Agent command center (this window): a roster of every running agent
    /// across all windows, with jump + inline control. Toggled by ⌘⇧A or
    /// the toolbar button; presented as a docked right rail.
    @Published var agentCenterOpen: Bool = false

    /// Which section of the agent center is showing: the live roster, or
    /// the activity log (the old notification center, folded in).
    enum AgentCenterTab: String { case live, activity }
    @Published var agentCenterTab: AgentCenterTab = .live

    /// Find bar (per-window). Terminal scope drives libghostty's search
    /// engine — the renderer highlights matches and scrolls to the
    /// selection, and the active pane mirrors count/selected. The
    /// conversation scope searches the pane's agent transcript instead:
    /// a Claude Code fullscreen session lives on the alternate screen,
    /// so its conversation never enters scrollback and the transcript
    /// is the only searchable record of it.
    enum SearchScope: String { case terminal, conversation }
    @Published var searchOpen: Bool = false
    @Published var searchQuery: String = ""
    @Published var searchScope: SearchScope = .terminal
    /// The pane the current find session targets, captured at open —
    /// switching panes mid-search must end THIS pane's session, not
    /// whichever pane is active by then.
    weak var searchPane: Pane?

    /// The welcome, in this window only: on first run it is the intro,
    /// and it comes back at each launch until finished or skipped.
    /// Settings ▸ Run setup wizard opens it again. Setting this starts or
    /// ends a run in `welcomeFlow`.
    @Published var setupWizardVisible: Bool = false {
        didSet {
            guard setupWizardVisible != oldValue else { return }
            if setupWizardVisible { startWelcome() } else { welcomeFlow = nil }
        }
    }
    /// The run on screen while the welcome is up.
    @Published private(set) var welcomeFlow: WelcomeFlow?

    /// Signed deltas from arrow-key navigation in the settings panel.
    /// Settings panel observes the value (not just the change) so it
    /// can move its sidebar selection up/down by the cumulative
    /// amount since open. Reset each time settings opens.
    @Published var settingsNavDelta: Int = 0

    /// Current palette mode. Controls what the palette renders and how
    /// arrow/enter/esc are interpreted.
    enum PaletteMode: Equatable {
        case commands              // default: list of commands
        case notesList             // browse + filter notes
        case noteEdit(noteID: UUID) // edit a single note's content
        case sessions              // browse all open panes across windows
        case agents                // panes with a live agent, needs-you first
        case shellHistory          // fuzzy-search the user's zsh/bash history
        case sshHosts              // pick an ssh host (recents first, then all)
        case clipboard             // recent copies from panes (session-only)
        case groups                // manage tab groups: rename / recolor / reorder
        case favorites             // saved commands: run one here, or save the query
        case runAll                // type one command into every terminal at a prompt

        /// The note editor owns all text-navigation keys (Return, arrows,
        /// ⌫); the global key monitor leaves them alone in this mode.
        var isNoteEdit: Bool {
            if case .noteEdit = self { return true }
            return false
        }
    }
    @Published var paletteMode: PaletteMode = .commands

    /// Notes storage shared across the app (palette + future surface
    /// integrations). Backed by the injected `notesStore` so every
    /// window sees the same notes.
    var notes: NotesStore { notesStore }

    let ghostty: Ghostty.App?
    let prefs: Preferences
    let notesStore: NotesStore

    /// This window's own terminal theme (a `ThemeCatalog` theme id).
    /// Nil = follow the global theme (`ThemeCatalog.current`, or the
    /// user's config when `prefs.themeFromConfig` is on). Applied to
    /// this window's surfaces only — see `setWindowTheme` — and
    /// persisted per window by `SessionStore`.
    @Published var windowThemeID: String?

    /// When true, this window ignores `windowThemeID` and themes
    /// itself from the light/dark pair below, switching live with
    /// macOS appearance. Both slots nil = follow the global theme.
    @Published var windowThemeFollowsSystem: Bool = false
    @Published var windowLightThemeID: String?
    @Published var windowDarkThemeID: String?

    /// The theme this window renders right now (nil = global).
    var effectiveWindowThemeID: String? {
        ThemeCatalog.effectiveThemeID(
            fixed: windowThemeID, light: windowLightThemeID,
            dark: windowDarkThemeID,
            followsSystem: windowThemeFollowsSystem,
            isDark: ThemeCatalog.systemIsDark)
    }

    /// True when the window carries any theme of its own, fixed or
    /// following macOS — drives the picker's scope and reset button.
    var hasWindowTheme: Bool {
        windowThemeID != nil || windowLightThemeID != nil
            || windowDarkThemeID != nil
    }

    /// The `.contermConfigReloaded` observer. A global reload pushes
    /// the global config to EVERY surface, so a window holding an
    /// override re-applies its own theme on top (see init).
    private var configReloadObserver: NSObjectProtocol?

    /// Fires when macOS switches Light/Dark; a following window
    /// re-themes itself (see `systemAppearanceChanged`).
    private var appearanceObserver: NSObjectProtocol?

    /// Weak handle to THIS state's NSWindow. Set by WindowController
    /// right after AppState is created. Used by closeTab so we close
    /// the window that owns this state, not whichever window happens
    /// to be key at the moment.
    weak var ownWindow: NSWindow?

    /// Designated init takes injected shared deps so multiple AppState
    /// instances (one per window) all use the same libghostty App,
    /// Preferences, and NotesStore. The first AppState in the process
    /// creates the libghostty App via `Ghostty.App()`; everything else
    /// passes that same reference in.
    init(prefs: Preferences,
         ghostty: Ghostty.App?,
         notesStore: NotesStore,
         showLaunchOverlay: Bool,
         restore: SessionStore.Window? = nil) {
        self.prefs = prefs
        self.ghostty = ghostty
        self.notesStore = notesStore
        // Every AppState holds this subscription, and Preferences is
        // shared, so every window re-applies its own overrides when
        // config colors turn off. The publisher fires before the
        // value commits, so delivery hops to the next runloop turn,
        // where `prefs.themeFromConfig` reads the new value.
        themeFromConfigSub = prefs.$themeFromConfig
            .removeDuplicates()
            .dropFirst()
            .filter { !$0 }
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.applyWindowTheme() }
            }
        // Drop a saved theme whose file is gone (renamed/removed
        // theme, older build): the window follows the global theme
        // and the picker shows no dead selection.
        let restoredThemeID = ThemeCatalog.validatedThemeID(restore?.themeID)
        self.windowThemeID = restoredThemeID
        if restore?.themeID != nil, restoredThemeID == nil {
            clog("conterm: saved window theme '\(restore?.themeID ?? "")' "
                 + "no longer exists — following the global theme")
        }
        // Same validation for the follow-macOS pair; following with
        // both slots gone is no override at all, so drop that too.
        let restoredLight = ThemeCatalog.validatedThemeID(restore?.lightThemeID)
        let restoredDark = ThemeCatalog.validatedThemeID(restore?.darkThemeID)
        self.windowLightThemeID = restoredLight
        self.windowDarkThemeID = restoredDark
        self.windowThemeFollowsSystem = restore?.themeFollowsSystem == true
            && (restoredLight != nil || restoredDark != nil)
        // On a first run the welcome is the intro: it replaces the launch
        // overlay in the launch window and is up from the first frame, so
        // the terminal never shows beneath it first. SPLASH_SCREEN keeps
        // the overlay for previewing it.
        let env = ProcessInfo.processInfo.environment
        let welcomeFirst = showLaunchOverlay
            && env["SPLASH_SCREEN"] == nil
            && (env["SETUP_WIZARD"] != nil || !prefs.hasCompletedSetup)
            && !AppState.wizardPresentedThisLaunch
        if welcomeFirst { AppState.wizardPresentedThisLaunch = true }
        self.launchOverlayVisible = showLaunchOverlay && !welcomeFirst
        self.setupWizardVisible = welcomeFirst
        // A global config reload (theme pick, font change, blur
        // slider…) pushes the global config to every surface,
        // clobbering this window's theme. Re-apply the override on
        // top. Registered before any surface exists; the surfaces a
        // restored window creates later pick the theme up in
        // `makePaneSurface` instead.
        //
        // Deliberately synchronous (no queue): `reloadConfig` posts
        // this from the main actor, and the re-apply must land in the
        // same turn — queued for the next runloop pass, a themed
        // window renders one frame of global colors on every reload.
        configReloadObserver = NotificationCenter.default.addObserver(
            forName: .contermConfigReloaded, object: nil, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyWindowTheme() }
        }
        appearanceObserver = DistributedNotificationCenter.default()
            .addObserver(
                forName: NSNotification.Name(
                    "AppleInterfaceThemeChangedNotification"),
                object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.systemAppearanceChanged()
                }
            }
        if let r = restore, !r.tabs.isEmpty {
            // Rehydrate every saved tab. Each tab gets a fresh PaneTree
            // with one leaf seeded to the saved cwd. Pane splits aren't
            // restored (yet) — the snapshot only carries the active
            // pane's cwd per tab.
            for entry in r.tabs {
                let title = entry.customTitle ? entry.title : entry.indexLabel
                let tab = Tab(indexLabel: entry.indexLabel,
                              customTitle: entry.customTitle ? title : nil)
                if let treeSnap = entry.tree {
                    // Full pane-tree restore: rebuild splits + cwds, then
                    // restore focus to the saved active pane by its
                    // depth-first leaf index (UUIDs are regenerated).
                    let restored = PaneTree()
                    restored.root = PaneNode.from(snapshot: treeSnap)
                    let leaves = restored.root.leaves()
                    let activeIdx = entry.activePaneIndex ?? 0
                    if leaves.indices.contains(activeIdx) {
                        restored.activePaneID = leaves[activeIdx].id
                    } else if let firstLeaf = leaves.first {
                        restored.activePaneID = firstLeaf.id
                    }
                    tab.paneTree = restored
                } else if let leaf = tab.paneTree.root.leaves().first {
                    // Legacy snapshot (cwd only): single-leaf fallback.
                    leaf.startingDir = entry.cwd
                    leaf.cwd = entry.cwd
                }
                if let gid = entry.groupID, let uuid = UUID(uuidString: gid) {
                    tab.groupID = uuid
                }
                // Per-tab theme, validated like the window's: a saved
                // id whose theme file is gone drops to inheriting.
                let fields = Self.restoredThemeFields(
                    themeID: ThemeCatalog.validatedThemeID(entry.themeID),
                    light: ThemeCatalog.validatedThemeID(entry.lightThemeID),
                    dark: ThemeCatalog.validatedThemeID(entry.darkThemeID),
                    follows: entry.themeFollowsSystem == true)
                tab.themeID = fields.themeID
                tab.lightThemeID = fields.light
                tab.darkThemeID = fields.dark
                tab.themeFollowsSystem = fields.follows
                tabs.append(tab)
            }
            let idx = max(0, min(r.selectedIndex, tabs.count - 1))
            selectedID = tabs[idx].id
            focusActiveSurface()
        } else {
            addTab()
        }
        // Assigned during init, so its didSet didn't run.
        if setupWizardVisible { startWelcome() }
        // Guarantee the launch overlay tears down on a fixed wall-clock
        // schedule, independent of any SwiftUI view lifecycle.
        scheduleLaunchOverlayDismissIfNeeded()
    }

    /// Starts a welcome run over this window. Settings and the palette
    /// close first, since the stage covers them and takes the keyboard.
    private func startWelcome() {
        let flow = WelcomeFlow(prefs: prefs)
        flow.onDone = { [weak self] in
            withAnimation(.easeOut(duration: 0.15)) { self?.setupWizardVisible = false }
        }
        welcomeFlow = flow
        if settingsOpen { toggleSettings() }
        if paletteOpen { togglePalette() }
        NSApp.keyWindow?.makeFirstResponder(nil)
    }

    /// True once the launch overlay's guaranteed teardown has been
    /// scheduled, so we never schedule it twice (and re-fired view
    /// `onAppear`s can't compound it).
    private var launchDismissScheduled = false

    /// Schedule a single, view-independent teardown of the launch
    /// overlay. The overlay's own animation choreography used to own
    /// its dismissal via chained `asyncAfter`s inside the SwiftUI view
    /// — but that view's `onAppear` re-fires whenever the overlay's
    /// ZStack position churns (any sibling overlay toggling, SystemStats
    /// republishing), which restarted + compounded the animation and
    /// pinned the main thread at ~50% CPU forever. Driving the single
    /// dismissal from AppState makes it immune to view churn.
    func scheduleLaunchOverlayDismissIfNeeded() {
        guard launchOverlayVisible else {
            // No launch overlay will play (animation off + already
            // launched) — still surface the first-run wizard shortly.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.maybeShowSetupWizard()
            }
            return
        }
        guard !launchDismissScheduled else { return }
        launchDismissScheduled = true
        // The intro ends itself at about 2.3 s; this is the backstop.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) { [weak self] in
            guard let self else { return }
            withAnimation(.easeOut(duration: 0.35)) {
                self.launchOverlayVisible = false
            }
            self.prefs.hasLaunched = true
            self.maybeShowSetupWizard()
        }
    }

    /// Once per app launch, in a single window, present the first-run
    /// setup wizard if it hasn't been completed or skipped yet.
    private static var wizardPresentedThisLaunch = false
    func maybeShowSetupWizard() {
        // `SETUP_WIZARD=1` in the env forces the wizard on for visual
        // testing, bypassing the hasCompletedSetup flag.
        let forced = ProcessInfo.processInfo.environment["SETUP_WIZARD"] != nil
        guard (forced || !prefs.hasCompletedSetup),
              !AppState.wizardPresentedThisLaunch else { return }
        AppState.wizardPresentedThisLaunch = true
        withAnimation(Theme.Spring.bouncy) { setupWizardVisible = true }
    }

    func dismissLaunchOverlay() {
        launchOverlayVisible = false
        prefs.hasLaunched = true
    }

    isolated deinit {
        if let configReloadObserver {
            NotificationCenter.default.removeObserver(configReloadObserver)
        }
        if let appearanceObserver {
            DistributedNotificationCenter.default()
                .removeObserver(appearanceObserver)
        }
    }

    // MARK: - Per-window theme

    /// Set this window's fixed terminal theme and push it to every
    /// live pane in the window; nil drops the whole override (fixed,
    /// follow-macOS, and both slots) back to the global theme. Other
    /// windows keep the global theme (`ThemeCatalog.current`).
    /// Persisted per window by `SessionStore`.
    func setWindowTheme(_ id: String?) {
        windowThemeID = id
        windowThemeFollowsSystem = false
        if id == nil {
            windowLightThemeID = nil
            windowDarkThemeID = nil
        }
        pushWindowTheme()
    }

    /// Switch this window between its fixed theme and following
    /// macOS Light/Dark. Turning follow on seeds the current
    /// appearance's slot from the fixed theme when the pair is
    /// empty; turning it off keeps the theme currently on screen
    /// as the fixed one, so the window doesn't jump.
    func setWindowThemeFollowsSystem(_ on: Bool) {
        if on {
            if windowLightThemeID == nil, windowDarkThemeID == nil,
               let fixed = windowThemeID {
                if ThemeCatalog.systemIsDark {
                    windowDarkThemeID = fixed
                } else {
                    windowLightThemeID = fixed
                }
            }
            windowThemeFollowsSystem = true
        } else {
            // Unconditionally: an older fixed theme must not come
            // back over the pair theme currently on screen.
            let shown = effectiveWindowThemeID
            windowThemeFollowsSystem = false
            windowThemeID = shown
        }
        pushWindowTheme()
    }

    /// Fill one follow-macOS slot (the picker's Light/Dark chips
    /// choose which) and push the result.
    func setWindowSlotTheme(_ id: String?, dark: Bool) {
        if dark { windowDarkThemeID = id } else { windowLightThemeID = id }
        pushWindowTheme()
    }

    // MARK: - Per-tab themes

    /// The theme a tab renders right now: its own override when it
    /// carries one, else this window's effective theme (which may
    /// itself be nil = global). Nil = the global theme.
    func effectiveThemeID(for tab: Tab) -> String? {
        tab.ownEffectiveThemeID ?? effectiveWindowThemeID
    }

    /// Set a tab's fixed theme and push it to that tab's surfaces
    /// only; nil drops the tab's whole override (fixed, follow-macOS,
    /// and both slots) back to inheriting the window. Mirrors
    /// `setWindowTheme` one level down. Persisted per tab by
    /// `SessionStore`.
    func setTabTheme(_ tab: Tab, _ id: String?) {
        tab.themeID = id
        tab.themeFollowsSystem = false
        if id == nil {
            tab.lightThemeID = nil
            tab.darkThemeID = nil
        }
        // Tab fields don't publish through AppState; views observing
        // AppState need this notification to re-read them.
        objectWillChange.send()
        pushTabTheme(tab)
    }

    /// Switch a tab between its fixed theme and following macOS
    /// Light/Dark, with the same seeding / keep-on-screen rules as
    /// `setWindowThemeFollowsSystem`.
    func setTabThemeFollowsSystem(_ tab: Tab, _ on: Bool) {
        if on {
            if tab.lightThemeID == nil, tab.darkThemeID == nil,
               let fixed = tab.themeID {
                if ThemeCatalog.systemIsDark {
                    tab.darkThemeID = fixed
                } else {
                    tab.lightThemeID = fixed
                }
            }
            tab.themeFollowsSystem = true
        } else {
            let shown = tab.ownEffectiveThemeID
            tab.themeFollowsSystem = false
            tab.themeID = shown
        }
        objectWillChange.send()
        pushTabTheme(tab)
    }

    /// Fill one of a tab's follow-macOS slots and push the result.
    func setTabSlotTheme(_ tab: Tab, _ id: String?, dark: Bool) {
        if dark { tab.darkThemeID = id } else { tab.lightThemeID = id }
        objectWillChange.send()
        pushTabTheme(tab)
    }

    /// Where Settings' theme picker should land: a selected tab with
    /// its own theme first (a pick must change the visible tab), then
    /// a window override, else the global theme.
    enum ThemeScopeTarget { case allWindows, thisWindow, thisTab }
    var suggestedThemeScopeTarget: ThemeScopeTarget {
        if selectedTab?.hasOwnTheme == true { return .thisTab }
        return hasWindowTheme ? .thisWindow : .allWindows
    }

    /// Tabs whose rendered theme can change with macOS appearance:
    /// following tabs with at least one slot filled, plus inheriting
    /// tabs under a following window. A following tab with no slots
    /// renders the window theme, so it cannot change on its own.
    func appearanceDependentTabs() -> [Tab] {
        tabs.filter {
            ($0.themeFollowsSystem
                && ($0.lightThemeID != nil || $0.darkThemeID != nil))
                || (!$0.hasOwnTheme && windowThemeFollowsSystem)
        }
    }

    /// Tabs that render the window's theme (no own effective theme).
    func windowInheritingTabs() -> [Tab] {
        tabs.filter { $0.ownEffectiveThemeID == nil }
    }

    /// Theme fields for a restored tab, after id validation. Follow
    /// survives only with a slot to follow to; slots without follow
    /// and without a fixed theme are dropped, so a tab never counts
    /// as themed while rendering the window theme.
    static func restoredThemeFields(
        themeID: String?, light: String?, dark: String?,
        follows: Bool
    ) -> (themeID: String?, light: String?, dark: String?, follows: Bool) {
        let follows = follows && (light != nil || dark != nil)
        if !follows, themeID == nil { return (nil, nil, nil, false) }
        return (themeID, light, dark, follows)
    }

    /// Select `tab` and ask Settings to open its This-tab theme
    /// scope (the tab menu's "More in Settings…").
    func requestThisTabThemeScope(for tab: Tab) {
        select(tab.id)
        requestedThemeTabID = tab.id
        openSettings(section: "appearance")
    }

    /// Read and clear the pending This-tab scope request, like
    /// `requestedSettingsSection`: a request is honored once, and a
    /// repeat request for the same tab reads as a new one.
    func takeThemeScopeRequest() -> UUID? {
        defer { requestedThemeTabID = nil }
        return requestedThemeTabID
    }

    // MARK: - Theme picker logic (shared by both Settings styles)

    func themeScopeFollows(_ target: ThemeScopeTarget, tab: Tab?) -> Bool {
        target == .thisTab ? (tab?.themeFollowsSystem ?? false)
                           : windowThemeFollowsSystem
    }

    func themeScopeLightID(_ target: ThemeScopeTarget, tab: Tab?) -> String? {
        target == .thisTab ? tab?.lightThemeID : windowLightThemeID
    }

    func themeScopeDarkID(_ target: ThemeScopeTarget, tab: Tab?) -> String? {
        target == .thisTab ? tab?.darkThemeID : windowDarkThemeID
    }

    func themeScopeHasOverride(_ target: ThemeScopeTarget, tab: Tab?) -> Bool {
        target == .thisTab ? (tab?.hasOwnTheme ?? false) : hasWindowTheme
    }

    func themeScopeSelectedID(_ target: ThemeScopeTarget, tab: Tab?,
                              editingDark: Bool,
                              globalCurrent: String?) -> String? {
        switch target {
        case .allWindows:
            return globalCurrent
        case .thisWindow:
            if windowThemeFollowsSystem {
                return editingDark ? windowDarkThemeID : windowLightThemeID
            }
            return windowThemeID ?? globalCurrent
        case .thisTab:
            guard let tab else { return globalCurrent }
            if tab.themeFollowsSystem {
                return editingDark ? tab.darkThemeID : tab.lightThemeID
            }
            return tab.themeID ?? effectiveThemeID(for: tab) ?? globalCurrent
        }
    }

    func setThemeScopeFollows(_ on: Bool, target: ThemeScopeTarget, tab: Tab?) {
        if target == .thisTab, let tab {
            setTabThemeFollowsSystem(tab, on)
        } else {
            setWindowThemeFollowsSystem(on)
        }
    }

    func pickTheme(id: String, target: ThemeScopeTarget, tab: Tab?,
                   editingDark: Bool) {
        switch target {
        case .allWindows:
            break   // panels apply the global pick via ThemeCatalog
        case .thisWindow:
            if windowThemeFollowsSystem {
                setWindowSlotTheme(id, dark: editingDark)
            } else {
                setWindowTheme(id)
            }
        case .thisTab:
            guard let tab else { return }
            if tab.themeFollowsSystem {
                setTabSlotTheme(tab, id, dark: editingDark)
            } else {
                setTabTheme(tab, id)
            }
        }
    }

    func themeScopeCaption(_ target: ThemeScopeTarget, tab: Tab?,
                            editingDark: Bool) -> String {
        if target == .thisTab {
            if themeScopeFollows(target, tab: tab) {
                return "This tab switches with macOS. Pick a swatch to "
                    + "fill the Light or Dark slot."
            }
            return themeScopeHasOverride(target, tab: tab)
                ? "Only this tab uses this theme. Other tabs keep the window theme."
                : "This tab follows the window theme. Pick a swatch to give it its own."
        }
        if windowThemeFollowsSystem {
            return "This window switches with macOS. Pick a swatch to "
                + "fill the Light or Dark slot."
        }
        return hasWindowTheme
            ? "Only this window uses this theme. Other windows keep the global theme."
            : "This window follows the global theme. Pick a swatch to give it its own."
    }

    /// Live pane surfaces belonging to one tab.
    private func controllers(for tab: Tab) -> [Ghostty.SurfaceController] {
        tab.paneTree.root.leaves().compactMap(\.controller)
    }

    /// Push a tab's effective theme (its own, else the window's) to
    /// that tab's surfaces only. While the user's config owns the
    /// colors, push the plain chain instead, matching the window.
    private func pushTabTheme(_ tab: Tab) {
        guard let ghostty else { return }
        ghostty.applyTheme(
            prefs.themeFromConfig ? nil : effectiveThemeID(for: tab),
            to: controllers(for: tab))
    }

    /// Re-apply every tab's effective theme, grouping tabs that
    /// share a theme so each distinct config is built once. Used
    /// after a global reload and on appearance changes, where tabs
    /// may legitimately hold different themes.
    /// - includeGlobal: false skips the global (nil-theme) bucket —
    /// a global reload has already pushed that config to every
    /// surface, so rebuilding it for inheriting tabs is pure waste.
    /// - only: restrict to these tabs (appearance changes, where
    /// fixed tabs cannot change).
    private func pushAllTabThemes(includeGlobal: Bool = true,
                                  only: [Tab]? = nil) {
        guard let ghostty, !prefs.themeFromConfig else { return }
        var byTheme: [String: [Ghostty.SurfaceController]] = [:]
        var global: [Ghostty.SurfaceController] = []
        for tab in only ?? tabs {
            if let id = effectiveThemeID(for: tab) {
                byTheme[id, default: []].append(contentsOf: controllers(for: tab))
            } else {
                global.append(contentsOf: controllers(for: tab))
            }
        }
        for (id, ctrls) in byTheme { ghostty.applyTheme(id, to: ctrls) }
        if includeGlobal, !global.isEmpty { ghostty.applyTheme(nil, to: global) }
    }

    /// macOS switched Light/Dark: a following window swaps themes.
    /// Only tabs whose theme depends on the appearance are pushed —
    /// a fixed tab cannot change, and re-pushing it is a rebuild.
    /// (Queued delivery is fine here — the system animates its own
    /// transition, unlike the reload path's flash constraint.)
    func systemAppearanceChanged() {
        if tabs.contains(where: { $0.hasOwnTheme }) {
            // Nothing appearance-dependent (e.g. a following tab with
            // no slots) means nothing to re-push.
            let dependent = appearanceDependentTabs()
            guard !dependent.isEmpty else { return }
            pushAllTabThemes(only: dependent)
            return
        }
        guard windowThemeFollowsSystem else { return }
        applyWindowTheme()
    }

    /// Push the effective theme to this window's surfaces. While
    /// the user's config owns the colors, push the plain chain
    /// instead — the config wins, matching the picker's disabled
    /// state.
    private func pushWindowTheme() {
        guard let ghostty else { return }
        // A window-theme change can only move tabs that inherit it;
        // tabs with their own effective theme are not re-pushed.
        if tabs.contains(where: { $0.hasOwnTheme }) {
            pushAllTabThemes(only: windowInheritingTabs())
            return
        }
        ghostty.applyTheme(
            prefs.themeFromConfig ? nil : effectiveWindowThemeID,
            to: liveControllers)
    }

    /// Re-apply this window's override after a global reload pushed
    /// the global config to every surface. Windows without an
    /// override already hold the right config, so they skip the
    /// rebuild entirely.
    func applyWindowTheme() {
        guard !prefs.themeFromConfig, let ghostty else { return }
        if tabs.contains(where: { $0.hasOwnTheme }) {
            // Reload path: the global config already reached every
            // surface, so only themed buckets are rebuilt.
            pushAllTabThemes(includeGlobal: false)
            return
        }
        guard let id = effectiveWindowThemeID else { return }
        ghostty.applyTheme(id, to: liveControllers)
    }

    /// Every live pane surface in this window.
    private var liveControllers: [Ghostty.SurfaceController] {
        tabs.flatMap { $0.paneTree.root.leaves() }
            .compactMap(\.controller)
    }

    func toggleSettings() {
        withAnimation(Theme.Spring.bouncy) { settingsOpen.toggle() }
        SoundEffects.shared.play(settingsOpen ? .paletteOpen : .paletteClose)
    }

    /// Open Settings, optionally jumping to a specific section (a
    /// `SettingsPanel.Section` rawValue). Used by the command palette's
    /// settings results. A no-op-to-reopen if already open — it just
    /// navigates.
    func openSettings(section: String? = nil) {
        requestedSettingsSection = section
        guard !settingsOpen else { return }
        withAnimation(Theme.Spring.bouncy) { settingsOpen = true }
        SoundEffects.shared.play(.paletteOpen)
    }

    func toggleAgentCenter() {
        withAnimation(Theme.Spring.bouncy) { agentCenterOpen.toggle() }
        SoundEffects.shared.play(agentCenterOpen ? .paletteOpen : .paletteClose)
    }

    /// Open the agent center to a specific section — the bell targets
    /// Activity, the palette's Agents command targets Live.
    func openAgentCenter(tab: AgentCenterTab) {
        agentCenterTab = tab
        guard !agentCenterOpen else { return }
        withAnimation(Theme.Spring.bouncy) { agentCenterOpen = true }
        SoundEffects.shared.play(.paletteOpen)
    }

    /// ⌘F / toolbar toggle for the find bar.
    func toggleSearch() {
        if searchOpen { closeSearch() } else { openSearch(prefill: nil) }
    }

    /// Open the find bar, optionally seeded with a needle (the core's
    /// `search_selection` path). Scope defaults to whatever can actually
    /// see the pane's content: an agent on the alternate screen keeps
    /// its conversation in the transcript, not scrollback.
    func openSearch(prefill: String?) {
        if let prefill, !prefill.isEmpty {
            searchQuery = prefill
        } else if !searchOpen {
            searchQuery = ""
        }
        let pane = selectedTab?.paneTree.activePane
        searchPane = pane
        if prefill == nil, let pane, pane.agent.phase != .idle,
           pane.noScrollback, pane.agentTranscriptPath != nil {
            searchScope = .conversation
        } else {
            searchScope = .terminal
        }
        guard !searchOpen else { return }
        withAnimation(Theme.Spring.bouncy) { searchOpen = true }
        SoundEffects.shared.play(.paletteOpen)
    }

    /// Open the find bar pinned to the focused pane's agent
    /// conversation — the Agent Center's per-agent search.
    func openConversationSearch() {
        openSearch(prefill: nil)
        if selectedTab?.paneTree.activePane?.agentTranscriptPath != nil {
            searchScope = .conversation
        }
    }

    /// Close the bar and end the core session (clears the in-terminal
    /// highlights).
    func closeSearch() {
        guard searchOpen else { return }
        (searchPane ?? selectedTab?.paneTree.activePane)?.controller?.endSearch()
        dismissSearchBar()
    }

    /// Core-initiated end (an `end_search` keybind fired inside the
    /// terminal): hide the bar without echoing `end_search` back.
    func searchEndedByCore() {
        guard searchOpen else { return }
        dismissSearchBar()
    }

    private func dismissSearchBar() {
        withAnimation(Theme.Spring.snappy) { searchOpen = false }
        searchQuery = ""
        searchPane = nil
        focusActiveSurface()
        SoundEffects.shared.play(.paletteClose)
    }

    /// ⌘G / ⌘⇧G. Consumed (true) only while a search session is live,
    /// so the key otherwise reaches the terminal untouched.
    @discardableResult
    func navigateSearch(next: Bool) -> Bool {
        guard let pane = searchPane ?? selectedTab?.paneTree.activePane,
              pane.searchTotal != nil else { return false }
        pane.controller?.navigateSearch(next: next)
        return true
    }

    /// Host Overview overlay: nil when closed. `paneHost` is what the
    /// pane detected; `target` is what ssh actually dials — they differ
    /// when the login user matters (root@host) or an override is saved.
    struct HostOverviewRequest: Equatable {
        let paneHost: String
        var target: String
    }
    @Published var hostOverview: HostOverviewRequest?

    private static let hostTargetOverridesKey = "conterm.hostOverview.targets"

    func openHostOverview(paneHost: String) {
        let req = HostOverviewRequest(paneHost: paneHost,
                                      target: Self.resolveHostTarget(paneHost))
        withAnimation(Theme.Spring.bouncy) { hostOverview = req }
        SoundEffects.shared.play(.paletteOpen)
    }

    /// Best ssh target for a detected host: a saved override first, then
    /// the user's own most recent `ssh` invocation of that host (which
    /// carries the login — `root@web-01`), then the bare host.
    private static func resolveHostTarget(_ host: String) -> String {
        let overrides = InstanceState.defaults
            .dictionary(forKey: hostTargetOverridesKey) as? [String: String]
        if let t = overrides?[host], !t.isEmpty { return t }
        if let match = SSHHistory.recentTargets(limit: 50)
            .first(where: { $0 == host || $0.hasSuffix("@\(host)") }) {
            return match
        }
        return host
    }

    /// Re-probe as a different target and remember it for this host.
    func retryHostOverview(as newTarget: String) {
        guard var req = hostOverview, !newTarget.isEmpty else { return }
        var map = (InstanceState.defaults
            .dictionary(forKey: Self.hostTargetOverridesKey) as? [String: String]) ?? [:]
        map[req.paneHost] = newTarget
        InstanceState.defaults.set(map, forKey: Self.hostTargetOverridesKey)
        req.target = newTarget
        hostOverview = req
    }

    func closeHostOverview() {
        guard hostOverview != nil else { return }
        withAnimation(Theme.Spring.snappy) { hostOverview = nil }
        focusActiveSurface()
        SoundEffects.shared.play(.paletteClose)
    }

    // MARK: - Remote file drop (scp)

    weak var notificationStore: NotificationStore?

    /// A file dropped on an SSH pane uploads to the pane's remote
    /// working directory instead of pasting a meaningless local path;
    /// on success the remote paths are typed at the prompt — the same
    /// affordance a local drop gives (and what agents read). Returns
    /// false when the pane isn't remote, so the caller falls back to
    /// the local path-paste.
    func uploadDroppedFiles(_ paths: [String], to pane: Pane) -> Bool {
        guard let host = pane.remoteHost, !paths.isEmpty else { return false }
        // The dial is how the shell reached this machine; the host alone is
        // whatever the far end calls itself, which may resolve nowhere here
        // or resolve on the wrong port.
        let dial = pane.remoteDial
        let target = dial?.target ?? Self.resolveHostTarget(host)
        // Only the far end can say where the remote shell is. Until it has
        // reported one, `cwd` holds a local path that means nothing there,
        // so those uploads land in the remote $HOME instead.
        let cwd = pane.cwd ?? ""
        let dir = (pane.cwdIsRemote && cwd.hasPrefix("/")) ? cwd : ""
        let names = paths.map { ($0 as NSString).lastPathComponent }
        let label = names.count == 1 ? names[0] : "\(names.count) files"
        pane.upload = Pane.Upload(label: label, phase: .uploading)
        Task.detached(priority: .userInitiated) {
            // A dropped folder is a directory tree; without -r scp refuses it.
            let recursive = paths.contains { path in
                var isDir: ObjCBool = false
                return FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
                    && isDir.boolValue
            }
            let destination = "\(target):\(dir.isEmpty ? "" : dir + "/")"
            let args = InstanceState.sshArguments
                + ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-q"]
                + (recursive ? ["-r"] : [])
                + (dial?.scpFlags ?? [])
                + paths + [destination]
            clog("upload: scp " + args.joined(separator: " "))
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/scp")
            p.arguments = args
            let err = Pipe()
            p.standardOutput = FileHandle.nullDevice
            p.standardError = err
            do {
                try p.run()
            } catch {
                await MainActor.run {
                    Self.settleUpload(pane, label: label, phase: .failed)
                    self.notificationStore?.post(tool: .generic,
                                                 title: "Upload failed",
                                                 message: error.localizedDescription)
                    SoundEffects.shared.play(.error)
                }
                return
            }
            p.waitUntilExit()
            let stderr = String(data: err.fileHandleForReading.readDataToEndOfFile(),
                                encoding: .utf8) ?? ""
            let status = p.terminationStatus
            clog("upload: scp exited \(status)"
                 + (stderr.isEmpty ? "" : " — " + stderr
                    .trimmingCharacters(in: .whitespacesAndNewlines)))
            await MainActor.run {
                if status == 0 {
                    Self.settleUpload(pane, label: label, phase: .done)
                    for name in names {
                        let remote = dir.isEmpty ? name : dir + "/" + name
                        pane.controller?.sendText(Self.quoteForShell(remote) + " ")
                    }
                    self.notificationStore?.post(tool: .generic,
                        title: "Uploaded to \(target)",
                        message: "\(names.joined(separator: ", ")) → \(dir.isEmpty ? "~" : dir)")
                    SoundEffects.shared.play(.notify)
                } else {
                    Self.settleUpload(pane, label: label, phase: .failed)
                    self.notificationStore?.post(
                        tool: .generic,
                        title: "Upload failed",
                        message: Self.uploadFailure(stderr, status: status, target: target))
                    SoundEffects.shared.play(.error)
                }
            }
        }
        return true
    }

    /// scp's own first line, unless it names a cause the user can act on.
    /// A GUI process has no terminal to ask a passphrase on, so every
    /// interactive path shows up here as a refusal.
    private static func uploadFailure(_ stderr: String, status: Int32,
                                      target: String) -> String {
        let line = stderr.split(whereSeparator: \.isNewline)
            .map(String.init)
            .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
            ?? "scp exited \(status)"
        let low = line.lowercased()
        if low.contains("permission denied") || low.contains("publickey") {
            return "\(target) refused the key. Uploads can't type a password — "
                + "load the key with ssh-add first."
        }
        if low.contains("could not resolve hostname") {
            return "\(target) isn't a name this Mac can reach. Connect by the "
                + "name in ~/.ssh/config so the upload can follow."
        }
        if low.contains("host key verification failed") {
            return "\(target)'s host key isn't trusted for this login yet."
        }
        return line
    }

    /// Flip the pane's upload badge to its verdict, then retire it —
    /// unless a newer drop has already replaced it.
    private static func settleUpload(_ pane: Pane, label: String,
                                     phase: Pane.Upload.Phase) {
        let settled = Pane.Upload(label: label, phase: phase)
        pane.upload = settled
        DispatchQueue.main.asyncAfter(deadline: .now()
                                      + (phase == .failed ? 4.0 : 2.5)) {
            if pane.upload == settled { pane.upload = nil }
        }
    }

    // MARK: - Fleet run

    /// Fleet-run overlay: pick hosts + one command.
    @Published var fleetRunOpen = false

    func openFleetRun() {
        withAnimation(Theme.Spring.bouncy) { fleetRunOpen = true }
        SoundEffects.shared.play(.paletteOpen)
    }

    func closeFleetRun() {
        guard fleetRunOpen else { return }
        withAnimation(Theme.Spring.snappy) { fleetRunOpen = false }
        focusActiveSurface()
        SoundEffects.shared.play(.paletteClose)
    }

    // MARK: - Connection Map

    /// Full-window orbital map of the live connections — Mac, hosts, panes,
    /// clusters, agents. The model observes only while the map is shown.
    @Published var orbitOpen = false
    /// When set, Orbit opens focused on one Claude session (its pane id) — the
    /// thinking-pill / Sessions-menu entry. Cleared when the map closes or the
    /// user returns to the full map.
    @Published var orbitFocusSession: UUID?
    /// Bumped by Esc while Orbit is open. The map's selection lives in the
    /// view, so the key handler asks rather than reaches in.
    @Published var orbitEscTick = 0
    /// The panes docked in Orbit's cockpit when the mode last closed, so
    /// reopening it docks them again — panes live in Orbit rather than
    /// visiting. Ids, not panes: a session that ended in between simply
    /// doesn't resolve. In-memory; a relaunch starts the dock empty.
    var orbitDockRoster: [UUID] = []

    /// Whether the map's search field is up. Held here rather than in the view
    /// because the key monitor has to route the arrows and Return to it: a
    /// focused `TextField` swallows them before any SwiftUI parent sees them.
    /// The arrows and Return travel on `OrbitSearchBus` instead, which the map
    /// does not observe — see the note there.
    @Published var orbitSearchOpen = false

    /// A key pressed in Orbit that the view has to act on. The key monitor
    /// can't reach the map's own state — what is aimed at, what is selected —
    /// so it names the intent and the view carries it out.
    @Published var orbitKey: OrbitKey?
    /// Bumped with every `orbitKey`, so pressing the same key twice still
    /// arrives twice.
    @Published var orbitKeyTick = 0

    func sendOrbitKey(_ key: OrbitKey) {
        orbitHintChar = nil
        orbitKey = key
        orbitKeyTick &+= 1
    }

    /// Whether ⌥ is being held. Every node wears its key at all times; this is
    /// what lights them up, so the modifier that uses them is also the one that
    /// shows them.
    @Published var orbitHintsArmed = false
    /// The letter pressed with ⌥ — which node to aim at.
    @Published var orbitHintChar: String?

    /// Rides the same tick as the commands. One channel, because the view's
    /// modifier chain is long enough that an extra `onChange` on it stops the
    /// type-checker cold.
    func sendOrbitHint(_ char: String) {
        orbitKey = nil
        orbitHintChar = char
        orbitKeyTick &+= 1
    }

    func toggleOrbitSearch() {
        withAnimation(Theme.Spring.snappy) { orbitSearchOpen.toggle() }
    }

    /// Persisted so a relaunch reopens in Orbit when it was the active layer.
    static let orbitWasOpenKey = "conterm.orbit.wasOpen"

    func openOrbit(focusSession: UUID? = nil) {
        // Re-entrant opens (⌘⇧M twice, the palette, an agent pill) must not
        // stack observers: `close` decrements once, so a second begin would
        // leave the graph rebuild and transcript parsing running for good.
        guard !orbitOpen else {
            orbitFocusSession = focusSession
            return
        }
        orbitFocusSession = focusSession
        InstanceState.defaults.set(true, forKey: Self.orbitWasOpenKey)
        OrbitModel.shared.beginObserving()
        // Orbit visualizes live agent activity, so keep the agent roster (and its
        // transcript parsing — sub-agents, shell commands) refreshing while open.
        AgentCenter.shared.beginObserving()
        withAnimation(Theme.Spring.bouncy) { orbitOpen = true }
        // The map takes the keyboard. Without this the pane you were last in
        // keeps first responder, and since a terminal accepts text input every
        // one of Orbit's bare-key shortcuts yields to a surface nobody can even
        // see. Clicking a docked terminal hands focus back to it.
        ownWindow?.makeFirstResponder(nil)
        syncSurfaceOcclusion()      // pause the covered panes
        // Orbit drives its own node/pane dragging; the window's
        // drag-by-background would otherwise steal every drag and move the
        // whole window instead.
        ownWindow?.isMovableByWindowBackground = false
        SoundEffects.shared.play(.paletteOpen)
    }

    func closeOrbit() {
        guard orbitOpen else { return }
        InstanceState.defaults.set(false, forKey: Self.orbitWasOpenKey)
        OrbitModel.shared.endObserving()
        AgentCenter.shared.endObserving()
        // Second net under the overlay's own sweep: if Orbit went away by a
        // path that never ran `onDisappear`, a terminal is still mounted in a
        // dock that is about to stop existing and its tile would come back
        // blank.
        for id in PaneMounts.shared.awayPaneIDs(in: ownWindow) {
            PaneMounts.shared.sendHome(id)
        }
        orbitFocusSession = nil
        withAnimation(Theme.Spring.snappy) { orbitOpen = false }
        syncSurfaceOcclusion()      // resume the panes…
        forceRedrawVisibleSurfaces() // …and refresh their stale frame
        ownWindow?.isMovableByWindowBackground = true
        focusActiveSurface()
        SoundEffects.shared.play(.paletteClose)
    }

    /// Bring an arbitrary pane forward from anywhere in the app — the map's
    /// jump action. Mirrors `AnsibleCenter.jump`: locate the owning window /
    /// tab, select + focus it, key the window, then claim the surface's first
    /// responder on the next turn.
    func jumpToPane(_ paneID: UUID) {
        guard let wc = (NSApp.delegate as? AppDelegate)?.windows.first(where: { wc in
            wc.state.tabs.contains { $0.paneTree.root.leaves().contains { $0.id == paneID } }
        }) else { return }
        let st = wc.state
        guard let tab = st.tabs.first(where: {
            $0.paneTree.root.leaves().contains { $0.id == paneID } }),
              let pane = tab.paneTree.root.leaves().first(where: { $0.id == paneID })
        else { return }
        st.select(tab.id)
        tab.paneTree.focus(pane)
        wc.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { st.focusActiveSurface() }
    }

    /// Run a command in a fresh tab and leave the current mode (e.g. Orbit)
    /// as-is — used by the Ansible runner, which keeps the cockpit open so the
    /// run glows the nodes while it works.
    @discardableResult
    func runInNewTab(_ command: String) -> UUID? {
        let tab = addTab()
        guard let pane = tab.paneTree.activePane else { return nil }
        Self.sendWhenMounted(pane, command: command)
        return pane.id
    }

    /// Open a fresh tab connected to one SSH target — the map's per-host
    /// connect action. `ssh <target>` is typed once the surface mounts
    /// (the same delivery Fleet Run uses).
    func openSSHPane(target: String) {
        SSHRecents.push(target)
        let tab = addTab(title: target)
        if let pane = tab.paneTree.activePane {
            Self.sendWhenMounted(pane, command: "ssh \(target)")
        }
    }

    /// One command across many hosts: a new tab splits into a pane per
    /// host — even columns, a second row once hosts outnumber three —
    /// and each pane runs `ssh -t host 'command'`. An empty command
    /// just connects everywhere.
    func fleetRun(targets: [String], command: String) {
        guard !targets.isEmpty else { return }
        closeFleetRun()
        let tab = addTab(title: "fleet · \(targets.count)")
        let tree = tab.paneTree
        guard let first = tree.activePane else { return }

        let n = targets.count
        let columns = n <= 3 ? n : Int((Double(n) / 2).rounded(.up))
        var panes: [Pane] = [first]
        // Columns: each split keeps 1/remaining for the surviving pane,
        // so the row comes out even.
        for remaining in stride(from: columns, through: 2, by: -1) {
            if let last = panes.last { tree.focus(last) }
            tree.split(axis: .horizontal,
                       firstFraction: 1.0 / CGFloat(remaining))
            if let pane = tree.activePane { panes.append(pane) }
        }
        // Second row: the leftmost columns gain a bottom pane until
        // every host has one.
        for i in 0..<(n - columns) {
            tree.focus(panes[i])
            tree.split(axis: .vertical)
            if let pane = tree.activePane { panes.append(pane) }
        }

        let remote = command.trimmingCharacters(in: .whitespacesAndNewlines)
        for (pane, target) in zip(panes, targets) {
            let line = remote.isEmpty
                ? "ssh \(target)"
                : "ssh -t \(target) \(Self.quoteForShell(remote))"
            Self.sendWhenMounted(pane, command: line)
        }
        if let firstPane = panes.first { tree.focus(firstPane) }
    }

    /// Single-quote-wrap for POSIX shells; safe for spaces, `$`,
    /// backticks, glob chars. Embedded `'` becomes `'\''`.
    nonisolated private static func quoteForShell(_ s: String) -> String {
        if s.range(of: #"[^A-Za-z0-9_/.\-]"#, options: .regularExpression) == nil {
            return s
        }
        return "'" + s.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// Ansible cockpit overlay: a pane's live/parked run, or the
    /// machine's persisted last report. nil when closed.
    enum AnsibleCockpitTarget: Equatable {
        case pane(UUID)
        case lastReport
    }
    @Published var ansibleCockpit: AnsibleCockpitTarget?

    func openAnsibleCockpit(paneID: UUID) {
        withAnimation(Theme.Spring.bouncy) { ansibleCockpit = .pane(paneID) }
        SoundEffects.shared.play(.paletteOpen)
    }

    func openAnsibleLastReport() {
        withAnimation(Theme.Spring.bouncy) { ansibleCockpit = .lastReport }
        SoundEffects.shared.play(.paletteOpen)
    }

    func closeAnsibleCockpit() {
        guard ansibleCockpit != nil else { return }
        withAnimation(Theme.Spring.snappy) { ansibleCockpit = nil }
        focusActiveSurface()
        SoundEffects.shared.play(.paletteClose)
    }

    /// Working-tree review overlay, keyed by repository root. Holds the
    /// root rather than a pane: two agents in one repo share a tree, and
    /// the review outlives the pane that opened it.
    @Published var worktreeReview: String?

    func openWorktreeReview(root: String) {
        WorktreeWatch.shared.pin(root: root)
        withAnimation(Theme.Spring.bouncy) { worktreeReview = root }
        SoundEffects.shared.play(.paletteOpen)
    }

    /// Open the review for the focused pane's repo. Resolving the root can
    /// need a subprocess, so it answers asynchronously; outside a repo it
    /// never opens, which lets the palette offer the command everywhere.
    func openWorktreeReviewForActivePane() {
        let cwd = selectedTab?.paneTree.activePane?.cwd
        WorktreeWatch.shared.resolveRoot(forCwd: cwd) { [weak self] root in
            guard let self, let root else { return }
            self.openWorktreeReview(root: root)
        }
    }

    func closeWorktreeReview() {
        guard worktreeReview != nil else { return }
        withAnimation(Theme.Spring.snappy) { worktreeReview = nil }
        focusActiveSurface()
        SoundEffects.shared.play(.paletteClose)
    }

    /// Terraform cockpit: a pane's latest plan, or the machine's last one.
    enum TerraformCockpitTarget: Equatable {
        case pane(UUID)
        case lastPlan
    }
    @Published var terraformCockpit: TerraformCockpitTarget?

    func openTerraformCockpit(paneID: UUID) {
        withAnimation(Theme.Spring.bouncy) { terraformCockpit = .pane(paneID) }
        SoundEffects.shared.play(.paletteOpen)
    }

    func openTerraformLastPlan() {
        withAnimation(Theme.Spring.bouncy) { terraformCockpit = .lastPlan }
        SoundEffects.shared.play(.paletteOpen)
    }

    /// The plan worth showing: this pane's if it ran one, else the most
    /// recent on the machine. No-op when neither exists.
    func openTerraformPlan() {
        if let id = selectedTab?.paneTree.activePaneID,
           TerraformCenter.shared.plans[id] != nil {
            openTerraformCockpit(paneID: id)
        } else if TerraformCenter.shared.lastPlan != nil {
            openTerraformLastPlan()
        }
    }

    func closeTerraformCockpit() {
        guard terraformCockpit != nil else { return }
        withAnimation(Theme.Spring.snappy) { terraformCockpit = nil }
        focusActiveSurface()
        SoundEffects.shared.play(.paletteClose)
    }

    /// Agent tools panel: the infrastructure calls the agent in a pane has
    /// made, optionally opened on one of them. nil when closed.
    struct AgentToolsTarget: Equatable {
        let paneID: UUID
        var runID: String?
    }
    @Published var agentTools: AgentToolsTarget?

    func openAgentTools(paneID: UUID, runID: String? = nil) {
        withAnimation(Theme.Spring.bouncy) {
            agentTools = AgentToolsTarget(paneID: paneID, runID: runID)
        }
        SoundEffects.shared.play(.paletteOpen)
    }

    /// The focused pane's record, empty or not — the palette offers the
    /// command everywhere.
    func openAgentToolsForActivePane() {
        guard let id = selectedTab?.paneTree.activePaneID else { return }
        openAgentTools(paneID: id)
    }

    func closeAgentTools() {
        guard agentTools != nil else { return }
        withAnimation(Theme.Spring.snappy) { agentTools = nil }
        focusActiveSurface()
        SoundEffects.shared.play(.paletteClose)
    }

    /// The pane with this id in this window, if it still exists.
    func pane(id: UUID) -> Pane? {
        for tab in tabs {
            if let p = tab.paneTree.root.leaves().first(where: { $0.id == id }) { return p }
        }
        return nil
    }

    // MARK: Close / quit prompt

    /// The confirmation shown before a window closes or the app quits.
    struct ClosePrompt: Equatable, Identifiable {
        enum Kind { case window, quit }
        let id = UUID()
        let kind: Kind
        /// What closing will end, in a sentence.
        let message: String
    }

    @Published var closePrompt: ClosePrompt?
    /// The prompt's "restore next launch" switch; seeded from the standing
    /// preference when the prompt opens.
    @Published var closePromptRestore = false
    /// Receives the answer: confirmed, and whether to keep the session.
    private var closePromptAnswer: ((Bool, Bool) -> Void)?

    func askBeforeClosing(_ kind: ClosePrompt.Kind, message: String, restore: Bool,
                          answer: @escaping (_ confirmed: Bool, _ restore: Bool) -> Void) {
        // Closing outranks whatever else this window was asking.
        answerDropAlert()
        closePromptRestore = restore
        closePromptAnswer = answer
        closePrompt = ClosePrompt(kind: kind, message: message)
        SoundEffects.shared.play(.paletteOpen)
    }

    func answerClosePrompt(confirmed: Bool) {
        guard closePrompt != nil else { return }
        let answer = closePromptAnswer
        closePromptAnswer = nil
        closePrompt = nil
        if !confirmed {
            focusActiveSurface()
            SoundEffects.shared.play(.paletteClose)
        }
        answer?(confirmed, closePromptRestore)
    }

    // MARK: In-window alerts

    /// The alert this window is asking; see `DropAlert.ask`.
    @Published var dropAlert: DropAlert?
    private var dropAlertAnswer: ((Int) -> Void)?

    func ask(_ alert: DropAlert, answer: @escaping (Int) -> Void) {
        dropAlertAnswer = answer
        dropAlert = alert
        SoundEffects.shared.play(.paletteOpen)
    }

    /// Answer with the button at `index`; nil answers as the alert's cancel.
    func answerDropAlert(_ index: Int? = nil) {
        guard let alert = dropAlert else { return }
        let answer = dropAlertAnswer
        dropAlertAnswer = nil
        dropAlert = nil
        if index == nil { SoundEffects.shared.play(.paletteClose) }
        answer?(index ?? alert.cancelIndex)
    }

    /// "While you were away" card. One window shows it — the app delegate
    /// picks the key one — so a return doesn't stack the same summary on
    /// every open window.
    @Published var briefingOpen = false

    func openBriefing() {
        Briefing.shared.willPresent()
        withAnimation(Theme.Spring.bouncy) { briefingOpen = true }
        SoundEffects.shared.play(.paletteOpen)
    }

    func closeBriefing() {
        guard briefingOpen else { return }
        withAnimation(Theme.Spring.snappy) { briefingOpen = false }
        focusActiveSurface()
        SoundEffects.shared.play(.paletteClose)
    }

    /// Cluster Overview overlay (per-window), fed by ClusterPulse's
    /// context-pinned fetch — the card shows the context that was
    /// clicked, never "whatever current-context is by now".
    @Published var clusterOverviewOpen = false

    func openClusterOverview(context: String) {
        ClusterPulse.shared.fetchOverview(context: context)
        HelmReleases.shared.refresh(context: context)
        withAnimation(Theme.Spring.bouncy) { clusterOverviewOpen = true }
        SoundEffects.shared.play(.paletteOpen)
    }

    func closeClusterOverview() {
        guard clusterOverviewOpen else { return }
        withAnimation(Theme.Spring.snappy) { clusterOverviewOpen = false }
        focusActiveSurface()
        SoundEffects.shared.play(.paletteClose)
    }

    /// Session-scoped kubectl switch: pins the context in the focused
    /// pane's shell via a KUBECONFIG overlay, leaving the global file
    /// untouched. Local panes point at an overlay on this machine; an
    /// SSH pane gets a remote-native one-liner that materializes the
    /// overlay in the server's mktemp — a local path would mean nothing
    /// there. Sent through the paste path (bracketed paste inserts
    /// verbatim; per-key typing can drop characters on a remote pty),
    /// and the visible line doubles as the receipt of what happened.
    /// Shell family a pane's session commands must speak. The pane's
    /// title usually names an interactive fish/csh; a local pane also
    /// falls back to $SHELL. Remote panes default to POSIX — the safe
    /// bet on servers. zsh is special: Conterm's bundled shell
    /// integration carries a preexec hook there, enabling the silent
    /// side-channel path.
    private enum PaneShell { case posix, zsh, fish, csh }

    private func detectShell(for pane: Pane) -> PaneShell {
        let title = (pane.controller?.title ?? "").lowercased()
        if title.contains("fish") { return .fish }
        if title.contains("csh") { return .csh }
        if pane.remoteHost == nil {
            let shell = (ProcessInfo.processInfo.environment["SHELL"] ?? "").lowercased()
            if shell.hasSuffix("fish") { return .fish }
            if shell.hasSuffix("csh") { return .csh }
            if shell.hasSuffix("zsh") { return .zsh }
        }
        return .posix
    }


    /// Local panes only — the overlay file lives on this machine, so
    /// exporting its path inside an SSH session would point at nothing
    /// (the popover disables switching there). The one visible line is
    /// unavoidable: a shell's environment only changes through its own
    /// stdin. It's kept short ($HOME-relative) and led with a space so
    /// history-skip configs drop it.
    func switchKubeContextInActivePane(_ name: String) {
        guard let pane = selectedTab?.paneTree.activePane,
              pane.remoteHost == nil,
              let ctrl = pane.controller else { return }
        // Context names come from the kubeconfig; strip anything that
        // could escape the shell quoting all the same.
        let safe = name.filter { $0 != "\"" && $0 != "'" && $0 != "\\" && $0 != "$" }
        guard let overlay = KubeContextWatch.sessionOverlay(for: safe) else { return }
        let shell = detectShell(for: pane)
        if shell == .zsh,
           KubeContextWatch.writeSessionFile(
               paneID: pane.id,
               content: ([overlay] + KubeContextWatch.configPaths())
                   .joined(separator: ":")) {
            // The preexec hook applies it before the pane's next command;
            // nothing is typed into the terminal.
            pane.kubeSessionContext = safe
            focusActiveSurface()
            return
        }
        // Non-zsh shells have no hook — fall back to the visible export,
        // $HOME-shortened and space-led so history-skip configs drop it.
        let home = InstanceState.userHome
        let paths = ([overlay] + KubeContextWatch.configPaths())
            .map { $0.hasPrefix(home) ? "$HOME" + $0.dropFirst(home.count) : $0 }
            .joined(separator: ":")
        let cmd: String
        switch shell {
        case .posix, .zsh: cmd = " export KUBECONFIG=\"\(paths)\""
        case .fish:        cmd = " set -gx KUBECONFIG \"\(paths)\""
        case .csh:         cmd = " setenv KUBECONFIG \"\(paths)\""
        }
        ctrl.sendText(cmd)
        ctrl.sendReturn()
        pane.kubeSessionContext = safe
        focusActiveSurface()
    }

    /// Undo a session switch: drop the pane's KUBECONFIG override so it
    /// follows the global kubeconfig again.
    func resetKubeSessionInActivePane() {
        guard let pane = selectedTab?.paneTree.activePane,
              let ctrl = pane.controller else { return }
        let shell = detectShell(for: pane)
        if shell == .zsh,
           KubeContextWatch.writeSessionFile(paneID: pane.id, content: "") {
            pane.kubeSessionContext = nil
            focusActiveSurface()
            return
        }
        switch shell {
        case .posix, .zsh: ctrl.sendText(" unset KUBECONFIG")
        case .fish:        ctrl.sendText(" set -e KUBECONFIG")
        case .csh:         ctrl.sendText(" unsetenv KUBECONFIG")
        }
        ctrl.sendReturn()
        pane.kubeSessionContext = nil
        focusActiveSurface()
    }

    var selectedTab: Tab? {
        tabs.first(where: { $0.id == selectedID })
    }

    @discardableResult
    func addTab(title: String? = nil) -> Tab {
        // Assign the next "Terminal N" label, finding the smallest free
        // integer (so closing tab 2 and opening a new one gets "2" back).
        let inUse = Set(tabs.compactMap { Int($0.indexLabel.dropFirst("Terminal ".count)) })
        var n = 1
        while inUse.contains(n) { n += 1 }
        // Inherit cwd from the currently-active pane in the currently-
        // selected tab so the new tab opens "where I am right now".
        // `tab-inherit-working-directory = false` suppresses it, leaving
        // the cwd to libghostty's `working-directory`.
        let inherits = Ghostty.App.shared?.inheritWorkingDirectory
            .applies(to: .tab) ?? true
        let inheritedCwd = inherits ? selectedTab?.paneTree.activePane?.cwd : nil
        clog("conterm: addTab inheritedCwd=\(inheritedCwd ?? "<nil>")")
        let tab = Tab(indexLabel: "Terminal \(n)", customTitle: title)
        if let firstPane = tab.paneTree.root.leaves().first {
            firstPane.surfaceContext = .tab
            firstPane.startingDir = inheritedCwd
        }
        withAnimation(Theme.Spring.crisp) {
            tabs.append(tab)
            selectedID = tab.id
        }
        focusActiveSurface()
        SoundEffects.shared.play(.tabAdd)
        return tab
    }

    /// Open a new tab and run `command` in its first pane. The command
    /// is sent once the pane's surface mounts (retry-poll, same as the
    /// palette's run-in-new-tab).
    @discardableResult
    func openTabRunning(command: String, title: String? = nil,
                        in dir: String? = nil) -> Tab {
        let inUse = Set(tabs.compactMap { Int($0.indexLabel.dropFirst("Terminal ".count)) })
        var n = 1
        while inUse.contains(n) { n += 1 }
        let tab = Tab(indexLabel: "Terminal \(n)", customTitle: title)
        if let firstPane = tab.paneTree.root.leaves().first {
            firstPane.surfaceContext = .tab
            firstPane.startingDir = dir
        }
        withAnimation(Theme.Spring.crisp) {
            tabs.append(tab)
            selectedID = tab.id
        }
        focusActiveSurface()
        SoundEffects.shared.play(.tabAdd)
        if let pane = tab.paneTree.activePane {
            Self.sendWhenMounted(pane, command: command)
        }
        return tab
    }

    /// Type a command into a pane as soon as its surface mounts
    /// (retry-poll — surfaces attach a few runloop ticks after the
    /// pane exists).
    private static func sendWhenMounted(_ pane: Pane, command: String,
                                        attempts: Int = 0) {
        if let ctrl = pane.controller {
            // Surface-mounted ≠ shell-ready: wait out the launch delay so a
            // slow rc doesn't swallow the command, then paste atomically.
            let delay = Preferences.resolvedLaunchDelay
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                ctrl.sendText(command)
                ctrl.sendReturn()
            }
            return
        }
        guard attempts < 40 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            Task { @MainActor in
                sendWhenMounted(pane, command: command, attempts: attempts + 1)
            }
        }
    }

    /// Open a new tab whose first pane starts in `dir` and immediately runs
    /// an agent CLI (`claude` / `opencode`). Backs the agents sidebar's
    /// "add agent" action.
    @discardableResult
    func openAgent(command: String, in dir: String) -> Tab {
        let leaf = (dir as NSString).lastPathComponent
        let tab = openTabRunning(command: command,
                                 title: leaf.isEmpty ? nil : leaf, in: dir)
        // A directory Claude has never seen stops on its trust prompt before
        // anything runs — no transcript, no phase, and a session that reads as
        // a dormant shell when it is in fact waiting on a person.
        if command.hasPrefix("claude"), !ClaudeProjects.isTrusted(dir),
           let pane = tab.paneTree.activePane {
            pane.awaitingTrust = true
            Self.clearTrustFlagWhenAnswered(pane, dir: dir)
        }
        return tab
    }

    /// Drop the trust flag once the session is running. Polled, because the
    /// signal is a transcript appearing on disk; it gives up after a couple of
    /// minutes so a prompt you walked away from doesn't want you forever.
    private static func clearTrustFlagWhenAnswered(_ pane: Pane, dir: String,
                                                   attemptsLeft: Int = 60) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak pane] in
            guard let pane, pane.awaitingTrust else { return }
            if pane.agent.phase != .idle || ClaudeProjects.isTrusted(dir) || attemptsLeft <= 0 {
                pane.awaitingTrust = false
                OrbitModel.shared.rebuild()
                return
            }
            clearTrustFlagWhenAnswered(pane, dir: dir, attemptsLeft: attemptsLeft - 1)
        }
    }

    func closeTab(_ tab: Tab) {
        guard let idx = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        // Draining the last tab closes the window. Route through the
        // window's close path (performClose → windowShouldClose) so its
        // confirmation runs BEFORE any teardown — a cancelled close must
        // not leave a half-emptied window. The willClose handler frees
        // this window's surfaces once the close actually commits.
        if tabs.count == 1 {
            ownWindow?.performClose(nil)
            return
        }
        // Free EVERY libghostty surface in this tab's pane tree NOW.
        // Without this, closing a tab only dropped the Swift objects
        // and relied on ARC/deinit to call ghostty_surface_free — but a
        // lingering reference (SwiftUI diff state, the host NSView)
        // keeps the SurfaceController alive, so the surface, its pty,
        // and its renderer/io threads leak forever. Over a long session
        // of opening/closing tabs these zombies pile up (11 live
        // surfaces for ~6 visible panes) → growing battery/energy cost.
        // `forceFreeSurface()` is idempotent, so the eventual deinit
        // calling it again is a safe no-op.
        for pane in tab.paneTree.root.leaves() {
            RemoteTranscriptMirror.shared.stop(paneID: pane.id)
            // Out of any cockpit dock or window it was mounted in first.
            PaneMounts.shared.forget(pane.id)
            pane.controller?.forceFreeSurface()
        }
        withAnimation(Theme.Spring.crisp) {
            tabs.remove(at: idx)
            if selectedID == tab.id {
                let next = min(idx, tabs.count - 1)
                selectedID = tabs[next].id
            }
        }
        // A closed pane sends no agent event, so presence is recounted here.
        AgentCenter.shared.noteAgentActivity()
        SoundEffects.shared.play(.tabRemove)
    }

    /// Push real visibility into every pane's renderer: a surface
    /// renders only while its tab is selected AND the window is at
    /// least partially on screen. All tabs stay mounted (their shells,
    /// ptys, and OSC callbacks keep running), but a hidden pane with
    /// streaming content — an agent mid-turn, a build, htop — would
    /// otherwise keep libghostty's Metal renderer and the compositor's
    /// glass re-blur busy at up to 60fps for pixels nobody can see.
    /// Driven by selectedID's didSet, WindowController's occlusion
    /// observer, and surface creation.
    /// Supersedes any pending deferred occlusion pause: a later sync
    /// (re-show, tab switch) bumps this so an earlier scheduled pause
    /// becomes a no-op without tracking DispatchWorkItems.
    private var occlusionGeneration = 0

    func syncSurfaceOcclusion() {
        let windowVisible = ownWindow?.occlusionState.contains(.visible) ?? true
        occlusionGeneration &+= 1
        if windowVisible {
            applySurfaceVisibility(windowVisible: true)
            return
        }
        // occlusionState briefly drops `.visible` for transient system
        // overlays — notably the green traffic-light tiling menu's
        // full-window preview. Pausing the renderer there blanks the
        // active terminal (translucent panes show the desktop through the
        // glass). Defer the pause and re-check: only a window that's still
        // hidden after a short settle is genuinely occluded (covered,
        // minimized, off-space) and worth pausing for battery.
        clog("conterm: window occluded — pause deferred 0.35s")
        let gen = occlusionGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.occlusionGeneration == gen else { return }
                let stillHidden = !(self.ownWindow?
                    .occlusionState.contains(.visible) ?? true)
                clog("conterm: occlusion re-check stillHidden=\(stillHidden)")
                self.applySurfaceVisibility(windowVisible: !stillHidden)
            }
        }
    }

    private func applySurfaceVisibility(windowVisible: Bool) {
        logVisibilityInputs(windowVisible: windowVisible)
        for tab in tabs {
            // Orbit takes over the pane frame, so the panes underneath are
            // fully covered — pause their renderers while it's the mode.
            let visible = windowVisible && tab.id == selectedID && !orbitOpen
            for pane in tab.paneTree.root.leaves() {
                // A pane mounted away from its tile — a dock card, a floating
                // window — is on screen even though the tree behind it isn't.
                // The registry is the one place that knows where every pane is,
                // across windows: without this its renderer stays paused and
                // the mount draws an empty black rectangle.
                pane.controller?.setVisible(
                    visible || PaneMounts.shared.isMountedAway(pane.id))
            }
        }
    }

    /// Record what this sync is about to decide from, but only when it
    /// changes at least one pane. Every pause of a visible pane has a
    /// reason among these four inputs; the log line pairs with the
    /// `surface PAUSED` line each controller writes.
    private func logVisibilityInputs(windowVisible: Bool) {
        guard DiagnosticLog.isEnabled else { return }
        let changes = tabs.contains { tab in
            let visible = windowVisible && tab.id == selectedID && !orbitOpen
            return tab.paneTree.root.leaves().contains { pane in
                guard let ctrl = pane.controller else { return false }
                return (visible || PaneMounts.shared.isMountedAway(pane.id)) != ctrl.isVisible
            }
        }
        guard changes else { return }
        clog("conterm: visibility sync window=\(windowVisible) "
             + "selected=\(selectedID.map { String($0.uuidString.prefix(8)) } ?? "none") "
             + "orbit=\(orbitOpen) asleep=\(PowerState.shared.isAsleep)")
    }

    /// Force a fresh frame for every on-screen surface. Used on wake:
    /// the renderer was paused across sleep, so its last presented frame
    /// is stale until cell content next changes.
    func forceRedrawVisibleSurfaces() {
        guard ownWindow?.occlusionState.contains(.visible) ?? true else { return }
        for tab in tabs {
            // The selected tab, plus any pane mounted away in a dock or a
            // floating window — a terminal docked from another tab is on
            // screen too, and leaving it out of the post-wake redraw left it
            // holding a frame from before the machine slept.
            let onScreen = tab.id == selectedID
            for pane in tab.paneTree.root.leaves()
            where onScreen || PaneMounts.shared.isMountedAway(pane.id) {
                pane.controller?.draw()
            }
        }
    }

    func select(_ id: UUID) {
        let changed = id != selectedID
        withAnimation(Theme.Spring.snappy) {
            selectedID = id
        }
        focusActiveSurface()
        // Only an actual switch ticks — re-selecting the current tab
        // (and flows that select before acting, like split) stays silent.
        if changed { SoundEffects.shared.play(.tabSwitch) }
    }

    /// Jump to a tab by its 1-based index. No-op when out of range. Hooked
    /// up to ⌘1..⌘9 in the AppDelegate event monitor.
    func selectTab(index: Int) {
        guard index >= 1, index <= tabs.count else { return }
        select(tabs[index - 1].id)
    }

    /// Focus a pane in the current tab by its 1-based depth-first index.
    /// Hooked up to ⌥1..⌥9 in the AppDelegate event monitor; the same
    /// index is shown in each pane's title-bar keybind chip.
    func selectPaneByIndex(_ n: Int) {
        guard let tab = selectedTab else { return }
        let leaves = tab.paneTree.root.leaves()
        guard n >= 1, n <= leaves.count else { return }
        if tab.paneTree.activePaneID != leaves[n - 1].id {
            SoundEffects.shared.play(.paneSwitch)
        }
        tab.paneTree.focus(leaves[n - 1])
        focusActiveSurface()
    }

    func togglePalette() {
        if paletteOpen {
            withAnimation(Theme.Spring.bouncy) { paletteOpen = false }
            SoundEffects.shared.play(.paletteClose)
        } else {
            presentPalette(in: .commands)
        }
    }

    /// Opens the palette already showing `mode`. The mode is set before the
    /// palette mounts: a mode switch during the open transition keeps the
    /// outgoing mode's search field alive beside the new one, and the field
    /// that claims the keyboard last can be the one being removed.
    private func presentPalette(in mode: PaletteMode) {
        paletteMode = mode
        paletteFocusedIndex = 0
        // Disarm hover so a stationary cursor over a palette row can't
        // steal focus from keyboard navigation. The hover flag re-arms on
        // the first real mouse movement (see AppDelegate.mouseMovedMonitor).
        NSCursor.setHiddenUntilMouseMoves(true)
        paletteHoverArmed = false
        NSApp.keyWindow?.acceptsMouseMovedEvents = true
        withAnimation(Theme.Spring.bouncy) { paletteOpen = true }
        SoundEffects.shared.play(.paletteOpen)
    }

    /// Open the palette straight into one of its lists, as the matching
    /// palette command does from the root.
    func openPalette(mode: PaletteMode) {
        if paletteOpen {
            withAnimation(Theme.Spring.soft) { paletteMode = mode }
            paletteFocusedIndex = 0
        } else {
            presentPalette(in: mode)
        }
    }

    /// A list's own shortcut: opens the palette on it, or closes the
    /// palette when that list is already showing.
    func togglePalette(mode: PaletteMode) {
        if paletteOpen && paletteMode == mode { togglePalette() }
        else { openPalette(mode: mode) }
    }

    enum OpenTarget { case finder, cursor, vscode }

    /// Open the active pane's directory in Finder or an editor. Beeps when
    /// the pane has no directory.
    func openCurrentDir(in target: OpenTarget) {
        guard let cwd = selectedTab?.paneTree.activePane?.cwd, !cwd.isEmpty else {
            NSSound.beep()
            return
        }
        switch target {
        case .finder:
            NSWorkspace.shared.open(URL(fileURLWithPath: cwd))
        case .cursor:
            // The `cursor` CLI on PATH when it's installed, else the app.
            let task = Process()
            task.launchPath = "/usr/bin/env"
            task.arguments = ["sh", "-c",
                "cursor \(shellQuote(cwd)) 2>/dev/null || open -a Cursor \(shellQuote(cwd))"]
            try? task.run()
        case .vscode:
            let task = Process()
            task.launchPath = "/usr/bin/env"
            task.arguments = ["sh", "-c",
                "code \(shellQuote(cwd)) 2>/dev/null || open -a 'Visual Studio Code' \(shellQuote(cwd))"]
            try? task.run()
        }
    }

    func renameTab(_ tab: Tab, to name: String) {
        tab.title = name
        tab.customTitle = true
    }

    /// Tab being renamed via the focused glass overlay (nil = closed).
    /// Rename moved out of an inline tab-bar TextField — that couldn't
    /// hold first responder against the terminal NSView + context-menu
    /// focus restoration. The overlay reuses the proven search/palette
    /// focus path instead.
    @Published var renameTarget: Tab?

    /// Tab-group rename overlay target. Same overlay pattern as tab
    /// rename, just for groups (the model lives in TabGroupStore).
    @Published var renameGroupID: UUID?

    func beginRenameGroup(_ groupID: UUID) {
        renameGroupID = groupID
        NSApp.keyWindow?.makeFirstResponder(nil)
    }

    func commitRenameGroup(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let gid = renameGroupID, !trimmed.isEmpty {
            TabGroupStore.shared.rename(gid, to: trimmed)
        }
        withAnimation(Theme.Spring.snappy) { renameGroupID = nil }
        focusActiveSurface()
    }

    func cancelRenameGroup() {
        withAnimation(Theme.Spring.snappy) { renameGroupID = nil }
        focusActiveSurface()
    }

    func beginRename(_ tab: Tab) {
        renameTarget = tab
        // Drop the terminal's first responder so the overlay's
        // TextField can take keyboard focus — same step ⌘K / ⌘F do.
        // tryClaimFocus is guarded against re-stealing it while the
        // rename overlay is open.
        NSApp.keyWindow?.makeFirstResponder(nil)
    }

    func commitRename(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let t = renameTarget, !trimmed.isEmpty {
            renameTab(t, to: trimmed)
        }
        withAnimation(Theme.Spring.snappy) { renameTarget = nil }
        focusActiveSurface()
    }

    func cancelRename() {
        withAnimation(Theme.Spring.snappy) { renameTarget = nil }
        focusActiveSurface()
    }

    /// Split the active pane in the selected tab.
    func splitSelected(direction axis: SplitAxis) {
        guard let tab = selectedTab else { return }
        tab.paneTree.split(axis: axis)
        focusActiveSurface()
        // After SwiftUI commits the tree restructure (one async hop)
        // and AppKit finishes the reparent layout pass (second hop),
        // refresh every surface in the tab. The old pane's
        // CAMetalLayer can read as blank post-reparent if libghostty's
        // renderer doesn't know to redraw — `refresh()` marks the
        // surface dirty so the renderer thread paints on next tick.
        DispatchQueue.main.async {
            DispatchQueue.main.async {
                for p in tab.paneTree.root.leaves() {
                    p.controller?.refresh()
                }
            }
        }
    }

    /// ⌘W semantic: close just the active pane if the tab is split;
    /// otherwise close the whole tab.
    func closeActivePaneOrTab() {
        guard let tab = selectedTab else { return }
        closePane(tab: tab, paneID: tab.paneTree.activePaneID)
    }

    /// Close a specific pane (by id) in a specific tab. Used by ⌘W and
    /// by libghostty's close_surface_cb (shell exits via `exit`).
    /// Cascades to closing the tab if no panes remain; cascades to
    /// terminating the app if no tabs remain.
    func closePane(tab: Tab, paneID: UUID) {
        RemoteTranscriptMirror.shared.stop(paneID: paneID)
        let stillAlive = tab.paneTree.closePane(id: paneID)
        if stillAlive {
            // The tab's dot and app-wide presence drop the closed pane's agent.
            tab.recomputeAgentPhase()
        } else {
            closeTab(tab)
        }
        focusActiveSurface()
    }

    /// Walks down to the active tab → active pane → SurfaceView and
    /// pulls AppKit's first-responder there. After a split, the new
    /// pane's SurfaceView may not be mounted in the window yet by the
    /// time we first run, so we retry frequently for the first 300ms,
    /// then sparser checks at
    /// 500ms / 800ms / 1200ms to re-claim focus if something steals
    /// it (e.g. a stray becomeFirstResponder during the rebuild).
    /// Without these guards, typing immediately after ⌘D sometimes
    /// produces the macOS no-first-responder "blip" sound.
    func focusActiveSurface() {
        // Capture the current activePaneID so we can verify it
        // hasn't changed by the time a delayed verification fires
        // (otherwise we'd fight focus changes from selectTab,
        // tap-on-pane, etc.).
        guard let tab = selectedTab else { return }
        let targetPaneID = tab.paneTree.activePaneID
        // Tight burst for the first ~300ms covering SwiftUI rebuild,
        // then sparser verifications to catch stolen focus.
        let checkpoints: [TimeInterval] = [
            0, 0.03, 0.06, 0.10, 0.15, 0.22, 0.30,
            0.50, 0.80, 1.20,
        ]
        for delay in checkpoints {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.tryClaimFocus(targetPaneID: targetPaneID)
            }
        }
    }

    private func tryClaimFocus(targetPaneID: UUID) {
        // Bail if any modal-ish overlay is currently open. Without this
        // check, a focus retry scheduled by the *previous* close (e.g.
        // closing search) can fire after the user has *re-opened* the
        // overlay, pulling focus back to the surface and making typing
        // land in the terminal instead of the overlay's TextField.
        // Bail while any focused overlay owns the keyboard, otherwise a
        // stray focus retry yanks first responder back to the terminal
        // and typing lands there instead of the overlay's TextField.
        if paletteOpen || settingsOpen || searchOpen || setupWizardVisible
           || renameTarget != nil || renameGroupID != nil {
            return
        }
        guard let tab = selectedTab,
              // Bail if the active pane changed mid-retry — don't
              // fight against legitimate focus changes.
              tab.paneTree.activePaneID == targetPaneID,
              let pane = tab.paneTree.activePane,
              let view = pane.controller?.view,
              let window = view.window,
              window.isKeyWindow
        else { return }
        if window.firstResponder === view { return }
        window.makeFirstResponder(view)
    }
}
