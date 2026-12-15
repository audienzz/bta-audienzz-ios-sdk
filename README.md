# BTA Audienzz iOS SDK

Below The Article (BTA) feed SDK for iOS. Embeds the Audienzz BTA recommendation and ad feed in any iOS screen — available as a `UIView` subclass for UIKit and as a SwiftUI view for iOS 14+.

---

## Requirements

- iOS 13+
- Swift 5.7+
- No external dependencies — uses only system frameworks (UIKit, WebKit, Foundation)

---

## Installation

### Swift Package Manager

Add the package to your project in Xcode:

**File → Add Packages…** → enter the repository URL → select **BtaAudienzz**.

Or add it to `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/audienzz/bta-audienzz-ios-sdk", from: "0.1.16"),
],
targets: [
    .target(name: "YourTarget", dependencies: ["BtaAudienzz"]),
]
```

### CocoaPods

CocoaPods Trunk became read-only in December 2026 and no longer accepts new
versions, so install from the tagged git source (bump `:tag` to the version you want):

```ruby
pod 'BtaAudienzz', :git => 'https://github.com/audienzz/bta-audienzz-ios-sdk.git', :tag => '0.1.17'
```

---

## Setup

### 1. Initialize the SDK

Call `BtaSdk.initialize(publisherId:)` once, before any feed view is created — typically in `AppDelegate.application(_:didFinishLaunchingWithOptions:)`:

```swift
import BtaAudienzz

@main
class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        BtaSdk.initialize(publisherId: "your-publisher-id")
        return true
    }
}
```

---

## Usage — UIKit

### 2. Add the view

Add `BtaFeedView` to your view hierarchy — programmatically or in Interface Builder:

```swift
import BtaAudienzz

class ArticleViewController: UIViewController {

    private let btaFeedView = BtaFeedView()

    override func viewDidLoad() {
        super.viewDidLoad()

        btaFeedView.delegate = self
        btaFeedView.translatesAutoresizingMaskIntoConstraints = false

        // Embed inside a UIScrollView for full scrollability.
        scrollView.addSubview(btaFeedView)
        NSLayoutConstraint.activate([
            btaFeedView.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            btaFeedView.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            btaFeedView.widthAnchor.constraint(equalTo: scrollView.widthAnchor),
            // Top anchor pinned below your article content.
            btaFeedView.topAnchor.constraint(equalTo: articleLabel.bottomAnchor, constant: 16),
            btaFeedView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
        ])
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        btaFeedView.load(
            btaFeedId: "your-bta-feed-id",
            pageUrl: "https://your-site.com/the-article" // canonical URL of the hosting page
        )
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        btaFeedView.destroy()
    }
}
```

### 3. Implement the delegate

```swift
extension ArticleViewController: BtaFeedDelegate {

    // Return false  → SDK opens the URL in a fullscreen in-app browser.
    // Return true   → you handle navigation yourself; SDK opens nothing.
    func btaFeedView(_ view: BtaFeedView, didClickArticle payload: ArticleClickPayload) -> Bool {
        return false
    }

    func btaFeedView(_ view: BtaFeedView, didClickAd payload: AdClickPayload) -> Bool {
        return false
    }

    func btaFeedViewDidLoad(_ view: BtaFeedView) {
        // Feed widget initialised (recommendations may still be loading).
    }

    func btaFeedView(_ view: BtaFeedView, didFailWithError error: String) {
        print("BtaFeed error: \(error)")
    }
}
```

---

## Usage — SwiftUI (iOS 14+)

No lifecycle wiring required — the view handles it automatically.

```swift
import BtaAudienzz
import SwiftUI

struct ArticleView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading) {

                // Your article content here...

                BtaFeedSwiftUI(btaFeedId: "your-bta-feed-id", pageUrl: "https://your-site.com/the-article")
                    .onArticleClick { payload in
                        false  // false → SDK opens fullscreen browser
                    }
                    .onAdClick { payload in
                        false
                    }
                    .onFeedLoaded {
                        // Feed initialised
                    }
                    .onFeedError { error in
                        print("BtaFeed error: \(error)")
                    }
                    .frame(maxWidth: .infinity)  // .frame() must come after SDK modifiers
            }
        }
    }
}
```

> **Important:** Place `.frame()` and other standard SwiftUI modifiers **after** all `BtaFeedSwiftUI`-specific modifiers (`.onArticleClick`, `.onAdClick`, etc.), otherwise the type system will lose access to the custom modifiers.

---

## Click handling

By default, clicking an article or ad opens the destination URL in a fullscreen in-app browser (`BtaWebViewController`) with a close button (✕) in the top-left corner and a Safari button in the top-right corner. No external browser is opened.

To handle navigation yourself, return `true` from the click callback:

```swift
func btaFeedView(_ view: BtaFeedView, didClickArticle payload: ArticleClickPayload) -> Bool {
    // Open in your own flow, push a detail VC, etc.
    navigationController?.pushViewController(
        ArticleDetailViewController(url: payload.url),
        animated: true
    )
    return true  // SDK won't open anything
}
```

