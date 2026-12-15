import UIKit
import WebKit

/// BTA (Below The Article) Feed View.
///
/// Embeds the Audienzz BTA feed widget in a `WKWebView`, auto-resizes to fit its
/// content, and automatically tracks analytics events.
///
/// ## Basic usage
///
/// ```swift
/// // AppDelegate.application(_:didFinishLaunchingWithOptions:) — once
/// BtaSdk.initialize(publisherId: "your-publisher-id")
///
/// // Set delegate (e.g. in viewDidLoad)
/// btaFeedView.delegate = self
///
/// // Load every time the screen appears
/// override func viewWillAppear(_ animated: Bool) {
///     super.viewWillAppear(animated)
///     btaFeedView.load(btaFeedId: "your-bta-feed-id")
/// }
///
/// // Tear down
/// override func viewWillDisappear(_ animated: Bool) {
///     super.viewWillDisappear(animated)
///     btaFeedView.destroy()
/// }
/// ```
public final class BtaFeedView: UIView {

    // MARK: - Public

    /// Delegate for feed events. Can be set or replaced at any time.
    public weak var delegate: BtaFeedDelegate?

    // MARK: - Private

    private var webView: WKWebView!
    private var heightConstraint: NSLayoutConstraint!

    private var currentFeedId: String?
    private var viewableImpressionFired = false
    private var feedLoadedFired = false

    /// When `true`, the next ``load(btaFeedId:debug:mockRecommendations:)`` call with the same
    /// feed ID is skipped. Set just before presenting ``BtaWebViewController`` so the
    /// `viewWillAppear → load()` cycle on return does not reload the feed.
    private var suppressNextLoad = false

    /// Stored so we can recover after a WKWebView content-process termination.
    private struct LoadParams {
        let btaFeedId: String
        let pageUrl: String
        let debug: Bool
        let mockRecommendations: Bool
        let mockAds: Bool
        let isDarkMode: Bool?
        let isLoadingHolderEnabled: Bool
        let fontStyleUrls: [String]
        let lazyLoad: Bool
    }
    private var lastLoadParams: LoadParams?

    /// When non-nil, a fresh ``load(...)`` has been deferred because the feed is not yet within
    /// ``lazyLoadMarginScreens`` screens of the viewport. The WebView content (which runs the feed's
    /// ad auction and fires impressions on load) is not loaded until the user scrolls near it, so a
    /// feed far below the article doesn't burn impressions while off screen. Committed from the
    /// viewability timer by ``commitPendingLoadIfVisible()``.
    private var pendingLoadParams: LoadParams?

    /// While > 0, a ``reload()`` is in progress and the view height must not shrink below
    /// this value — it holds the pre-reload height so the feed doesn't collapse to ~0 while
    /// the new (blank-then-growing) content loads. Released once the new content grows back
    /// to this height, or by a timeout for a genuinely shorter feed.
    private var reloadHeightFloor: CGFloat = 0

    /// Max time the reload height floor is held before settling to the new height.
    private static let reloadFloorTimeout: TimeInterval = 1.5

    /// Single-flight latch for blank-feed recovery, so the process-termination handler and
    /// the blank-on-return branch can't both reload at once. Cleared once content returns.
    private var isRecovering = false

    /// Whether the currently-loaded page was given a resolved (valid, GDPR-complete) consent. Used
    /// to tell "no CMP on first load" apart from "consent cleared on an existing page".
    private var consentWasResolved = false

    /// Whether the `__tcfapi` bridge was injected into the current page at load time. The feed's
    /// Prebid configures consent management only at init and only if the bridge already exists, so
    /// consent arriving on a page that loaded without the bridge needs a reload, not a runtime
    /// injection.
    private var bridgeInjectedAtLoad = false

    /// While true (the ~1s window right after returning from an article), height updates may
    /// only GROW — never shrink. Prevents a transient under-reported height from clipping the
    /// (complete) feed as the WKWebView repaints on-screen.
    private var returnGrowGuardActive = false

    /// Centered spinner shown over the reserved height during the initial load.
    private let loadingIndicator = UIActivityIndicatorView(style: .medium)

    /// True while the initial-load spinner is shown (height reserved, not 0).
    private var isLoading = false

    /// Bumped per load so a stale loading timeout can't collapse a newer load.
    private var loadGeneration = 0

    /// Last laid-out width, to detect orientation/size changes and re-measure the height.
    private var lastLaidOutWidth: CGFloat = 0

    /// Delays (seconds) at which the feed is re-measured after a width change settles.
    private static let resizeRemeasureDelays: [TimeInterval] = [0, 0.1, 0.3]

    /// Reserved height shown with a spinner during the initial load.
    private static let loadingHeight: CGFloat = 120

    /// Max time the loading spinner shows before collapsing if no content arrives.
    private static let loadingTimeout: TimeInterval = 10

    /// How close (in multiples of the screen height) the feed must be to the viewport before a lazy
    /// load is committed. 1.0 ⇒ the feed loads once it is within one screen of the visible area, so
    /// content is ready by the time the user scrolls it into view.
    private static let lazyLoadMarginScreens: CGFloat = 1.0

    private var viewabilityTimer: Timer?
    private var bridge: BtaJsBridge?