### Click payload fields

**`ArticleClickPayload`**

| Field | Type | Description |
|-------|------|-------------|
| `btaFeedId` | `String` | Feed ID that triggered the click |
| `index` | `Int` | Zero-based position of the item in the feed |
| `url` | `String` | Destination URL |
| `title` | `String` | Article title |
| `article` | `[String: Any]` | Full raw article object from the feed |

**`AdClickPayload`**

| Field | Type | Description |
|-------|------|-------------|
| `btaFeedId` | `String` | Feed ID that triggered the click |
| `index` | `Int` | Zero-based position of the item in the feed |
| `url` | `String` | Destination URL |
| `adUnit` | `[String: Any]` | Full raw ad unit object from the feed |

---

## Refreshing content

If your app refreshes page content on navigation (including back navigation) and you want
fresh recommendations, call `reload()`. Unlike `load()`, it does **not** collapse the feed
height to 0 first — the current height is kept and adjusts smoothly once the new content is
measured, so there is no blank flash or layout jump.

```swift
btaFeedView.reload()   // replays the last load() parameters with fresh recommendations
```

> Note: the recommendation system currently serves fresh content on a **3-hour refresh
> interval**, so calling `reload()` more often than that may return the same items.

In SwiftUI, change the `.reloadToken(_:)` value to trigger the same in-place refresh:

```swift
BtaFeedSwiftUI(btaFeedId: "…", pageUrl: "…")
    .reloadToken(refreshCount)   // increment refreshCount to refresh in place
```

---

## Loading state

During the initial `load()`, the feed reserves a small height and shows a centered loading
spinner instead of appearing at zero height. Once content arrives it resizes to fit; if the
feed errors or returns nothing (or a timeout elapses), it collapses so there is no empty space.

To show **your own** placeholder instead, disable the built-in one with
`isLoadingHolderEnabled: false` and use the `btaFeedViewDidLoad` / `didFailWithError` delegate
callbacks to hide yours:

```swift
btaFeedView.load(
    btaFeedId: "your-bta-feed-id",
    pageUrl: "https://your-site.com/the-article",
    isLoadingHolderEnabled: false // SDK stays at 0 height until content arrives
)
// show your own placeholder now; hide it in btaFeedViewDidLoad(_:) / didFailWithError
```

In SwiftUI, add the `.isLoadingHolderEnabled(false)` modifier.

---

## Orientation changes

The feed height recalculates **automatically** when the view's width changes (e.g. device
rotation) — you don't need to call `load()` or `reload()`. Avoid calling `reload()` on rotation:
it re-fetches recommendations and briefly holds the previous height, which can look wrong on
the new orientation.

---

## Custom fonts

The feed renders inside a Shadow DOM. The SDK injects the font stylesheets at the **document
level**, where they register globally and apply inside the feed (this is what makes custom fonts
work on Android, whose WebView ignores shadow-scoped `@font-face`). The **standard AdConsole fonts
load by default**, so you don't need to change anything.

To use different fonts, pass your own `fontStyleUrls`; to disable injection, pass an empty array:

```swift
btaFeedView.load(
    btaFeedId: "your-bta-feed-id",
    pageUrl: "https://your-site.com/the-article",
    fontStyleUrls: [
        "https://cdn.adnz.co/business-click-fonts/YourFont/stylesheet.css"
    ]
    // or fontStyleUrls: [] to disable
)
```

In SwiftUI, add the `.fontStyleUrls([...])` modifier.

---

## Lazy loading

The BTA feed renders as a single WebView sized to its full content height. If it loaded while
still far below the article, every ad in it would count as an impression immediately — even
though the reader has not scrolled to it. To prevent that, the feed's content (and therefore its
ad auction) **loads only once the view scrolls to within ~1 screen of the viewport**, so content
is ready by the time it comes into view. This is on by default.

To restore the old behaviour and load the feed eagerly on `load()`, pass `lazyLoad: false`:

```swift
btaFeedView.load(
    btaFeedId: "your-bta-feed-id",
    pageUrl: "https://your-site.com/the-article",
    lazyLoad: false
)
```

In SwiftUI, add the `.lazyLoad(false)` modifier. `reload()` always refreshes immediately,
regardless of this setting.

---

## BtaFeedView API reference

| Method / Property | Description |
|-------------------|-------------|
| `delegate: BtaFeedDelegate?` | Set or replace the event delegate |
| `load(btaFeedId:pageUrl:debug:mockRecommendations:mockAds:isDarkMode:isLoadingHolderEnabled:fontStyleUrls:lazyLoad:)` | Load the feed. Call from `viewWillAppear` |
| `reload()` | Refresh content in place without collapsing the height. Replays the last `load()` params |
| `destroy()` | Release resources. Call from `viewWillDisappear` |

---

## BtaFeedSwiftUI modifier reference