    // MARK: - Init

    public override init(frame: CGRect) {
        super.init(frame: frame)
        setupWebView()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupWebView()
    }

    // MARK: - Public API

    /// Load the BTA feed. Call every time the publisher's screen appears
    /// (e.g. from `viewWillAppear`).
    ///
    /// If the user is returning from ``BtaWebViewController`` for the same feed ID,
    /// the reload is suppressed automatically — the WebView keeps its existing content.
    ///
    /// Fires a `btafeed.pageview` analytics event on every real load.
    ///
    /// - Parameters:
    ///   - btaFeedId: The feed identifier provided by Audienzz.
    ///   - pageUrl: The canonical URL of the article/page hosting the feed.
    ///              Used by the feed widget for contextual recommendations.
    ///   - debug: Enable the feed widget's debug logging (**testing only; must be `false` in
    ///     production**). This does **not** show a test ad — use `mockAds` for that.
    ///   - mockRecommendations: Show mock (fake) recommendations instead of real ones
    ///     (**testing only; must be `false` in production and to see real content**).
    ///   - mockAds: Show mock/test ad creatives (the violet test banner) instead of running the
    ///     real ad auction. Useful for verifying ad slots in test builds where real demand won't
    ///     fill (**testing only; must be `false` in production and to see real ads**).
    ///   - isDarkMode: Override the color scheme: `true` forces dark theme, `false` forces
    ///     light theme, `nil` (default) auto-detects from the system via `prefers-color-scheme`.
    ///   - isLoadingHolderEnabled: When `true` (default), the SDK reserves height and shows a
    ///     loading spinner during the initial load. Set `false` to suppress it and show your
    ///     own loading placeholder instead (the feed stays at 0 height until content arrives).
    ///   - fontStyleUrls: Font stylesheet URLs (containing `@font-face` rules) injected at the
    ///     document level so the fonts are usable inside the feed's Shadow DOM. Defaults to the
    ///     standard AdConsole fonts (``defaultFontStyleUrls``); pass your own URLs to override, or
    ///     an empty array to disable.
    ///   - lazyLoad: When `true` (default), the feed's content (and therefore its ad auction and
    ///     impressions) is only loaded once the view scrolls to within ~1 screen of the viewport.
    ///     Because the BTA feed renders as a single full-height WebView, loading it while it is far
    ///     below the article would count every ad as seen immediately; deferring the load until it
    ///     is near the viewport avoids that. Set `false` to restore the old eager-load behavior.
    public func load(
        btaFeedId: String,
        pageUrl: String,
        debug: Bool = false,
        mockRecommendations: Bool = false,
        mockAds: Bool = false,
        isDarkMode: Bool? = nil,
        isLoadingHolderEnabled: Bool = true,
        fontStyleUrls: [String] = BtaFeedView.defaultFontStyleUrls,
        lazyLoad: Bool = true
    ) {
        // destroy() (called from viewWillDisappear) removes the consent observer, so restart it on
        // every load() — otherwise consent changes stop reaching the WebView after the first return.
        startConsentObserver()

        // Suppress reload when returning from the ad/article WebView for the same feed.
        // Still re-attach bridge handlers — destroy() may have removed them when the
        // fullscreen modal caused viewWillDisappear to fire on the parent view controller.
        if suppressNextLoad && btaFeedId == currentFeedId {
            suppressNextLoad = false
            rebuildBridge(btaFeedId: btaFeedId)
            // Reconcile current consent into the preserved page (it may have changed while away).
            pushConsentUpdate()
            // The WKWebView content is preserved and was already correctly sized before we left.
            // While it repaints coming back on-screen it can transiently under-report its height,
            // which would clip the (complete) feed and get worse over the settle passes — so guard
            // the return window to GROW-ONLY: re-measure to catch any growth, but never shrink.
            beginReturnGrowGuard()
            remeasureAfterReturn(attempt: 0)
            return
        }
        suppressNextLoad = false
        isRecovering = false // a fresh, user-initiated load supersedes any recovery
        returnGrowGuardActive = false // ...and supersedes the return grow-guard
        performLoad(
            LoadParams(btaFeedId: btaFeedId, pageUrl: pageUrl, debug: debug, mockRecommendations: mockRecommendations, mockAds: mockAds, isDarkMode: isDarkMode, isLoadingHolderEnabled: isLoadingHolderEnabled, fontStyleUrls: fontStyleUrls, lazyLoad: lazyLoad),
            resetHeight: true
        )
    }