| Modifier | Type | Description |
|----------|------|-------------|
| `.debug(Bool)` | `Bool` | Puts the feed widget into **debug mode** — shows a debug/test banner instead of live ads. Testing only; **must be `false`** in production and to see real ads |
| `.mockRecommendations(Bool)` | `Bool` | Shows **mock (fake) recommendations** instead of real ones. Testing only; **must be `false`** in production and to see real content |
| `.isDarkMode(Bool?)` | `Bool?` | `true` forces dark, `false` forces light, `nil` auto-detects from the system |
| `.reloadToken(AnyHashable?)` | `AnyHashable?` | Change to a new value to refresh content in place without collapsing the height |
| `.isLoadingHolderEnabled(Bool)` | `Bool` | Show the SDK's loading spinner (reserved height) on initial load; `false` to use your own placeholder |
| `.fontStyleUrls([String])` | `[String]` | Font stylesheet URLs injected at the document level so custom fonts render inside the feed (parity with Android). Defaults to the standard AdConsole fonts; pass `[]` to disable |
| `.lazyLoad(Bool)` | `Bool` | Load the feed (and run its ad auction) only once it scrolls to within ~1 screen of the viewport, so off-screen ads aren't counted as seen (default `true`); `false` loads eagerly |
| `.onArticleClick { ArticleClickPayload -> Bool }` | closure | Return `false` for SDK default, `true` to handle yourself |
| `.onAdClick { AdClickPayload -> Bool }` | closure | Return `false` for SDK default, `true` to handle yourself |
| `.onFeedLoaded { }` | closure | Called when the feed widget initialises |
| `.onFeedError { String }` | closure | Called on feed initialisation error |

---

## Analytics

The SDK automatically tracks the following events and sends them to the Audienzz analytics pipeline. No integration work is required.

| Event | Trigger |
|-------|---------|
| `btafeed.pageview` | Every `load()` call |
| `btafeed.viewable_impression` | Feed is ≥50% visible on screen |
| `btafeed.article_impression` | Article unit enters the viewport |
| `btafeed.article_click` | Article clicked |
| `btafeed.ad_impression` | Ad unit enters the viewport |
| `btafeed.ad_click` | Ad clicked |

Events are batched with a 2-second debounce and sent in [CloudEvents 1.0](https://cloudevents.io) format. A stable visitor ID is persisted in `UserDefaults` across sessions; a new session ID is generated per app launch.

Analytics respects the user's privacy choices — see [Consent & Privacy](#consent--privacy-iab-tcf).

---

## Consent & Privacy (IAB TCF)

The SDK honours the [IAB TCF v2](https://iabeurope.eu/transparency-consent-framework/) consent stored on the device by your Consent Management Platform (CMP, e.g. Usercentrics). No API calls are required — the consent is read automatically on every `load()`.

- **Ad consent** — the stored TC string is exposed to the feed's ad layer through the standard `__tcfapi` interface, so header bidding (Prebid) picks up the user's choices.
- **Analytics consent** — first-party analytics is suppressed when GDPR applies and the user has not granted consent (TCF Purpose 1 — *store and/or access information on a device*). The visitor ID is only created once consent allows it.

When GDPR does not apply, or no CMP is present, the SDK behaves exactly as before.

Your CMP must write the standard TCF keys (`IABTCF_TCString`, `IABTCF_gdprApplies`, `IABTCF_PurposeConsents`) to `UserDefaults.standard`, which any TCF-certified CMP does automatically. Consent is re-read on each `load()`, so calling `reload()` after the user updates their choices picks up the new state.

---

## Debugging

Pass the testing flags to `load()` (or the corresponding SwiftUI modifiers) to exercise the feed without a live configuration:

```swift
// UIKit
btaFeedView.load(
    btaFeedId: "your-bta-feed-id",
    debug: true,
    mockRecommendations: true,
    mockAds: true
)

// SwiftUI
BtaFeedSwiftUI(btaFeedId: "your-bta-feed-id")
    .debug(true)
    .mockRecommendations(true)
    .mockAds(true)
```

> ⚠️ **These flags are for testing only — set them all to `false` in production.**
> - `debug: true` enables the widget's **debug logging** (it does *not* change what's displayed).
> - `mockRecommendations: true` shows **fake recommendations** instead of real ones.
> - `mockAds: true` shows **mock/test ad creatives** (the violet test banner) instead of running the real ad auction. Use this to verify ad slots in test builds, where real demand won't fill.
>
> If you see no advertising in a test build, that's expected unless `mockAds: true` — real ads need production, a modern WebView, consent, and registered inventory.
> For production — and to see **real recommendations and real ads** — call `load()` with **both `false`** (the defaults):
> ```swift
> btaFeedView.load(btaFeedId: "your-bta-feed-id", pageUrl: "https://your-site.com/the-article")
> ```
> Note: even with the flags off, ads only fill when there is live ad demand — real ads generally appear in production with real traffic, not in a test/preview build.

To inspect the feed in Safari Web Inspector, enable WebView debugging in your scheme's `Run` action or at launch:

```swift
// AppDelegate, debug builds only
if #available(iOS 16.4, *) {
    // Enabled automatically via scheme setting in Xcode 14.3+
}
```