    /// Reload the feed content in place — fetches fresh recommendations without first
    /// collapsing the view height to 0, so there is no blank flash or layout jump. The
    /// pre-reload height is held while the new content loads and only settles to the new
    /// size once it has rendered, so the feed does not visibly jump.
    ///
    /// Use this when your app refreshes page content (e.g. on back navigation) and you
    /// want new recommendations without the initial-load height reset. Replays the most
    /// recent ``load(btaFeedId:pageUrl:debug:mockRecommendations:isDarkMode:)`` parameters;
    /// no-op if `load` has never been called.
    public func reload() {
        guard let params = lastLoadParams else { return }
        // Skip the suppress-on-return flag — this is an explicit content refresh.
        suppressNextLoad = false
        // Hold the current height so the feed doesn't collapse while the new content
        // loads (the fresh page reports a near-zero height before the feed renders).
        reloadHeightFloor = heightConstraint.constant
        performLoad(params, resetHeight: false)
        // Safety net: release the floor after a max wait so a genuinely shorter feed
        // settles to its true (smaller) height even if it never reaches the old one.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.reloadFloorTimeout) { [weak self] in
            self?.releaseReloadFloor()
        }
    }

    /// Drop the reload height floor and settle to the new content's true height.
    private func releaseReloadFloor() {
        guard reloadHeightFloor > 0 else { return }
        reloadHeightFloor = 0
        webView.evaluateJavaScript(Self.robustHeightJS) { [weak self] result, _ in
            guard let self else { return }
            let height: CGFloat
            if let d = result as? Double { height = CGFloat(d) }
            else if let n = result as? NSNumber { height = CGFloat(n.doubleValue) }
            else { return }
            if height > 0 { self.updateHeight(height) }
        }
    }

    /// Height query used everywhere the SDK measures the feed. Uses the BODY content height,
    /// not `documentElement`, whose scrollHeight is clamped to the viewport/frame height and so
    /// can never report shorter than the current frame — which leaves a huge gap after the feed
    /// shrinks (e.g. rotating to a shorter landscape layout) and can also clip it.
    private static let robustHeightJS =
        "document.body ? Math.max(document.body.scrollHeight, document.body.offsetHeight) : 0"

    /// Delays (seconds) at which the feed is re-measured after returning from an article,
    /// so a stale or still-settling layout is corrected rather than left clipped.
    private static let returnRemeasureDelays: [TimeInterval] = [0, 0.15, 0.4, 0.8]

    /// How long height updates stay grow-only after returning from an article (covers the
    /// re-measure passes above plus a small buffer).
    private static let returnGrowGuardDuration: TimeInterval = 1.2

    /// Re-measure the feed after returning from the fullscreen article, across several settling
    /// passes, so a stale or clipped height is corrected. Does NOT reload on an early zero reading
    /// — the WKWebView often reports a transient 0 height while it repaints on returning on-screen,
    /// and reloading then would cause an unnecessary "new load"/jump. Only if the feed is *still*
    /// blank after every settle pass do we treat it as a discarded process and reload in place.
    private func remeasureAfterReturn(attempt: Int) {
        webView.evaluateJavaScript(Self.robustHeightJS) { [weak self] result, _ in
            guard let self else { return }
            var height: CGFloat = 0
            if let d = result as? Double { height = CGFloat(d) }
            else if let n = result as? NSNumber { height = CGFloat(n.doubleValue) }

            if height > 0 {
                self.updateHeight(height)
            }

            let next = attempt + 1
            if next < Self.returnRemeasureDelays.count {
                // Keep re-measuring — a transient 0 now may become the real height shortly.
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.returnRemeasureDelays[next]) { [weak self] in
                    self?.remeasureAfterReturn(attempt: next)
                }
            } else if height <= 0 {
                // Still blank after the final settle pass → the content process was almost
                // certainly discarded. Reload once, holding the height so it doesn't collapse.
                guard !self.isRecovering, let params = self.lastLoadParams else { return }
                self.isRecovering = true
                self.reloadHeightFloor = self.heightConstraint.constant
                self.performLoad(params, resetHeight: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.reloadFloorTimeout) { [weak self] in
                    self?.releaseReloadFloor()
                }
            }
        }
    }

    private func performLoad(_ params: LoadParams, resetHeight: Bool) {
        currentFeedId = params.btaFeedId
        lastLoadParams = params
        viewableImpressionFired = false
        feedLoadedFired = false

        BtaEventTracker.shared.track(BtaEvent(type: .pageView, btaFeedId: params.btaFeedId))

        // The viewability timer also drives the lazy-load commit, so start it before any defer.
        startViewabilityTimer()

        // Lazy load: on a fresh load, if the feed is not yet within ~1 screen of the viewport,
        // defer the actual WebView load (which runs the ad auction and fires impressions) until
        // the user scrolls near it. A reload (resetHeight == false) is an in-place refresh of
        // already-visible content, so it always loads immediately.
        if resetHeight && params.lazyLoad && !isWithinLoadMargin() {
            pendingLoadParams = params
            reloadHeightFloor = 0
            updateHeight(0)
            return
        }
        pendingLoadParams = nil
        commitLoad(params, resetHeight: resetHeight)
    }

    /// Actually load the feed HTML into the WebView (runs the ad auction). Split from
    /// ``performLoad(_:resetHeight:)`` so a lazy load can be deferred until the feed nears the viewport.
    private func commitLoad(_ params: LoadParams, resetHeight: Bool) {
        pendingLoadParams = nil
        // On a full load, show the loading state (reserved height + spinner) instead of
        // collapsing to 0 — unless the publisher opted out to show their own placeholder;
        // on a reload the floor (set by reload()) keeps the current height.
        if resetHeight {
            reloadHeightFloor = 0
            if params.isLoadingHolderEnabled {
                setLoading(true)
            } else {
                updateHeight(0)
            }
        }

        rebuildBridge(btaFeedId: params.btaFeedId)

        let html = buildHTML(
            feedId: params.btaFeedId,
            pageUrl: params.pageUrl,
            debug: params.debug,
            mockRecommendations: params.mockRecommendations,
            mockAds: params.mockAds,
            isDarkMode: params.isDarkMode,
            fontStyleUrls: params.fontStyleUrls
        )
        // Record consent state at load: whether the bridge was injected (so Prebid configured
        // consent management), and whether a resolved consent was present.
        bridgeInjectedAtLoad = BtaConsent.hasCmpData
        consentWasResolved = bridgeInjectedAtLoad && BtaConsent.updateSnapshot.ready
        // Use the hosting page URL as the WebView base so window.location (and bidder rd_ref, e.g.
        // AppNexus) reflect the article's origin rather than the CDN — otherwise bidders reject
        // cdn.adnz.co as the page and return no fill. Falls back to the CDN when no valid pageUrl.
        let baseURL = URL(string: params.pageUrl).flatMap { ($0.scheme?.hasPrefix("http") == true) ? $0 : nil }
            ?? URL(string: Self.cdnBaseURL)
        webView.loadHTMLString(html, baseURL: baseURL)
    }

    /// Release resources. Call from `viewWillDisappear` or the owning object's `deinit`.
    public func destroy() {
        pendingLoadParams = nil
        stopViewabilityTimer()
        stopConsentObserver()
        // When navigating to an article, suppress in-progress resource loads being cancelled —
        // the WebView should keep its content intact so returning looks seamless.
        if !suppressNextLoad {
            webView.stopLoading()
        }
        removeBridgeHandlers()
        bridge = nil
    }

    // MARK: - Intrinsic content size

    public override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: heightConstraint.constant)
    }

    // MARK: - Layout

    public override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width
        guard width > 0 else { return }
        if lastLaidOutWidth == 0 {
            // First layout — the load flow measures the initial height; just record the width.
            lastLaidOutWidth = width
            return
        }
        guard width != lastLaidOutWidth else { return }
        // Width changed (e.g. orientation change): the content reflows to the new width, so
        // its height changes. Re-measure and apply it — no reload() needed by the publisher.
        lastLaidOutWidth = width
        remeasureAfterResize(attempt: 0)
    }

    /// Re-measure the feed after a width change settles and apply the true height (which may
    /// grow or shrink). Unlike the return path, this never reloads and never holds a floor —
    /// on rotation we want to follow the real new height in both directions.
    private func remeasureAfterResize(attempt: Int) {
        guard currentFeedId != nil, !isLoading else { return }
        webView.evaluateJavaScript(Self.robustHeightJS) { [weak self] result, _ in
            guard let self else { return }
            var height: CGFloat = 0
            if let d = result as? Double { height = CGFloat(d) }
            else if let n = result as? NSNumber { height = CGFloat(n.doubleValue) }
            if height > 0 { self.updateHeight(height) }
            let next = attempt + 1
            if next < Self.resizeRemeasureDelays.count {
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.resizeRemeasureDelays[next]) { [weak self] in
                    self?.remeasureAfterResize(attempt: next)
                }
            }
        }
    }

    // MARK: - Setup

    private func setupWebView() {
        let config = WKWebViewConfiguration()
        // Allow inline media and autoplay for video/audio ad units.
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []

        webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        // Disable internal scrolling; the parent UIScrollView handles all scrolling.
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.translatesAutoresizingMaskIntoConstraints = false

        addSubview(webView)

        heightConstraint = webView.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: topAnchor),
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
            heightConstraint,
        ])

        // Centered loading spinner, shown over the reserved height during the initial load.
        loadingIndicator.hidesWhenStopped = true
        loadingIndicator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(loadingIndicator)
        NSLayoutConstraint.activate([
            loadingIndicator.centerXAnchor.constraint(equalTo: centerXAnchor),
            loadingIndicator.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        startConsentObserver()
    }

    // MARK: - Consent observer

    private var consentObserver: NSObjectProtocol?
    private var consentPushWorkItem: DispatchWorkItem?

    /// Watches `UserDefaults` for CMP consent changes and pushes them to the live bridge (debounced)
    /// so withdrawn/updated consent reaches in-page auctions without a full reload.
    private func startConsentObserver() {
        guard consentObserver == nil else { return } // idempotent — safe to call on every load()
        consentObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            self.consentPushWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.pushConsentUpdate() }
            self.consentPushWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
        }
    }

    private func stopConsentObserver() {
        consentPushWorkItem?.cancel()
        consentPushWorkItem = nil
        if let observer = consentObserver {
            NotificationCenter.default.removeObserver(observer)
            consentObserver = nil
        }
    }

    deinit {
        stopConsentObserver()
    }

    /// Toggle the initial-load loading state. When enabled, reserves ``loadingHeight`` and
    /// shows a centered spinner instead of collapsing to 0; a timeout collapses it if content
    /// never arrives, so there is no permanent dead space.
    private func setLoading(_ loading: Bool) {
        isLoading = loading
        if loading {
            loadingIndicator.startAnimating()
            updateHeight(Self.loadingHeight)
            loadGeneration += 1
            let generation = loadGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.loadingTimeout) { [weak self] in
                guard let self, self.isLoading, generation == self.loadGeneration else { return }
                self.setLoading(false)
                self.updateHeight(0)
            }
        } else {
            loadingIndicator.stopAnimating()
        }
    }

    // MARK: - Bridge management

    private func rebuildBridge(btaFeedId: String) {
        removeBridgeHandlers()

        let newBridge = BtaJsBridge(btaFeedId: btaFeedId, delegate: delegate, feedView: self)

        newBridge.onHeightChanged = { [weak self] height in
            guard let self else { return }
            // While the loading state is shown, ignore empty-height reports (the page reports
            // ~0 until the feed renders); switch to real content on the first non-zero height.
            if self.isLoading {
                if height <= 0 { return }
                self.setLoading(false)
            }
            if self.reloadHeightFloor > 0 {
                // Mid-reload: never shrink below the pre-reload height. Once the new
                // content grows back to it, following the true height is safe again.
                self.updateHeight(max(height, self.reloadHeightFloor))
                if height >= self.reloadHeightFloor { self.reloadHeightFloor = 0 }
            } else {
                self.updateHeight(height)
            }
            // Content is back — any in-flight blank-feed recovery is done.
            if height > 0 { self.isRecovering = false }
            // Fire didLoad the first time real content appears (height > 0).
            if height > 0 && !self.feedLoadedFired {
                self.feedLoadedFired = true
                self.delegate?.btaFeedViewDidLoad(self)
            }
            if !self.viewableImpressionFired {
                self.checkViewabilityAndTrack()
            }
        }
        newBridge.onFeedLoaded = { /* JS SDK initialised — btaFeedViewDidLoad fires on first non-zero height */ }
        newBridge.onFeedError = { [weak self] error in
            guard let self else { return }
            // No content will render — clear the loading state and collapse.
            if self.isLoading {
                self.setLoading(false)
                self.updateHeight(0)
            }
            self.delegate?.btaFeedView(self, didFailWithError: error)
        }
        newBridge.onWillNavigateAway = { [weak self] in
            self?.suppressNextLoad = true
        }

        // Use the weak wrapper to avoid the WKUserContentController retain cycle.
        let weakHandler = WeakScriptMessageHandler(newBridge)
        let ucc = webView.configuration.userContentController
        BtaJsBridge.messageHandlerNames.forEach { name in
            ucc.add(weakHandler, name: name)
        }

        bridge = newBridge
    }

    private func removeBridgeHandlers() {
        let ucc = webView.configuration.userContentController
        BtaJsBridge.messageHandlerNames.forEach { name in
            ucc.removeScriptMessageHandler(forName: name)
        }
    }

    // MARK: - Height

    /// Enable grow-only height updates for a short window after returning from an article,
    /// so a transient under-reported height can't clip the complete feed.
    private func beginReturnGrowGuard() {
        returnGrowGuardActive = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.returnGrowGuardDuration) { [weak self] in
            self?.returnGrowGuardActive = false
        }
    }

    private func updateHeight(_ height: CGFloat) {
        // Just after returning from an article the feed is already correctly sized; ignore any
        // shrink (a transient under-report) so the complete feed can't be clipped. Growth is fine.
        if returnGrowGuardActive && height < heightConstraint.constant { return }
        guard heightConstraint.constant != height else { return }
        heightConstraint.constant = height
        invalidateIntrinsicContentSize()
        // Apply immediately (no animation). The feed re-measures many times as items and
        // images render, so animating each change makes it visibly grow/bounce up from the
        // bottom on first load; snapping to content height reads as normal top-down filling.
        delegate?.btaFeedView(self, didUpdateHeight: height)
    }

    // MARK: - Viewable impression

    /// Polls visibility at 100 ms intervals — to commit a deferred lazy load once the feed nears
    /// the viewport, and to fire the viewable impression once ≥50 % of the view is on screen.
    private func startViewabilityTimer() {
        stopViewabilityTimer()
        viewabilityTimer = Timer.scheduledTimer(
            withTimeInterval: 0.1,
            repeats: true
        ) { [weak self] _ in
            self?.commitPendingLoadIfVisible()
            self?.checkViewabilityAndTrack()
        }
    }

    /// Commit a deferred lazy load once the feed scrolls within ``lazyLoadMarginScreens`` screens
    /// of the viewport. No-op if nothing is pending or the view is still too far away.
    private func commitPendingLoadIfVisible() {
        guard let params = pendingLoadParams, isWithinLoadMargin() else { return }
        commitLoad(params, resetHeight: true)
    }

    /// Whether the feed is within ``lazyLoadMarginScreens`` screens of the visible viewport. Used
    /// to decide when a lazy load is close enough to commit. Works even while the view is collapsed
    /// to 0 height (before the feed loads): the view's top in the window is compared against the
    /// window bounds expanded by one screen-height on each side.
    private func isWithinLoadMargin() -> Bool {
        guard let window else { return false }
        let screenH = window.bounds.height
        guard screenH > 0 else { return false }
        let top = convert(CGPoint.zero, to: window).y
        let viewH = max(bounds.height, 0)
        let margin = screenH * Self.lazyLoadMarginScreens
        return top <= screenH + margin && (top + viewH) >= -margin
    }

    private func stopViewabilityTimer() {
        viewabilityTimer?.invalidate()
        viewabilityTimer = nil
    }

    private func checkViewabilityAndTrack() {
        guard let feedId = currentFeedId, !viewableImpressionFired else {
            stopViewabilityTimer()
            return
        }
        guard let window else { return }

        let frameInWindow = convert(bounds, to: window)
        let intersection = frameInWindow.intersection(window.bounds)
        guard !intersection.isNull, !intersection.isEmpty else { return }

        let visibleArea = intersection.width * intersection.height
        let totalArea   = bounds.width * bounds.height
        guard totalArea > 0, visibleArea / totalArea >= 0.5 else { return }

        viewableImpressionFired = true
        stopViewabilityTimer()
        BtaEventTracker.shared.track(BtaEvent(type: .viewableImpression, btaFeedId: feedId))
    }

    // MARK: - HTML template

    private func buildHTML(feedId: String, pageUrl: String, debug: Bool, mockRecommendations: Bool, mockAds: Bool, isDarkMode: Bool?, fontStyleUrls: [String]) -> String {
        let debugLine = debug ? "debug: true," : ""
        let mockLine  = mockRecommendations ? "mockRecommendations: true," : ""
        let mockAdsLine = mockAds ? "mockAds: true," : ""
        let darkLine: String
        switch isDarkMode {
        case .some(true):  darkLine = "forceDarkTheme: true,"
        case .some(false): darkLine = ""
        case .none:        darkLine = "isDarkThemeSupported: true,"
        }

        // Inject the publisher's font stylesheets at the DOCUMENT level, so their @font-face
        // rules are registered globally and are usable inside the feed's Shadow DOM. Android's
        // (older) WebView ignores @font-face declared inside a shadow root, so a document-level
        // <link> is what makes the custom fonts render there.
        let fontLinks = fontStyleUrls
            .map { "<link rel=\"stylesheet\" href=\"\(Self.htmlAttributeEscaped($0))\" />" }
            .joined(separator: "\n            ")

        // NOTE: On iOS, WKWebView JS height is already in UIKit points (no scale factor needed).
        // NOTE: Uses plain function() syntax and var for broad WebView compatibility.
        return """
        <!doctype html>
        <html lang="en">
        <head>
            <base target="_parent" />
            <meta charset="UTF-8" />
            <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0" />
            \(Self.tcfConsentScript())
            \(fontLinks)
            <style>
                * { margin: 0; padding: 0; box-sizing: border-box; }
                html, body { overflow: hidden; width: 100%; }
            </style>
        </head>
        <body>
            <script type="text/javascript">
                window.adnzBtaFeed = window.adnzBtaFeed || {};
                window.adnzBtaFeed.queue = window.adnzBtaFeed.queue || [];
                window.adnzBtaFeed.queue.push(function() {
                    try {
                        window.adnzBtaFeed.start({
                            btaFeedId: '\(feedId)',
                            url: '\(pageUrl)',
                            webview: true,
                            \(debugLine)
                            \(mockLine)
                            \(mockAdsLine)
                            \(darkLine)
                            onArticleClick: function(payload) {
                                payload.event.preventDefault();
                                window.webkit.messageHandlers.onArticleClick.postMessage({
                                    article: payload.article,
                                    btaFeedId: payload.btaFeedId,
                                    index: payload.index
                                });
                            },
                            onAdClick: function(payload) {
                                payload.event.preventDefault();
                                var unit = payload.adUnit || {};
                                var ad   = unit.ad || {};
                                var url = ad.clickUrl || ad.url
                                       || unit.clickUrl || unit.url || unit.destinationUrl
                                       || unit.targetUrl || unit.href
                                       || payload.clickUrl || payload.url || '';
                                window.webkit.messageHandlers.onAdClick.postMessage({
                                    adUnit: unit,
                                    url: url,
                                    btaFeedId: payload.btaFeedId,
                                    index: payload.index
                                });
                            },
                            onNativeAdClick: function(payload) {
                                payload.event.preventDefault();
                                var unit = payload.adUnit || {};
                                var ad   = unit.ad || {};
                                var url = ad.clickUrl || ad.url
                                       || unit.clickUrl || unit.url || unit.destinationUrl
                                       || unit.targetUrl || unit.href
                                       || payload.clickUrl || payload.url || '';
                                window.webkit.messageHandlers.onNativeAdClick.postMessage({
                                    adUnit: unit,
                                    url: url,
                                    btaFeedId: payload.btaFeedId,
                                    index: payload.index
                                });
                            },
                            onAdImpression: function(payload) {
                                window.webkit.messageHandlers.onAdImpression.postMessage({
                                    adUnit: payload.adUnit,
                                    btaFeedId: payload.btaFeedId,
                                    index: payload.index
                                });
                            },
                            onArticleImpression: function(payload) {
                                window.webkit.messageHandlers.onArticleImpression.postMessage({
                                    article: payload.article,
                                    btaFeedId: payload.btaFeedId,
                                    index: payload.index
                                });
                            },
                            onError: function(error) {
                                var msg = error && error.message ? error.message
                                        : (typeof error === 'string' ? error : 'Feed error');
                                window.webkit.messageHandlers.onFeedError.postMessage(msg);
                            }
                        });
                    } catch (e) {
                        window.webkit.messageHandlers.onFeedError.postMessage(
                            'Failed to start feed: ' + (e && e.message ? e.message : String(e))
                        );
                        return;
                    }

                    // Measure the BODY content height (not documentElement, whose scrollHeight is
                    // clamped to the viewport/frame and so can't shrink — leaving a huge gap after
                    // the feed gets shorter, e.g. rotating to landscape).
                    function reportHeight() {
                        var body = document.body;
                        var h = body ? Math.max(body.scrollHeight, body.offsetHeight) : 0;
                        window.webkit.messageHandlers.onContentHeightChanged.postMessage(h);
                    }

                    if (window.ResizeObserver) {
                        var ro = new ResizeObserver(function() { reportHeight(); });
                        ro.observe(document.documentElement);
                        if (document.body) ro.observe(document.body);
                    } else {
                        new MutationObserver(function() { reportHeight(); })
                            .observe(document.body, {
                                childList: true, subtree: true, attributes: true
                            });
                    }
                    // Re-measure once every image has decoded — recommendation teasers are
                    // added dynamically, so their loads can expand the layout after first paint.
                    window.addEventListener('load', function() { reportHeight(); });
                    document.addEventListener('load', function(e) {
                        if (e.target && e.target.tagName === 'IMG') reportHeight();
                    }, true);
                    reportHeight();
                });
            </script>
            <script async src="\(Self.cdnBaseURL)bta-feed/index.js"
                onerror="window.webkit.messageHandlers.onFeedError.postMessage('Failed to load BTA feed script')"></script>
        </body>
        </html>
        """
    }

    // MARK: - Constants

    static let cdnBaseURL = "https://cdn.adnz.co/"

    /// Font stylesheets injected at the document level by default so the standard AdConsole fonts
    /// render inside the feed's Shadow DOM (parity with Android). Override via `load`'s
    /// `fontStyleUrls`, or pass an empty array to disable.
    public static let defaultFontStyleUrls = [
        "\(cdnBaseURL)business-click-fonts/Knockout/stylesheet.css",
        "\(cdnBaseURL)business-click-fonts/Tiempos/stylesheet.css",
    ]

    /// Escape a string for safe use inside a double-quoted HTML attribute.
    private static func htmlAttributeEscaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    /// Reads the app's IAB TCF consent (as written by a CMP such as Usercentrics into
    /// `UserDefaults` — `IABTCF_TCString` / `IABTCF_gdprApplies`) and returns a `<script>`
    /// that exposes it to the feed's WebView through the standard `__tcfapi`, so the ad layer
    /// (Prebid) inside the feed picks up the user's consent. Returns "" when no consent string
    /// is stored yet — the feed then behaves exactly as before.
    private static func tcfConsentScript() -> String {
        // Install the bridge whenever a CMP is present. When the TC string has not been written yet
        // but the CMP is active (gdprApplies set), inject a pending/cleared snapshot so the bridge
        // exists and a later consent update can reach it (and in-page auctions wait for readiness).
        guard BtaConsent.hasCmpData else { return "" }
        return "<script type=\"text/javascript\">\(tcfBridgeJs(BtaConsent.updateSnapshot.json))</script>"
    }

    /// The `__tcfapi` CMP-stub JavaScript (without the `<script>` wrapper, so it can also be injected
    /// at runtime via `evaluateJavaScript`). Serves a **full** TCData object (decoded purpose/vendor/
    /// special-feature/publisher consents and restrictions, built in `BtaConsent.buildTcData`);
    /// Prebid enforcement reads `purpose.consents` / `vendor.consents`, so these must be present or
    /// every bidder is blocked.
    ///
    /// The payload is a single JSON blob with `<` escaped to `<` so a malformed stored value
    /// cannot break out of an inline `<script>`. Supports real add/removeEventListener with unique
    /// ids; each listener is dispatched in its own try/catch so one throwing callback cannot starve
    /// the others. `window.__btaTcfApplyUpdate` replaces the live snapshot and re-notifies listeners,
    /// preserving the snapshot's readiness (a not-ready update stays `cmpuishown`).
    static func tcfBridgeJs(_ tcDataJson: String) -> String {
        let safe = tcDataJson.replacingOccurrences(of: "<", with: "\\u003c")
        return """
            (function() {
                var base = \(safe);
                var listeners = {}, nextId = 0;
                function snap(listenerId) {
                    var d = JSON.parse(JSON.stringify(base));
                    if (listenerId !== undefined) { d.listenerId = listenerId; }
                    return d;
                }
                function run(cmd, ver, cb, arg) {
                    try {
                        if (cmd === 'ping') {
                            cb({ gdprApplies: base.gdprApplies, cmpLoaded: true, cmpStatus: base.cmpStatus, displayStatus: 'hidden', apiVersion: '2.2', cmpId: base.cmpId, cmpVersion: base.cmpVersion, tcfPolicyVersion: base.tcfPolicyVersion });
                            return;
                        }
                        if (ver !== undefined && ver !== null && ver !== 2) { cb(null, false); return; }
                        if (cmd === 'getTCData') { cb(snap(undefined), true); }
                        else if (cmd === 'addEventListener') { var id = nextId++; listeners[id] = cb; cb(snap(id), true); }
                        else if (cmd === 'removeEventListener') {
                            if (typeof arg === 'number' && listeners.hasOwnProperty(arg)) { delete listeners[arg]; cb(true, true); }
                            else { cb(false, false); }
                        }
                        else { cb(null, false); }
                    } catch (e) {}
                }
                window.__btaTcfApplyUpdate = function(json) {
                    var next;
                    try { next = JSON.parse(json); } catch (e) { return; }
                    base = next;
                    var status = (base.eventStatus === 'tcloaded') ? 'useractioncomplete' : base.eventStatus;
                    for (var id in listeners) {
                        if (!listeners.hasOwnProperty(id)) { continue; }
                        try {
                            var ev = snap(parseInt(id, 10));
                            ev.eventStatus = status;
                            listeners[id](ev, true);
                        } catch (e) {}
                    }
                };
                if (typeof window.__tcfapi !== 'function') { window.__tcfapi = run; }
                window.addEventListener('message', function(e) {
                    var d = e.data, p;
                    try { p = (typeof d === 'string') ? JSON.parse(d) : d; } catch (err) { return; }
                    var c = p && p.__tcfapiCall; if (!c) return;
                    run(c.command, c.version, function(rv, ok) {
                        var r = { __tcfapiReturn: { returnValue: rv, success: ok, callId: c.callId } };
                        e.source.postMessage((typeof d === 'string') ? JSON.stringify(r) : r, '*');
                    }, c.parameter);
                }, false);
                var locatorAdded = false;
                function addLocator() {
                    if (locatorAdded || window.frames['__tcfapiLocator']) { return; }
                    var parent = document.body || document.documentElement;
                    if (!parent) { return; }
                    var f = document.createElement('iframe');
                    f.style.cssText = 'display:none'; f.name = '__tcfapiLocator';
                    parent.appendChild(f); locatorAdded = true;
                }
                addLocator();
                if (!locatorAdded) { document.addEventListener('DOMContentLoaded', addLocator); }
            })();
        """
    }

    /// Reacts to a CMP consent change. A resolved consent is pushed to the live bridge (fast, no
    /// reload). Clearing consent on a page that previously had a resolved grant **reloads** the feed
    /// — pushing a snapshot alone leaves Prebid's cached grant in place, so the page is reset so
    /// Prebid re-initialises with no stale consent.
    private func pushConsentUpdate() {
        guard BtaConsent.hasCmpData else {
            // All consent keys removed. Only act if this page had a resolved consent — otherwise it
            // is simply "no CMP on first load" and must be left alone.
            if consentWasResolved {
                consentWasResolved = false
                reload()
            }
            return
        }
        if !bridgeInjectedAtLoad {
            // CMP data arrived on a page that loaded without the bridge. The feed's Prebid only
            // configures consent management at init (when __tcfapi already exists), so injecting the
            // bridge now would not connect it — reload with the bridge present before feed init.
            reload()
            return
        }
        let snapshot = BtaConsent.updateSnapshot
        if snapshot.ready {
            applyConsentSnapshot(snapshot.json)
            consentWasResolved = true
        } else if consentWasResolved {
            // GDPR applies but consent is now unresolved/cleared, and Prebid had a cached grant →
            // reload so it re-initialises in the pending/no-consent state instead of reusing it.
            consentWasResolved = false
            reload()
        } else {
            // First-load pending (GDPR set, consent not gathered yet): announce the not-ready bridge
            // so Prebid waits rather than treating it as completed consent.
            applyConsentSnapshot(snapshot.json)
        }
    }

    /// Updates the live bridge with `json`, or installs the bridge if it arrived after load.
    private func applyConsentSnapshot(_ json: String) {
        let data = (try? JSONSerialization.data(withJSONObject: [json])) ?? Data("[\"{}\"]".utf8)
        guard let literalArray = String(data: data, encoding: .utf8) else { return }
        // literalArray is `["<json>"]`; strip the brackets to get the quoted JS string literal.
        let literal = String(literalArray.dropFirst().dropLast())
        let js = "if (window.__btaTcfApplyUpdate) { window.__btaTcfApplyUpdate(\(literal)); } else { \(Self.tcfBridgeJs(json)) }"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }
}

// MARK: - WKNavigationDelegate

extension BtaFeedView: WKNavigationDelegate {

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        // All taps are handled by the JS bridge; suppress unexpected link navigation.
        decisionHandler(navigationAction.navigationType == .linkActivated ? .cancel : .allow)
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // iOS killed the WebContent process (memory pressure). Reload the feed transparently.
        guard let params = lastLoadParams, !isRecovering else { return }
        isRecovering = true
        suppressNextLoad = false
        performLoad(params, resetHeight: true)
    }
}

// MARK: - UIView helper

extension UIView {
    /// Walks the responder chain to find the nearest enclosing `UIViewController`.
    func closestViewController() -> UIViewController? {
        var responder: UIResponder? = self
        while let r = responder {
            if let vc = r as? UIViewController { return vc }
            responder = r.next
        }
        return nil
    }
}
