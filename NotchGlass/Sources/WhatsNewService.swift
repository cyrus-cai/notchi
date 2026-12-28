import AppKit
import SwiftUI

/// Release-notes source for the "What's New" panel. The notes ship *inside* the
/// app bundle — there's no network fetch — so the panel always has exactly the
/// notes that were built into this copy of Notch, online or off.
///
/// To publish notes for a new release, add an entry to `bundled` below (newest
/// versions can go anywhere in the list — they're sorted newest-first for you)
/// and ship the build. That's the single place to edit.
///
/// The "first launch after an update shows what changed once" behaviour is owned
/// here: `unseenVersion` compares the running build against the last version the
/// user actually saw the panel for, and `markSeen()` records the current one.
@MainActor
final class WhatsNewService: ObservableObject {
    static let shared = WhatsNewService()

    /// One published release. `version` is the only required field; `date` is an
    /// optional adornment. `headline` is the one thing the release is about, set
    /// large over the hero image — a release with a single story leads with it
    /// instead of burying it as the first bullet — and `blurb` is the paragraph
    /// under that image which says what the headline and the picture mean, since
    /// neither a six-word line nor a promo shot can carry the whole change on its
    /// own. The notes are split into four sections the panel renders
    /// under their own headings — `features` (brand-new capabilities),
    /// `improvements` (refinements to things that already existed), `fixes` (what
    /// got fixed), and `others` (project/personal housekeeping such as support and
    /// license links). Any can be empty; an empty section is omitted entirely.
    struct Entry: Identifiable, Equatable {
        var version: String
        var date: String?
        var headline: String?
        var heroAssetName: String?
        var blurb: String?
        /// A switch under the blurb for the setting the headline is about.
        var blurbSwitch: BlurbSwitch?
        /// A direct button under the blurb that jumps to the feature's setup or
        /// setting, so the reader does not have to hunt through Settings.
        var blurbAction: Action?
        var features: [String]
        var improvements: [String]
        var fixes: [String]
        var others: [String]
        var action: Action?
        /// Which `features` line the action's button hangs under (0-based). `nil`
        /// puts it at the end of the release's notes.
        var actionAfter: Int?

        var id: String { version }

        /// The one thing a release wants the reader to be able to DO, offered as a
        /// button under its notes — a switch announced in a bullet is otherwise a
        /// scavenger hunt through Settings.
        ///
        /// A closed enum, not a closure: `Entry` is `Equatable` (the panel animates
        /// on it) and closures aren't. The view owns where each case goes.
        enum BlurbSwitch: String, Equatable {
            /// The menu bar icon (`MenuBarIconVisibility`): clicking it opens
            /// the menu bar card.
            case menuBarIcon
        }

        enum Action: String, Equatable {
            /// Settings → Appearance, where Force click pressure lives.
            case forceClickPressure
            /// Settings → Audit, the request record.
            case audit
            /// Settings → Channels, starting Signal setup when not yet linked.
            case signal
            /// Settings → Chat → Email, opening Notchi's email address setup.
            case mail
            /// Settings → Customize, which opens on the theme picker.
            case theme

            var title: String {
                switch self {
                case .forceClickPressure: L("whatsnew.action.forceClick")
                case .audit: L("whatsnew.action.audit")
                case .signal: L("whatsnew.action.signal")
                case .mail: L("whatsnew.action.mail")
                case .theme: L("whatsnew.action.theme")
                }
            }
        }

        init(
            version: String,
            date: String? = nil,
            headline: String? = nil,
            heroAssetName: String? = nil,
            blurb: String? = nil,
            blurbSwitch: BlurbSwitch? = nil,
            blurbAction: Action? = nil,
            features: [String] = [],
            improvements: [String] = [],
            fixes: [String] = [],
            others: [String] = [],
            action: Action? = nil,
            actionAfter: Int? = nil
        ) {
            self.version = version; self.date = date
            self.headline = headline
            self.heroAssetName = heroAssetName
            self.blurb = blurb
            self.blurbSwitch = blurbSwitch
            self.blurbAction = blurbAction
            self.features = features; self.improvements = improvements
            self.fixes = fixes; self.others = others
            self.action = action; self.actionAfter = actionAfter
        }
    }

    /// The release notes to render — newest first. Bundled, so always populated.
    @Published private(set) var entries: [Entry]

    /// The version (e.g. "1.0.5") to announce in the idle input cue, or `nil` once
    /// the user has seen the notes for this build. Resolved once at launch (a pure
    /// `@Published` the view can read on every render) and cleared by `markSeen()`.
    @Published private(set) var unseenVersion: String?

    // MARK: - Source

    /// The release notes, written straight into the app. **Edit here each release.**
    ///
    /// Sections are described on `Entry`. Write for the user, not the code: say
    /// what changed for *them* and why it's nice, in plain language. Skip
    /// internal/refactor churn they'd never notice. Leave a section empty (omit
    /// it) if there's nothing for it.
    /// English-only by design. Order doesn't matter — `sorted` puts the newest
    /// version first. Each string is one bullet; no leading `•`.
    private static let bundled: [Entry] = [
        Entry(
            version: "0.9.80",
            date: "2026-12-28",
            features: [
                "Connect built-in or custom iMessage AI agents in Settings → Chat to message them with @agent or let Notchi route matching requests automatically after a one-time authorization.",
                "Calendar reminders for Zoom, Google Meet, Teams, Webex, Feishu, and Tencent Meeting now show a one-click Join button on the banner and under the message until the meeting starts.",
                "Timed-out confirmations stay under the message and in the sidebar's Approvals tab for 24 hours so you can continue or dismiss them later.",
                "Drag files or photos into the Notchi window to attach them, or drag a folder to start a task in that folder.",
                "Settings → Privacy → Audit now includes an Other services lane covering text recognition, voice input, updates, Telegram, and Feishu requests.",
                "Scheduled actions persist across restarts and report when they finish, fail, or miss their time, and background shell commands report their results in the conversation when done.",
                "Proactive check entries in the sidebar let you inspect and remove any memories they added, and published pages now confirm before deleting and report visibility or delete status.",
            ],
            improvements: [
                "The menu bar card now folds out of and back into the menu bar icon, opening the Notchi window uses a genie transition from the card or notch, and the sidebar uses a draggable Liquid Glass tab bar.",
                "Daily and scheduled loops stay on their fixed clock time, keep attached files and images across rounds, recall recent silent checks, and resume automatically once credit or a license is restored.",
                "Sending via Messages only asks for confirmation the first time you message a phone number or address; follow-up messages to the same recipient send right away.",
                "Feishu replies now preserve quoted message context, Telegram /note and /remind save attached photos and forward photos or files to running tasks, and Keep Mac Awake covers all paired channels.",
                "Long conversations save incrementally, and notch rim lighting, wait shimmer, and cloud indicator animations run off the main thread for smoother performance.",
                "Long proactive messages now split cleanly into up to three parts instead of being dropped, interrupted checks resume after a restart, and failing sources show when they were last read.",
            ],
            fixes: [
                "Fixed an unreadable history index causing saved conversations to be cleared at launch; unreadable files are now backed up and recoverable conversations are preserved.",
                "Fixed late voice dictation results spilling into the next input after sending a message or closing the panel.",
                "Fixed finished task or loop notices occasionally being treated as a new message about the frontmost app, and prevented read-only loop rounds from claiming external changes.",
                "Fixed Esc not staying active throughout multi-step Mac control and confirmations, and verified that filled browser form fields keep their entered value.",
            ]
        ),
        Entry(
            version: "0.9.79",
            date: "2026-12-24",
            headline: "Notchi scrolls with 79% fewer slow frames.",
            heroAssetName: "WhatsNew0979Promo",
            blurb: "When you scroll fast through a long conversation in the Notchi window, slow frames drop from 5.3% to 1.1%, and the worst stutters from 36 ms to 17 ms. Memory after launch drops from 208 MB to 132 MB.",
            features: [
                "The menu bar icon expands to show what Notchi is doing, or a question waiting for you.",
                "Files on your Mac appear in replies as cards you can click to open.",
                "Background tasks show their progress in the conversation. Click one to see its plan.",
            ],
            improvements: [
                "The menu bar icon uses the picture you gave Notchi.",
                "Notchi checks on running background tasks every minute, and corrects them or asks you when they get stuck.",
                "Reply notifications are titled by the latest message, not an older topic.",
                "When a connector's sign-in expires, Notchi shows the Connect card in the conversation.",
                "The cloud browser reads whole pages when it opens several at once.",
                "In the Notchi window, you can scroll from the empty space beside the messages.",
                "Settings → About lists every open-source project in Notchi with its license.",
            ],
            fixes: [
                "Fixed ⌘⇧L not quoting the selected text.",
                "Fixed replies sometimes waiting up to a minute when a model did not respond.",
                "Fixed proactive checks failing on the default model when many connectors were on.",
                "Fixed deadlines in other time zones being reported at the wrong time.",
                "Fixed repeated alerts about sign-in emails you requested yourself.",
                "Fixed animations jumping when you reverse them midway.",
                "Fixed memory growing each time the notch opened.",
            ]
        ),
        Entry(
            version: "0.9.78",
            date: "2026-12-23",
            features: [
                "Give Notchi a custom name and avatar from the sidebar, synced to its Signal chat and saved Telegram avatar.",
                "Redesigned sidebar with Activity, Approvals, and Tools tabs to track scheduled runs, past confirmations, sensitive actions, and Notchi's email, pages, and logins.",
                "Click any quoted reply to jump to and highlight the original message, click ↓ to return where you left off, or press ⌘⇧L to quote selected text.",
                "Added connectors for Microsoft Word, Excel, PowerPoint, OneNote, Microsoft To Do, LinkedIn, and one-click Trip.com search for hotels and trains.",
                "Settings → Proactive now breaks down today's token usage by source.",
            ],
            improvements: [
                "Long conversations automatically summarize older history and stop re-uploading older images, speeding up replies and cutting token usage while keeping full history searchable.",
                "Opening multiple links in one step now loads pages in parallel in the cloud browser.",
                "Switching from the menu bar card to the Notchi window transitions smoothly, opens in your current Space, and stays alongside other apps in Stage Manager.",
                "Notchi keeps your Mac from idle-sleeping while answering, and records when each memory note was written.",
                "Smoother scrolling in notch mode and lower idle GPU and memory usage across the app.",
            ],
            fixes: [
                "Fixed replies failing after Mac sleep or brief overnight wakes by waiting for wake instead of burning retry attempts.",
                "Fixed opening the menu bar card or notch unexpectedly pulling the Notchi window in front of the app you were using.",
                "Fixed the initial progress line occasionally referencing an earlier topic when you send a bare link.",
            ]
        ),
        Entry(
            version: "0.9.77",
            date: "2026-12-22",
            headline: "Notchi now has themes inspired by perfume.",
            heroAssetName: "WhatsNewThemesPromo",
            blurb: "Six new themes, inspired by Sauvage, Santal 33, N°5, Baccarat Rouge 540, Black Orchid, and Philosykos. You can also choose light or dark, and set the glass anywhere from Clear to Smoked.",
            blurbAction: .theme,
            features: [
                "Settings, release notes, and history open inside the Notchi window.",
                "⌘+ and ⌘- change the text size, and ⌘0 resets it.",
                "@ and / open the same menu.",
                "Charts have a new design and use your theme color.",
            ],
            improvements: [
                "New animations for sending, reacting to, and deleting messages.",
                "Shorter waits between steps when Notchi uses tools.",
                "Proactive messages cover one topic each, so you can reply to each separately.",
                "Replies follow the language of your latest message more closely.",
            ],
            fixes: [
                "Fixed stutter when opening and closing the sidebar.",
                "Fixed Notchi asking again about something you had already corrected.",
                "Fixed quoting selected text sometimes quoting the whole message.",
                "Fixed the text cursor growing too tall in the menu bar card.",
                "Fixed menu highlights being hard to see over light backgrounds.",
            ]
        ),
        Entry(
            version: "0.9.76",
            date: "2026-12-21",
            headline: "Notchi can connect with Feishu.",
            heroAssetName: "WhatsNewFeishuPromo",
            blurb: "Connect Feishu or Lark in Settings → Channels by scanning a QR code so you can message Notchi from anywhere and keep every reply synced with your main thread.",
            features: [
                "Connect Feishu or Lark in Settings → Channels via QR code or app credentials to message Notchi from anywhere, synced with your main conversation.",
                "Click the microphone button or press ⌘D for real-time multilingual voice dictation powered by Notchi for free, or switch to macOS dictation in Settings → Model.",
                "Hover over any message bubble, link card, or image to add or remove quick emoji reactions without opening the context menu.",
            ],
            improvements: [
                "Replies in Feishu, Telegram, and Signal now split into natural chat bubbles, hide unverified links, and show link previews for standalone URLs.",
                "Reading JavaScript-heavy pages like X now loads full text automatically in the cloud browser, and in-page search covers content below the fold.",
                "Attached images now appear inside the top of the composer, and live wait updates read more naturally like chat.",
                "Reduced CPU usage during long-thread scrolling, animations, and display sleep, and lowered proactive check token usage with today's weighted usage shown in Settings.",
            ],
            fixes: [
                "Fixed Notchi losing track of the active app after you take a screenshot with macOS Screenshot, Snipaste, or CleanShot X.",
                "Fixed recurring loops staying marked as failed after a later silent round succeeded, and loops now see your replies to their questions in the main thread.",
                "Fixed real URLs returned by tools occasionally being hidden when link checks timed out.",
                "Fixed Notchi mixing previously researched options into lists of accounts or plans you actually own.",
            ]
        ),
        Entry(
            version: "0.9.75",
            date: "2026-12-19",
            features: [
                "In menu bar mode, scrolling up through a conversation now folds the composer into a compact capsule for more reading room, expanding back when you tap it or jump to the latest message.",
                "When Notchi controls a Mac app, its own pointer flies out from the card header or top-right capsule to click and returns without moving your cursor; the header also shows a live indicator while using the cloud computer.",
                "System Settings and macOS permission links in replies now appear as clickable Liquid Glass cards instead of raw URLs, and Mac control opens an Accessibility guide when permission is needed.",
                "Asking Notchi about your screen now captures all connected displays at once and knows which app and window are in front.",
            ],
            improvements: [
                "Controlling Mac apps is faster for direct clicks and multi-step flows, works on covered windows, and remembers per-app approval across conversations.",
                "While waiting for a reply, Notchi now shows what it is working on right away and updates with live first-person progress instead of a generic \"Thinking…\" line.",
                "The menu bar card composer now keeps attachments and the more menu (model picker, history, release notes, and settings) on the input row, and Notchi page cards now match the Liquid Glass style.",
                "Command Code's Zero Data Retention setting now applies to all requests and CLI calls, and models that do not support images fall back cleanly instead of failing.",
            ],
            fixes: [
                "Fixed confirmation prompts from background tasks not showing in the main conversation; they now appear directly beneath the task's status line.",
                "Fixed resumed background tasks showing internal restart notes inside your message bubble and recent history titles.",
                "Fixed the remove button on attached image thumbnails being hard to click when multiple images are lined up, and sent images now appear in your bubble immediately.",
                "Fixed finished background tasks posting redundant reports when the main conversation already shared the result.",
            ]
        ),
        Entry(
            version: "0.9.74",
            date: "2026-12-18",
            improvements: [
                "Decision model settings now say its features stay off until your key or endpoint is filled in.",
            ],
            fixes: [
                "Fixed emoji reactions, link checks and other decision model features using the Notchi gateway when Use Your Key was picked but no key was entered.",
                "Fixed social search running through the Notchi gateway when Search service uses your own key.",
                "Fixed Notchi saying nothing was running after your message stopped its previous reply.",
            ]
        ),
        Entry(
            version: "0.9.73",
            date: "2026-12-17",
            features: [
                "Notchi can now click buttons, fill fields, scroll, and press shortcuts directly in other Mac apps, asking before touching a new app or taking send/delete/submit actions, with Esc to stop anytime.",
                "Added GitHub Copilot CLI as a model provider using your local Copilot sign-in.",
                "Added OpenCode Go as a model provider.",
            ],
            improvements: [
                "Long threads now trim history in fixed chunks and keep previously loaded built-in tools active, improving prompt cache hit rates and speeding up follow-up replies.",
                "Streaming stall detection now scales with prompt size and stays active while tool arguments stream, reducing premature retries on long threads.",
                "Background checks now read the last message timestamp directly instead of loading full conversation history on the main thread every minute.",
            ],
            fixes: [
                "Fixed clicks against the top pixel edge of the screen missing the Notchi menu bar icon.",
                "Fixed the menu bar card sometimes taking two clicks to reopen after closing.",
            ]
        ),
        Entry(
            version: "0.9.72",
            date: "2026-12-17",
            features: [
                "Audit now includes a Permissions lane showing every Screen Recording and Accessibility access.",
                "A capsule in the top-right corner appears whenever Notchi reads your screen, showing why it is looking.",
                "Cloud browser now supports passkeys, creating and reusing them across sign-ups and sign-ins.",
                "Type `@screenshot` in the prompt to capture and attach your screen from the `@` menu.",
            ],
            improvements: [
                "Quick reply buttons now appear directly beneath Notchi's latest answer instead of above the input field.",
                "Less-used tools and connected apps now load on demand with shared schemas, cutting input token usage.",
                "Privacy notes in Settings now detail stored data, background checks, and third-party services with links to each partner's privacy policy.",
                "Unavailable model errors from Command Code now guide you to switch models in Notchi's menu instead of showing CLI commands.",
            ],
            fixes: [
                "Fixed Signal and Telegram resending older conversation answers whenever a new reply arrived.",
                "Fixed streaming replies hanging indefinitely when a model stopped sending tokens; Notchi now detects stalls and retries automatically.",
                "Fixed the 7-day proactive usage summary undercounting on active Macs.",
                "Fixed recurring loops repeatedly retrying sites blocked by browser checks instead of finding another way.",
            ]
        ),
        Entry(
            version: "0.9.71",
            date: "2026-12-15",
            headline: "Notchi has its own email.",
            heroAssetName: "WhatsNewMailPromo",
            blurb: "Give Notchi a dedicated @nonobot.app address so it can sign up for sites, read verification codes and links, and send mail for you.",
            blurbAction: .mail,
            features: [
                "Give Notchi its own @nonobot.app email address in Settings → Chat → Email to receive verification codes, links, and send mail, with an inbox right in the sidebar.",
                "Scroll up in a conversation to get a one-click button that glides back to the latest message.",
                "Reading your current screen now asks for Screen Recording permission only when needed, sending screenshots to vision models and recognized text to text-only models.",
            ],
            improvements: [
                "Link preview cards now match the conversation's Liquid Glass surface.",
                "Proactive settings now let you pick which local apps and connected services Notchi may read independently of its initiative level.",
            ],
            fixes: [
                "Fixed Signal missing incoming messages after proxy changes, sleep/wake, or silent connection drops.",
                "Fixed message list scroll jumps when sending multiline prompts or when new replies expand.",
            ]
        ),
        Entry(
            version: "0.9.70",
            date: "2026-12-14",
            headline: "Smoother scrolling.",
            heroAssetName: "WhatsNew0970Promo",
            blurb: "Scrolling through long conversations now drops 72% fewer frames and cuts scroll stutters by 70% — with lower CPU usage while chatting or idle.",
            features: [
                "When Notchi asks you to confirm or choose, quick reply buttons appear above the prompt so you can answer in one click.",
                "On displays without a notch, choose between a notch or a floating capsule in Settings → Appearance.",
                "Press ⌘↵ to send a message and pin the panel open for the answer.",
                "Toggle between wrapping long lines and scrolling sideways on code blocks.",
            ],
            improvements: [
                "Long conversations scroll with 72% fewer dropped frames and up to 10× shorter stutters, while using less CPU in the background.",
                "Replies grow smoothly out of the wait bubble, and actions like saving notes, updating memory, or using a cloud machine appear as clickable chips under the message.",
                "Settings → Agent now shows how much of your last 7 days' usage proactive checks took.",
                "Wide tables now scroll sideways instead of squishing columns.",
                "Closing Settings mid-survey now keeps your draft.",
            ],
            fixes: [
                "Fixed Signal losing track of its Notchi chat or creating duplicate chats after a brief error.",
                "Fixed background tasks slowing down your active reply during rate limits; your current question now goes first.",
                "Fixed follow-up questions answering an older topic and cloud browser steps submitting twice while a page is still loading.",
                "Fixed the pointer staying as a text cursor after moving off links or selectable text.",
            ]
        ),
        Entry(
            version: "0.9.60",
            date: "2026-12-12",
            improvements: [
                "Notchi's eyes move and blink more smoothly.",
                "The update card stops asking about auto update once you've chosen.",
            ],
            fixes: [
                "Fixed Notchi saying it would do something and then stopping.",
                "Fixed the Chinese and Japanese typing suggestions being hidden behind the notch.",
            ]
        ),
        Entry(
            version: "0.9.59",
            date: "2026-12-11",
            features: [
                "Auto update in Settings → General installs new versions when you're not using Notchi.",
                "Notchi can text Quest and Instinct in Messages and read their replies.",
                "Files Notchi makes are saved to Documents → Notchi. You can change the folder in Settings → General.",
                "Connectors now list Mac apps such as Calendar, Notes and Mail.",
            ],
            improvements: [
                "A waiting update shows as Update Available on the prompt's bottom row.",
                "Settings descriptions are shorter.",
            ],
            fixes: [
                "Fixed answers stopping halfway when the connection dropped.",
                "Fixed one date from the menu becoming several calendar events.",
                "Fixed Notchi sending the same reminder message several times.",
                "Fixed \"Could not connect to the server.\" showing as an answer when a loop lost its connection.",
            ]
        ),
        Entry(
            version: "0.9.58",
            date: "2026-12-09",
            features: [
                "Long pastes show in the prompt as one chip, such as \"128 lines pasted\".",
                "Auto-pin in Settings keeps the menu bar card open for answers you might come back to.",
            ],
            improvements: [
                "Menus now grow out of the button that opens them.",
                "Proactive mode picks its own next check and looks at important new mail right away.",
            ],
            fixes: [
                "Fixed the prompt freezing after a long paste.",
                "Fixed Notchi saying a page returned 403 when the site only showed a browser check.",
                "Fixed Notchi sometimes not saving a memory you had just corrected.",
            ]
        ),
        Entry(
            version: "0.9.57",
            date: "2026-12-08",
            features: [
                "Notchi can search posts and videos on Reddit, YouTube, TikTok, Xiaohongshu, Bilibili, Zhihu, Weibo and Douyin.",
                "After you react to a message, Notchi always answers with an emoji or a reply. \"Made 1 response\" under the message jumps to the reply.",
                "Click a quote at the top of a reply to jump to the message it quotes.",
                "Saving to Calendar, Reminders or Notes now shows a toast, with View to open the app.",
            ],
            improvements: [
                "A reply to a reaction no longer scrolls the conversation.",
                "The pointer turns into a hand over links in answers.",
                "Right-click menus in Settings now use Liquid Glass.",
                "Settings stays above other windows.",
                "The send button is now the same size as the + button.",
            ],
            fixes: [
                "Fixed Signal linking failing with \"This account already exists locally\".",
                "Fixed Notchi saying it had no tool to read mail.",
            ]
        ),
        Entry(
            version: "0.9.56",
            date: "2026-12-07",
            headline: "Liquid Glass, everywhere in Notchi.",
            heroAssetName: "WhatsNew0956Promo",
            blurb: "Switches, sliders, buttons, tabs, menus, popovers, and inputs across Notchi now use a new Liquid Glass interface with real-time refraction, spring physics, and specular highlights that respond as you hover, press, and drag.",
            features: [
                "Rebuilt switches, sliders, buttons, segmented tabs, checkboxes, menus, popovers, accordions, and input fields with a new Liquid Glass design featuring real-time optical refraction and tactile spring physics.",
                "Added Daytona and Modal as cloud machine providers alongside InstaBox, plus an option to route cloud browser traffic through your Mac's network.",
                "Import existing memories from OpenClaw and Hermes folders without modifying original files, or paste memories exported from ChatGPT, Claude, or Grok with a guided prompt.",
            ],
            improvements: [
                "Messages now arrive with a smooth staggered fly-in animation from the composer before the reply appears.",
                "Refreshed the welcome tour with interactive cards for connectors, background tasks, and Telegram/Signal channels.",
            ],
            others: [
                "Special thanks to bilalgursen/liquid-glass, whose open-source Liquid Glass physics and optics inspired this release.",
            ]
        ),
        Entry(
            version: "0.9.55",
            date: "2026-12-06",
            features: [
                "Added Home Assistant and Midea smart home connectors with inline sign-in so you can view and control devices directly from chat.",
                "Added a Default mode setting (Notch or Menu bar) under Customize to choose where shortcuts, screenshots, and notifications open when both modes are enabled.",
                "Added a dedicated Free models page in Model settings where you can view included Notchi models and toggle which ones appear in the model picker.",
                "Added an Invite friends card at the bottom of the Settings sidebar with a one-click share link for the pre–Jan 1, 2027 free-forever offer.",
            ],
            improvements: [
                "Scheduled loops now stay quiet in the menu bar icon, no longer post automatic export notices into the main thread, and pick up your latest instructions from the main conversation on each round.",
                "Cloud machine now supports targeted in-place file edits, waits and retries automatically through brief disconnects or gateway errors, and catches partial secret leaks in output.",
                "Connected smart home apps now remember their discovered devices for faster lookups, and regular answers no longer create web pages unless you ask for one.",
                "Redesigned the About stats summary into a 4×2 metric grid, added a bottom copy bar and active Liquid Glass appearance to compact shortcut windows, and labeled each BYOK and CLI model with its provider in the model picker.",
            ],
            fixes: [
                "Fixed compact shortcut windows jumping vertically or showing a grey dithered strip along the top edge when resizing for wrapped drafts or history.",
                "Fixed the underlying app's I-beam text cursor bleeding through non-text areas of floating panels.",
                "Fixed completed loop rounds re-running after an app restart and removed redundant verification checks after background tasks report or device calls succeed.",
                "Fixed switching Settings tabs, clicking model guides, or running model-pinned shortcuts affecting your main model or recent models list.",
            ]
        ),
        Entry(
            version: "0.9.54",
            date: "2026-12-04",
            features: [
                "You can now resume paused or stopped loops directly from chat, either on their original schedule or with an immediate run.",
                "Chat can now change more app settings—including Notch mode, menu bar card position, app icon, Force Click pressure, message sounds, proactivity, memory and clipboard history, and screenshot destination—with open Settings views updating live.",
            ],
            improvements: [
                "Copy sense now focuses strictly on saving useful details to memory instead of auto-creating reminders, calendar events, questions, or map hints, staying quiet when nothing needs keeping.",
                "Recurring loops and multi-step runs now carry forward the full form of shell commands that worked across rounds, cutting down repeated trial and error.",
                "Exported thread records now accurately note how each round's prompt arrived (typed, scheduled, handed off, or resumed) and which connected app tools were called.",
            ],
            fixes: [
                "Fixed new installs resetting the menu bar card position from the right edge back under the icon on later launches.",
            ]
        ),
        Entry(
            version: "0.9.53",
            date: "2026-12-03",
            features: [
                "Added a Mijia smart home connector with QR code sign-in so you can view and control Xiaomi devices and run scenes from chat.",
                "Notchi can now OCR text directly from local images, scanned PDFs, image URLs, and images on your clipboard.",
                "Messages sent while a reply is in progress now show as Queued and run automatically next, with a quiet Stop link if a round stalls for over 60 seconds.",
            ],
            improvements: [
                "Google Sheets edits now batch values, formatting, inline links, notes, and row heights into one request, and third-party connectors cache common tools to cut lookup rounds.",
                "Removed repetitive confirmation prompts for settings changes, deletions, and tool calls, and redesigned choice prompts as inline conversation messages.",
                "Rate limits (429) now share a cooldown across the main thread and background tasks, and background shell commands report completion automatically without polling.",
                "Background task links now sit inside their reply bubble in Menu Bar Chat, selected-text quick actions always open beside the pointer, and redundant icon tooltips and settled status labels are hidden.",
                "Streamlined forwarded message labels between Telegram and Signal, and loops paused by Notchi now note the reason.",
            ],
            fixes: [
                "Fixed closing Settings or What's New leaving an idle screen instead of returning to the conversation you opened it from.",
                "Fixed cloud machine shell commands that read local files or send authenticated requests being falsely blocked, and stopped repeated calls during a cloud machine cooldown.",
                "Fixed malformed tool arguments silently running as empty calls instead of returning an error.",
                "Fixed the in-chat Buy Notchi License card not opening the license offer directly in Settings.",
            ]
        ),
        Entry(
            version: "0.9.52",
            date: "2026-12-02",
            features: [
                "Read public Telegram channels passively via @handle, t.me links, or forwarded posts without joining, including incremental only_new checks in /loop routines.",
                "Added a secure credentials card and local vault so passwords and API keys are entered hidden on your Mac without entering chat or reaching the model, and substituted locally when used on your cloud machine.",
                "Background tasks now require explicit grants to upload files, export thread records, or publish ports from your Mac, with every outbound send reported in the main thread.",
                "Prompt Shortcuts can now always capture via area screenshot OCR and follow your app's default model instead of staying pinned to one model.",
            ],
            improvements: [
                "Signal replies now support rich text styles (bold, italic, monospace, strikethrough, spoilers) and link previews, and Telegram replies add blockquotes, tables, strikethrough, spoilers, dividers, and language-tagged code blocks.",
                "Multi-step replies now send a brief opening acknowledgement before tool calls (delivered immediately to Telegram and Signal), and running background tasks show a live-updating status message in Telegram.",
                "Loops can now stay silent when nothing new matches, and their prompts can be updated in place without resetting their schedule or grants.",
                "Unified smooth edge-fade scrolling across the app, refined the Threads drawer animation with stationary top-right controls, aligned the Settings right pane with the sidebar bottom, and cached the Websites list for faster loading.",
                "Opening the notch panel no longer automatically pulls in outside selected text.",
            ],
            fixes: [
                "Fixed expired third-party app connections still appearing connected; Notchi now marks them disconnected and shows an in-chat reconnect card.",
                "Fixed replaced loop updates occasionally remaining behind in Telegram when syncing the main thread.",
                "Fixed cloud machine shell commands that combine local file commands with curl being falsely rejected.",
            ]
        ),
        Entry(
            version: "0.9.51",
            date: "2026-12-01",
            features: [
                "Multi-step work now runs in background tasks with live status links so you can keep chatting in the main thread while it works, steer or stop it anytime, and get a report when it finishes.",
                "Added DeepRelay and GLM Coding Plan as model providers.",
                "Running a Prompt Shortcut without selected text now automatically switches to area screenshot OCR, with OCR service settings available in Settings.",
            ],
            improvements: [
                "Unified Sub-threads and Routines into a single Threads sidebar grouped into Active, Scheduled, Stopped, and Archived, with a consistent translucent drawer and sidebar toggle across the notch and menu bar card.",
                "Proactive background scans now triage incoming items before drafting replies, poll every 2–5 minutes in Active mode, slow down while you are away, and catch up when you return.",
                "Improved cloud browser reliability for forms, iframes, Shadow DOM, and startup recovery, added automatic offline wait-and-retry during network drops, and automatically resume interrupted chat rounds after a relaunch.",
                "Removed the hover detail popup in model pickers and made sending messages, pulling threads, toggling the sidebar, and scrolling the Audit timeline smoother.",
            ],
            fixes: [
                "Fixed Telegram and Signal messages and sub-thread updates occasionally landing in the wrong thread or mirroring to channels unexpectedly.",
                "Fixed the notch panel occasionally staying below the menu bar after losing focus during IME input.",
                "Fixed the menu bar eyes icon clipping at the edges during side-glancing animations and refined its vertical alignment.",
            ]
        ),
        Entry(
            version: "0.9.50",
            date: "2026-11-30",
            features: [
                "Proactive mode now scans connected sources in the background without using model calls when nothing is new: Balanced checks mail, while Active also checks connected apps like Slack, GitHub, Linear, and Calendar, saving key facts to Memory and open items to your notebook.",
                "Added a Notch toggle in Settings → Customize so you can turn off the top notch island and use the menu bar card and shortcuts on their own.",
                "Added built-in Notchi web search with no API key required, included with a Notchi License.",
            ],
            improvements: [
                "Reorganized Settings with card-grouped sections, renamed Appearance to Customize, moved Stats and Audit under Privacy, unified Notchi and Use Your Key tabs across Chat, Decision, and Search, and added an expandable search button to the taller in-notch Settings panel.",
                "Refreshed inline charts with adaptive light and dark styling, hover readouts, and ascending rank order, and redesigned the Pages view into a tinted preview card grid.",
                "Switching App Language now updates existing welcome and guide messages immediately.",
                "Reduced idle memory and UI overhead by releasing inactive sub-thread caches, throttling menu bar eye redraws, and loading system permission checks asynchronously, while adding a keyless search fallback and cleaner search snippets.",
            ],
            fixes: [
                "Fixed the notch island occasionally staying visible over apps after entering full screen.",
                "Fixed code blocks having their left and right edges clipped inside replies and collapsed tool trails.",
                "Fixed duplicate notification banners from sub-threads that report to the main thread, and removed redundant source link lists appended to Signal replies.",
            ]
        ),
        Entry(
            version: "0.9.49",
            date: "2026-11-27",
            improvements: [
                "Refined the Settings sidebar with a Liquid Glass search box, aligned left edges across the header and navigation, a slightly smaller About icon, and a cleaner Activated label once licensed.",
                "Audit now opens with Details expanded by default in the full Settings window.",
            ],
            fixes: [
                "Fixed Settings dropdown menus staying dark in Light Mode.",
                "Fixed inverted eye colors on the License passport cover and inner page in Light Mode.",
                "Fixed the curl and npx installers hitting GitHub API rate limits (403) when resolving the latest release.",
            ]
        ),
        Entry(
            version: "0.9.48",
            date: "2026-11-27",
            features: [
                "Search across all Settings in any language and jump straight to the matching option with a highlight.",
            ],
            improvements: [
                "Cloud browser actions now finish in 1–3 seconds, fill and submit whole forms in one step, show the specific site and action while working, and hand off immediately when a site requires a human check.",
                "Verification code lookups now check connected Gmail accounts alongside Apple Mail in a single call.",
                "Refreshed app-wide icons with Phosphor, aligned menu bar card side pages with the bubble column, and switched wide-bubble hover timestamps to a corner glass pill so they never clip.",
                "Clicking outside an unpinned pointer-side card now closes it, and Copy History opens its saved file directly from streamlined Settings.",
            ],
            fixes: [
                "Fixed the notch panel occasionally inheriting Light Mode text and border colors over dark glass.",
                "Fixed Telegram and Signal occasionally returning the wrong reply when a sub-thread update or another message landed in the same thread mid-round.",
                "Fixed tapping a sub-thread or loop notification opening the side drawer instead of the main thread, and eliminated a first-frame height jump when pulling to reveal a thread.",
            ]
        ),
        Entry(
            version: "0.9.47",
            date: "2026-11-26",
            headline: "Notchi can make websites.",
            heroAssetName: "WhatsNew0947Promo",
            blurb: "Ask Notchi to turn notes, reports, or live trackers into standalone web pages with outlines, tabs, callouts, and charts. Pages stay private by default with shareable access links, and you can browse them anytime from the Websites drawer.",
            features: [
                "Ask Notchi to create and update standalone web pages with automatic outlines, callouts, collapsible sections, tabs, tables, and charts; copying a private page link includes its access key so it opens directly when shared.",
                "Ongoing topics and loops organize into dedicated sub-threads while keeping your main conversation clean with concise updates only when something matters; browse Sub-threads and Code threads from the side drawer.",
                "Copy history now has its own switch separate from Memory, with search, optional auto-delete schedules (7 days to 1 year, or forever), and per-app exclusions (password managers excluded by default).",
                "Messages and photos sent from Telegram or Signal now mirror to the other connected channel so both keep the full conversation.",
            ],
            improvements: [
                "Notification banners now show your question or task as the title and the reply as the body, and the menu bar card sits below Notification Center so banners always appear on top.",
                "Replies hide intermediate pre-tool chatter, address you directly as \"you\", and lead with the result instead of a work report.",
                "Double-clicking on buttons, toggles, links, or other controls no longer accidentally pins the panel.",
                "Older request audit entries automatically prune saved request bodies to keep disk usage small, alongside refined send button, caption, and card styling.",
            ]
        ),
        Entry(
            version: "0.9.46",
            date: "2026-11-25",
            headline: "Notchi connects to 30+ more apps.",
            blurb: "Connect Google Workspace, Slack, Discord, Microsoft Teams, Zoom, WhatsApp, Figma, Jira, HubSpot, and more in Settings → Connectors — or straight from a card in chat when Notchi needs one. Once you sign in, Notchi picks up where you left off.",
            features: [
                "Added 43 new built-in connectors across docs (Google Drive, Google Docs, Google Sheets, Google Slides, OneDrive, Airtable, Confluence, NotebookLM, Fathom), mail and meetings (Gmail, Google Calendar, Outlook, Zoom, Google Meet, Calendly, Cal.com), chat and social (Slack, Discord, Microsoft Teams, WhatsApp, YouTube, Reddit), projects and design (Figma, Canva, Jira, Asana, ClickUp, Trello, Monday, Todoist, TickTick, Google Tasks), developer and analytics (GitLab, Bitbucket, Sentry, Google Analytics, Google Search Console), and business (HubSpot, Attio, Intercom, Zendesk, Typeform, Gumroad).",
                "When a request needs an unconnected app, Notchi shows an inline card to connect it and automatically finishes your request once authorized.",
                "Third-party connectors powered by Composio show a privacy confirmation and policy link before connecting.",
            ],
            improvements: [
                "Organized Connectors in Settings with a Recommended tab and new Chat & Social and Business & CRM categories.",
                "Refreshed Settings controls and confirmation dialogs, and memory links now open directly in Finder.",
                "Updated the default app icon to the Eyes style, and refined Notchi's conversational tone.",
                "Loop updates mirrored to Telegram and Signal no longer repeat the loop prompt.",
            ]
        ),
        Entry(
            version: "0.9.45",
            date: "2026-11-24",
            improvements: [
                "Opening the notch and pulling or collapsing threads is faster and smoother.",
                "Model menus now show a single No Credit footer with an Add button instead of repeating the badge on every model.",
                "Cloud browser tasks automatically close old tabs so long browsing sessions stay fast.",
                "Moved the proactive notebook link under Proactive in Settings and added a Pages management row.",
                "Improved scrolling inside nested submenus so scroll gestures no longer pass through to the window behind Notchi.",
            ]
        ),
        Entry(
            version: "0.9.44",
            date: "2026-11-23",
            headline: "Notchi uses 71% less memory now.",
            blurb: "Resident memory dropped from 540 MB to 155 MB over long sessions, with peak usage down 63%, so Notchi stays light even when left running all day.",
            improvements: [
                "Cached link previews are compressed and old previews and version caches are cleaned up automatically.",
                "Copy replies now use your active model instead of switching to a separate background model.",
                "Signal now follows your macOS system proxy and Settings proxy, reconnecting automatically on changes.",
                "Cloud browser tasks avoid slow search pages and reconnect to running sessions faster.",
            ],
            fixes: [
                "Fixed Signal creating duplicate \"Notchi\" chats on transient network errors.",
            ]
        ),
        Entry(
            version: "0.9.43",
            date: "2026-11-22",
            headline: "Notchi now works in Signal.",
            blurb: "Link your Signal account in Settings → Channels with a QR code to chat with Notchi from your phone. Replies run on your Mac with your models and tools, and stay in Recent.",
            blurbAction: .signal,
            features: [
                "Hover over a message to see when it was sent.",
            ],
            improvements: [
                "The Original app icon now adapts to Dark Mode.",
                "On new installs, double-tapping Left Command opens the notch.",
                "Custom actions are opt-in for the long-press menu.",
                "Answer tags, capture links, and Telegram or Signal labels now share one compact row.",
                "Notchi's model icon uses Notchi's eyes.",
                "The cloud machine recognizes image and slider captchas and hands back the page link instead of asking for typed characters.",
            ]
        ),
        Entry(
            version: "0.9.42",
            date: "2026-11-20",
            features: [
                "Proactive messages keep a notebook of what you are waiting on. Open it in Settings.",
            ],
            improvements: [
                "Proactive messages adapt to how often you reply.",
                "Paid models in Settings are grouped by vendor.",
                "Telegram shows only the finished answer.",
            ]
        ),
        Entry(
            version: "0.9.41",
            date: "2026-11-19",
            features: [
                "Right-click an answer and choose Quote to reply to it, or to the text you selected.",
                "A thread can run several loops at once.",
                "⌘↵ saves a message or photos to the thread without a reply. Later answers use them as context.",
                "In Telegram, /note, /remind, /code, /loop, /actions and /issue work as in the notch.",
                "The menu bar card can open at the right edge of the screen. Set it in Settings → Appearance.",
                "Translate to your language replaces Translate to English and Translate to Chinese.",
            ],
            improvements: [
                "Double-tapping Right Command opens the top-right card by default.",
                "⌘F in the menu bar card opens Recent with the search field ready.",
                "Agent runs no longer stop after 40 steps.",
                "Notifications stay on screen long enough to read them.",
                "Link previews show icons for more sites.",
                "The cloud machine declines optional cookies on consent banners.",
            ],
            fixes: [
                "Fixed links in Chinese text including the punctuation after them.",
                "Fixed one unreadable loop erasing all saved loops.",
                "Fixed ⌘F leaving the cursor in the prompt.",
            ]
        ),
        Entry(
            version: "0.9.40",
            date: "2026-11-18",
            headline: "Introducing the menu bar mode.",
            blurb: "Click the Notchi icon in the menu bar to chat in a card under it. It shows the same conversation as the notch, and follows light or dark mode.",
            blurbSwitch: .menuBarIcon,
            features: [
                "This update turns the menu bar icon on.",
                "The menu bar card follows the system's light or dark appearance.",
                "+ in the prompt attaches files, photos or a folder.",
                "Pull down at the end of the menu bar card's messages to make it taller. Swipe up to shrink it.",
                "Jev can pin an answer so the card stays open. Turn it off in Settings → General.",
                "Answers that worked in a folder show \"Used a folder\". Hover shows the paths.",
                "The ⋯ menu has a switch for the cloud machine.",
            ],
            improvements: [
                "Scheduled tasks show their answer only when they finish.",
                "A loop says why it stopped. It pauses when the stop condition you wrote is met.",
                "Frequent proactive messages have no daily limit and follow up on any topic, paced by your replies.",
                "New Notchi models show a New tag for seven days.",
                "The intro animation uses Notchi's eyes.",
                "Memory recall puts notes that share numbers, emails or words with your message first.",
                "The cloud machine reads web pages with read_page instead of curl.",
                "Screenshots from the cloud machine are saved in Notchi instead of a public link.",
                "In the Settings window, Back sits on its own line under the window buttons.",
                "Long chats scroll without stutter.",
                "An answer's right-click menu lists Copy first, then Copy as Markdown.",
                "Routines and Sub-thread open as separate pages from the ⋯ menu.",
                "Regenerate, Regenerate with… and ⌘R are removed.",
            ],
            fixes: [
                "Fixed tapping a notification opening a second copy of Notchi.",
                "Fixed link previews showing cut corners.",
            ]
        ),
        Entry(
            version: "0.9.32",
            date: "2026-11-12",
            fixes: [
                "Fixed scheduled tasks taking actions beyond what you asked for.",
            ]
        ),
        Entry(
            version: "0.9.31",
            date: "2026-11-12",
            features: [
                "Notchi can message you first about due reminders, upcoming events and things you said you'd do. Set it in Settings → Chat.",
                "The shortcut can be a double-tap of Left or Right Command.",
                "In Telegram, /model switches the model.",
            ],
            improvements: [
                "Settings and History open in redesigned windows.",
                "Answers on the quick card show as plain text without a bubble.",
                "Long chats under the menu bar open faster and load older messages as you scroll.",
                "Esc closes the notch during an answer. The answer finishes and appears in Recent.",
            ],
            fixes: [
                "Fixed ⌘C not copying text selected in an answer.",
                "Fixed messages in a long chat scrolling out of view after sending.",
            ]
        ),
        Entry(
            version: "0.9.30",
            date: "2026-11-10",
            features: [
                "Custom endpoints have a Simple mode for small and local models.",
                "Questions from a Telegram chat also appear as a card under the menu bar.",
            ],
            improvements: [
                "In Telegram, messages sent while Notchi is working reach the current answer.",
                "In Telegram, several messages sent in a row are answered as one request.",
                "In Telegram, a reply to an older message continues that conversation without waiting.",
                "In Telegram, /stop stops the current answer.",
                "Notchi can read verification codes from recent emails in Mail.",
                "Commands run without asking, except ones that delete files.",
                "Image attachments in past chats show as larger pictures.",
                "Custom endpoint fields save as you type and show the full request address.",
                "Less space between an answer and the follow-up field.",
            ],
            fixes: [
                "Fixed Mail calls timing out after Notchi searched a large inbox.",
                "Fixed ssh commands hanging for minutes on an unreachable host.",
                "Fixed a connected cloud machine key going unused.",
            ]
        ),
        Entry(
            version: "0.9.29",
            date: "2026-11-09",
            features: [
                "Settings → Connectors connects Notion, Linear, GitHub and 9 other apps for Notchi to use.",
            ],
            improvements: [
                "Emails, posts and other text to paste arrive as one block with a copy button.",
                "On the top-right card, Settings opens in its own window.",
                "A free model's card shows its speed and intelligence instead of $0 rates.",
            ],
            fixes: [
                "Fixed picking a model in the notch's model menu closing the menu without switching models.",
            ]
        ),
        Entry(
            version: "0.9.28",
            date: "2026-11-06",
            improvements: [
                "In the menu bar chat, the prompt uses the same text size as the answers.",
                "In the menu bar chat, a long prompt no longer pushes the chat off the screen.",
                "In the menu bar chat, the bottom row stays while one of its menus is open.",
                "In the model menu, Notchi's groups carry a Notchi tag.",
            ],
            fixes: [
                "A chat closed mid-answer no longer shows \"Thinking…\" forever.",
                "When two answers stream at once, each shows its own progress.",
            ]
        ),
        Entry(
            version: "0.9.27",
            date: "2026-11-05",
            headline: "Notchi can now fill in web pages for you on a cloud machine.",
            features: [
                "With a cloud machine, Notchi can fill in and submit web pages for you in its browser.",
                "Notchi reads its own source code to answer questions about the app.",
            ],
            improvements: [
                "In the model menu, a folded group opens in a submenu beside the card.",
                "On Telegram, pictures from the cloud machine arrive as photos.",
                "Notifications show the app icon you picked.",
                "When you ask about selected text, your message shows only what you typed.",
                "Link previews are all drawn at the same size.",
            ]
        ),
        Entry(
            version: "0.9.26",
            date: "2026-11-04",
            headline: "You can now switch the app icon to Notchi's eyes.",
            features: [
                "Settings → General can switch the app icon to Notchi's eyes. It follows dark mode.",
                "Drop any file on the notch to ask about it. Word, RTF and OpenDocument files are read too.",
            ],
            improvements: [
                "App icon and menu bar icon settings are now in General.",
                "In the model menu, Notchi's free and pay-as-you-go models are folded. Click a group to open it.",
                "On Telegram, more than 10 photos sent at once arrive as one question, with the text you send right after.",
                "When you send more photos than a question can take, Notchi tells you how many were left out.",
            ]
        ),
        Entry(
            version: "0.9.25",
            date: "2026-11-03",
            headline: "You can now send bugs and ideas with @issue.",
            blurb: "Type @ on the prompt and pick Issue. What you write goes directly to the review & dev pipeline.",
            features: [
                "Type @issue to send a bug or idea to the review & dev pipeline.",
                "You can ask a follow-up while an answer is still coming. Esc stops both.",
                "Notchi reacts to your Telegram messages with an emoji.",
            ],
            improvements: [
                "Network calls and a plain git push no longer ask first. Forced pushes and commands that touch credentials still do.",
                "An answer now shows the folders it worked in.",
                "Questions from Telegram are marked on the Mac.",
            ]
        ),
        Entry(
            version: "0.9.24",
            date: "2026-11-02",
            headline: "Notchi can now send iMessages for you.",
            features: [
                "Notchi can send iMessage and SMS from the Messages app. You confirm each message first.",
                "You can drag the top-right card anywhere on screen. Click its handle to put it back.",
                "Notchi can now run commands from Telegram. Commands that need approval show buttons in the chat.",
                "A question that failed on another model can be sent again with Notchi.",
                "Command Code now has a zero data retention switch.",
            ],
            improvements: [
                "When a reply says something was done but no step backs it, Notchi checks again and says so under the reply.",
                "Notchi stops retrying a step that keeps failing and tells you what went wrong.",
                "Notchi now remembers the commands it ran in earlier turns and where it saved files.",
                "Confirming a delete now shows the files it would remove.",
                "Models and pricing now lists free models apart from pay-as-you-go ones.",
                "The top-right card now answers in place.",
                "Answer with the lid closed, Cloud machine, and copy sensing moved to Settings → Chat.",
            ]
        ),
        Entry(
            version: "0.9.23",
            date: "2026-10-30",
            headline: "Loops now run until you stop them.",
            features: [
                "Loops no longer end after a week. They stop when you stop them or on the end date you name.",
                "Answer with the lid closed moved to Settings → General and is on by default for new Telegram bots.",
                "Models that cost $0 now show FREE instead of 100% OFF.",
            ],
            improvements: [
                "Emoji reactions, link checks, and running commands are now on by default. To turn one off, ask Notchi in chat.",
                "Notchi's animation now moves in step across the panel, the notch, and the menu bar.",
                "Models and pricing now lists models from cheapest to most expensive.",
                "Settings now shows how much a survey reward is worth, and tells you once when it is added.",
            ],
            fixes: [
                "Messages no longer shift while a new bubble lands.",
                "A follow-up no longer pushes the question down while it waits.",
                "Recent no longer ends on a hard cut when agent status rows make it overflow.",
            ]
        ),
        Entry(
            version: "0.9.22",
            date: "2026-10-29",
            headline: "Notchi now syncs with Telegram both ways.",
            blurb: "Connect a bot in Settings → Telegram, and the messages you send it are answered on your Mac, in the same conversation as the notch. Notchi keeps answering while the screen is locked, and with Answer with the lid closed turned on, while the lid is shut.",
            features: [
                "Notchi can now read, write, and edit files anywhere on your Mac.",
                "You can now choose the model for quick decisions: Jev, Jev with your own TypeSafe key, or your own endpoint.",
                "Commands can now run in the background.",
            ],
            improvements: [
                "Files deleted by a command now go to the Trash.",
                "Notchi keeps a copy of each file before changing it.",
                "Research questions now get up to eight search rounds, up from three.",
                "Long tool output is saved to a file instead of being cut off.",
                "Cards in answers now sit inline with the text.",
                "Command Code chat now works when the `cmd` CLI fails to start.",
                "Suggested next questions now work with your own key or CLI.",
            ],
            fixes: [
                "Fixed Audit counting requests sent to your own provider as Notchi's.",
            ]
        ),
        Entry(
            version: "0.9.21",
            date: "2026-10-28",
            headline: "Notchi wakes up to 3x faster now.",
            features: [
                "Notchi's eyes now show while it thinks, searches, or runs a tool.",
                "The menu bar icon now moves while Notchi is answering.",
            ],
            improvements: [
                "The first wake after launch now takes 102–163 ms, down from 315–486 ms.",
                "Later wakes now take 65–79 ms, down from 65–116 ms.",
                "Switching sections in Settings now slides between them.",
                "Background work in the notch now shows only Notchi's eyes, without text.",
                "Audit now links to the Privacy Policy.",
            ],
            fixes: [
                "Fixed a conversation opened from Recent not showing that it was still answering.",
            ]
        ),
        Entry(
            version: "0.9.20",
            date: "2026-10-27",
            features: [
                "Audit now shows exactly what each request sent, and you can copy it.",
                "⌘↵ asks in the background and keeps the prompt open for the next question.",
            ],
            improvements: [
                "The main thread can no longer be deleted.",
            ]
        ),
        Entry(
            version: "0.9.19",
            date: "2026-10-26",
            headline: "You can now review every request Notchi sends.",
            features: [
                "Settings → Audit lists every request Notchi sends: the model, where it was sent, how long it took, and the tokens it used.",
                "Answers can show numbers as charts and details as cards.",
            ],
            improvements: [
                "Auto can now be turned off in the model list.",
                "Copy Sense replies in one line when a copy needs nothing saved.",
                "The Thread tab on the side page is now called Sub-thread.",
            ],
            action: .audit,
            actionAfter: 0
        ),
        Entry(
            version: "0.9.18",
            date: "2026-10-22",
            features: [
                "GLM-5.3-Flash stays 90% off until October 31.",
            ],
            improvements: [
                "A new button in the conversation header opens the side page on its Thread tab.",
                "Auto is now a regular choice at the top of the model menu.",
            ],
            fixes: [
                "Fixed tips and tours replacing text you had started typing.",
                "Fixed pulling down to open the conversation not working after a tour was left unfinished.",
                "Fixed results from copied text showing under Notchi's tour messages.",
            ]
        ),
        Entry(
            version: "0.9.17",
            date: "2026-10-21",
            features: [
                "New users get a short guided tour on first launch.",
            ],
            fixes: [
                "Fixed new installs listing only Auto until the model menu was opened.",
                "Fixed swipe up to close not working on the first run.",
                "Fixed empty space under a short Recent list.",
                "Fixed Copy Sense sometimes offering no actions for Chinese text.",
            ]
        ),
        Entry(
            version: "0.9.16",
            date: "2026-10-20",
            improvements: [
                "Command Code starts answering in about 2 seconds and can use Notchi's tools.",
            ],
            fixes: [
                "Fixed messages sometimes going blank when scrolling up in long conversations.",
            ]
        ),
        Entry(
            version: "0.9.15",
            date: "2026-10-20",
            fixes: [
                "Fixed an issue where Notchi could quit after acting on something you copied.",
            ]
        ),
        Entry(
            version: "0.9.14",
            date: "2026-10-19",
            features: [
                "Suggested next question works with your own key or CLI, using the model that answered.",
            ],
            improvements: [
                "Conversation titles, shortcut names, Memory and suggested questions no longer use your Notchi Balance.",
            ]
        ),
        Entry(
            version: "0.9.13",
            date: "2026-10-19",
            features: [
                "Answers to copied questions, and notes or reminders saved from copies, go to a separate thread, From copies.",
                "A line under an answer shows what your copies did after it. Click it to open them beside the conversation.",
            ],
            improvements: [
                "Routines and copies are two tabs of one page beside the conversation.",
                "Routines lists stopped routines, so you can resume them.",
            ]
        ),
        Entry(
            version: "0.9.12",
            date: "2026-10-18",
            headline: "Notchi can now search the web with the DeepSeek Search API.",
            features: [
                "Memory is now a folder of notes that Notchi writes and organizes itself.",
                "A copied question is answered in the conversation, with search and tools.",
            ],
            improvements: [
                "A copied note or reminder is saved right away, without a second copy.",
                "DeepSeek search is available in Settings → Search, using your DeepSeek key. Free until November 1, 2026, per DeepSeek's pricing.",
                "Settings has a redesigned wallet and model detail card.",
            ]
        ),
        Entry(
            version: "0.9.11",
            date: "2026-10-16",
            features: [
                "The model menu lists Notchi models and your own keys together, with search. Hide the ones you don't use in Settings → Models and Pricing.",
                "Models on sale show the discount and end date.",
            ],
            improvements: [
                "Reminders in another time zone ring on time, and news answers use each page's publish date.",
                "/loop typed in a conversation runs in that conversation.",
                "Notchi can save an image you sent to a folder.",
                "Usage marks requests Notchi made on its own, like chat titles.",
            ],
            fixes: [
                "A question that failed is no longer answered along with your next one.",
            ]
        ),
        Entry(
            version: "0.9.10",
            date: "2026-10-14",
            headline: "DeepSeek Harness and Command Code, in the notch.",
            features: [
                "DeepSeek Harness (dsh) and Command Code are available as engines, on your own account.",
                "Routines lists repeating tasks beside the conversation. Open it from ⋯.",
                "Repeating tasks can skip weekends and stop on a set date.",
                "Settings → General shows which permissions Notchi has.",
            ],
            improvements: [
                "Calendar events can repeat and use another time zone.",
                "Agent mode is now called Code.",
                "A provider's model list appears once its key or sign-in works.",
                "The notch stays open while a permission prompt is on screen.",
            ],
            fixes: [
                "Typing with a Chinese input method no longer brings back a sent message.",
            ]
        ),
        Entry(
            version: "0.9.9",
            date: "2026-10-13",
            features: [
                "The notch looks closer to Liquid Glass.",
                "Ask about the weather, your Wi-Fi, or songs you played in Music.",
                "Find a screenshot by the text in it.",
                "An answer about selected text can replace that text.",
                "Continue an answer that was cut off.",
                "Notchi can read the open Terminal or iTerm tab.",
                "Notchi can find text you copied earlier. Turn on Clipboard history in Settings → Chat.",
            ],
            improvements: [
                "Mail and file searches also look inside messages and files.",
                "Reminders can go to a chosen list and repeat until a set date.",
                "Memory in Settings → Chat lists what Notchi saved.",
                "Long conversations scroll more smoothly.",
            ],
            fixes: [
                "Some models no longer show raw tool calls or their reasoning in answers.",
            ]
        ),
        Entry(
            version: "0.9.8",
            date: "2026-10-12",
            features: [
                "Notchi can remember things about you. Turn on Memory in Settings → Chat.",
                "Notchi can read your Calendar, Reminders, Notes, Mail and Photos when you ask.",
                "Notchi can add events to Calendar and save reply drafts in Mail.",
                "Ask about files in Downloads, Desktop and Documents, or drop a file on the notch.",
                "Edit a question you already sent.",
            ],
            improvements: [
                "Dates in answers can be added to Reminders or Calendar.",
                "File paths in answers open in Finder.",
                "Code blocks are colored, and long ones fold.",
                "Wide tables scroll sideways and copy as Markdown.",
                "Long answers stream more smoothly.",
                "Lab settings moved to Settings → Chat.",
            ]
        ),
        Entry(
            version: "0.9.7",
            date: "2026-10-10",
            features: [
                "Notchi can suggest your next question in the reply field. Press Tab to use it.",
                "Command Code is back as an agent.",
            ],
            improvements: [
                "Notchi reads dates in older messages correctly, like “tomorrow” said last week.",
                "Link cards show the page name when a site blocks previews.",
            ],
            fixes: [
                "Scrolling inside a long message you are typing no longer crashes Notchi.",
            ]
        ),
        Entry(
            version: "0.9.6",
            date: "2026-10-09",
            improvements: [
                "Notchi answers “which is better” questions with a clear pick.",
                "History in the menu bar opens recent chats in the notch.",
                "Settings have clearer names, like Text actions.",
            ],
            fixes: [
                "With several displays, Notchi opens only on the one under the pointer.",
                "Scrolling up in long conversations is smoother.",
            ]
        ),
        Entry(
            version: "0.9.5",
            date: "2026-10-08",
            improvements: [
                "The notch's outline is thinner and appears only on hover or when the panel is open.",
                "Menus, settings and messages use the name Notchi.",
            ],
            fixes: [
                "The notch no longer bounces at the end of closing.",
            ]
        ),
        Entry(
            version: "0.9.4",
            date: "2026-09-30",
            improvements: [
                "The prompt shows a gift's name and amount when credit is added.",
                "With unified threads on, a question about selected text joins the main thread and shows the selection as a quote.",
            ]
        ),
        Entry(
            version: "0.9.3",
            date: "2026-09-30",
            improvements: [
                "Notchi can offer to turn on Link pre-check from the prompt.",
                "Closing an offer to turn on a feature stops further offers for that feature.",
                "The Dock icon and menu bar icon switches in Settings → General sit next to their labels.",
            ]
        ),
        Entry(
            version: "0.9.2",
            date: "2026-09-30",
            features: [
                "Right-click a message to reply to it or delete it.",
                "Emoji reactions are free for every account and can be turned on in Settings → Chat.",
                "Link pre-check, in Settings → Chat, asks before opening a link that Jev flags as unsafe.",
                "Run commands, in Settings → Lab, lets the chat model run shell commands on this Mac.",
                "A line typed to keep, such as a todo or an idea, is saved as a note without a reply.",
                "About has a 2-minute survey that adds credit after review.",
            ],
            improvements: [
                "Notes and reminders filed from Ask are saved without a Confirm card, and a line above the answer opens them.",
                "Jev in Copy Sense is free for every account.",
                "Settings has a new Chat page; the note destination is in General and copy sensing is in Shortcuts.",
                "Pricing, Usage, Balances and Privacy are listed on the balance card.",
                "Double-click pins the panel only on blank glass, not on buttons or text.",
                "Notifications show the reply text.",
                "Disconnecting a signed-in provider asks for confirmation.",
                "Esc in the history window clears the search before it closes the window.",
                "Settings opens faster.",
            ],
            fixes: [
                "Link cards and images keep their size while loading, so the thread no longer changes height.",
                "A follow-up that wraps to several lines no longer covers the last message.",
                "Opening a thread after sending a long line no longer overshoots and then drops.",
                "An unpinned answer window left behind another app no longer comes back to the front.",
                "Grok models served by Cursor show under xAI, and extra spaces in Cursor model names are removed.",
            ]
        ),
        Entry(
            version: "0.9.1",
            date: "2026-09-28",
            improvements: [
                "Opening the panel and moving between views use less CPU.",
            ],
            fixes: [
                "A thread no longer jumps to its oldest messages when an answer finishes.",
                "Switching from Chat to Capture no longer changes the panel's height.",
            ]
        ),
        Entry(
            version: "0.9.0",
            date: "2026-09-24",
            headline: "Keep one conversation in the notch.",
            blurb: "Turn on Unified threads in Settings → Lab, and everything you ask in the notch continues one conversation. The end of the last answer shows above the prompt; type to continue, or click it to open the whole thread.",
            features: [
                "Answers arrive as separate message bubbles, and pages they link to show as cards.",
                "Jev can react to your messages with an emoji once you have added to your Notchi Balance.",
                "Double-click the open panel to pin or unpin it.",
            ],
            improvements: [
                "Blend1 is retired, and Auto (US) is the default Notchi model.",
                "The Ask menu lists Notchi's Auto models first, with named models under More models.",
                "Model cards show where each Notchi model is served, and free models are marked Free.",
                "Message sounds now play when you send, when each reply arrives, and when a reaction appears.",
                "The Notchi privacy page lists what is logged, what is sent, and where it goes.",
                "Long conversations stay responsive as questions are added.",
                "Opening a conversation in a separate window is no longer available.",
            ]
        ),
        Entry(
            version: "0.8.6",
            date: "2026-09-21",
            features: [
                "The Ask model menu now switches between BYOK recents and Notchi's lineup.",
            ]
        ),
        Entry(
            version: "0.8.5",
            date: "2026-09-20",
            features: [
                "Copy sensing can use Jev to detect tasks, dates, questions, addresses, and order numbers.",
            ],
            improvements: [
                "Thinking in an agent round folds into one row and no longer splits the tool calls.",
            ]
        ),
        Entry(
            version: "0.8.4",
            date: "2026-09-19",
            improvements: [
                "Regenerate sits beside the question, hidden until you hover that row.",
                "The Balances table now names each credit and gift.",
            ]
        ),
        Entry(
            version: "0.8.3",
            date: "2026-09-18",
            headline: "Repeat a prompt with /loop.",
            blurb: "Type /loop before a prompt, in Ask or as an agent task, and Notchi runs it again on a schedule. A failed round or a lost connection doesn't end it; stop or continue it from the ⌘ menu.",
            improvements: [
                "The version list in What's New is now a column of tick marks.",
                "The Thinking row is hidden while a search is running.",
            ]
        ),
        Entry(
            version: "0.8.2",
            date: "2026-09-17",
            headline: "Run GLM-5.3-Flash on your Notchi Balance.",
            blurb: "Pick GLM-5.3-Flash in Ask and pay for it from your Notchi Balance. No Zhipu key, no separate subscription.",
            features: [
                "Type /loop before a prompt to repeat it every 10 minutes to once a day, in Ask or as an agent task.",
                "A model card shows its input, output, and cached prices before you spend on it.",
            ],
            improvements: [
                "Hold sensitivity replaces force-click pressure: Off, Low, Balanced, Instant.",
            ],
            fixes: [
                "A slow drag across selected text no longer opens Notchi.",
            ]
        ),
        Entry(
            version: "0.8.1",
            date: "2026-09-15",
            improvements: [
                "When Blend1 or another provider is busy, Notchi retries after the wait it asks for.",
                "Text is no longer cut to a fixed length in custom instructions, Prompt Shortcuts, Thinking, and search progress.",
                "Receipts open from Billing history, and the Blend1 ⋯ menu has icons.",
                "The ↑/↓ history counter animates as you step through questions.",
                "An agent task's page has a Stop button, and a task stopped early can still be followed up.",
            ],
            fixes: [
                "Blend1 answers are labeled Blend1 in footers, History, and model menus.",
                "Bold text next to Chinese punctuation no longer shows as asterisks.",
            ]
        ),
        Entry(
            version: "0.8.0",
            date: "2026-09-14",
            features: [
                "Introducing Blend1 — Notchi now has its own model. Pick it in Ask and type; no API key, just a balance you can see and top up.",
            ],
            improvements: [
                "Stop a reply in flight with Esc.",
                "When search fails, the answer says it was the search service — and no longer stalls.",
                "Pictures Grok generates stay in the reply.",
            ],
            fixes: [
                "Clicking a pinned panel takes the keyboard, so shortcuts like ⌘P work.",
                "Typing Chinese no longer flashes the menu bar between syllables.",
            ]
        ),
        Entry(
            version: "0.7.8",
            date: "2026-09-08",
            features: [
                "Cursor CLI joins the model list — Ask and agent tasks run on your own Cursor plan.",
            ],
            improvements: [
                "A failed answer can be retried on a different model, picked from the error row itself.",
                "Settings honours the ⌘P pin.",
                "Sweeping the model list no longer taps the trackpad on every row.",
            ],
            fixes: [
                "Hover hints are no longer clipped at the notch edge.",
            ]
        ),
        Entry(
            version: "0.7.7",
            date: "2026-09-05",
            features: [
                "Add a ready-made Prompt Shortcut for selected text — summarize, rewrite, reply, or translate — or write your own.",
            ]
        ),
        Entry(
            version: "0.7.6",
            date: "2026-09-01",
            improvements: [
                "Web searches show the topic immediately and keep progress visible through reasoning, searching, and reading.",
                "Sites being read appear together in a vertical list, then collapse into an expandable source list with the answer.",
            ],
            fixes: [
                "A dropped connection no longer leaves a cut-off reply looking complete.",
            ]
        ),
        Entry(
            version: "0.7.5",
            date: "2026-08-31",
            features: [
                "You can pause Force Touch for one or twelve hours, and turn it back on at any time.",
            ],
            improvements: [
                "Hover over a recent Ask or Agent model to see its details.",
                "Regenerate an answer with a different model from the new model menu.",
                "Notchi now sits flush with the physical notch and flows more smoothly into the menu bar.",
                "Press ↑ to fold Force Touch history back up.",
                "Firm Force Touch is now less likely to trigger by accident.",
            ],
            fixes: [
                "Longer translated labels no longer overlap nearby controls.",
            ]
        ),
        Entry(
            version: "0.7.4",
            date: "2026-08-29",
            improvements: [
                "The Ask model menu now remembers ten recent models instead of five.",
            ],
            fixes: [
                "Corrected the range of the cost efficiency score.",
            ]
        ),
        Entry(
            version: "0.7.3",
            date: "2026-08-29",
            improvements: [
                "The update chip stays in place while an update runs and fills with the download's progress.",
                "The panel holds open until the update finishes, then closes before Notchi relaunches.",
                "A failed update can be retried from the chip itself.",
            ]
        ),
        Entry(
            version: "0.7.2",
            date: "2026-08-28",
            features: [
                "Hover over any model to compare its speed, intelligence, cost efficiency, context window, and capabilities.",
            ],
            improvements: [
                "Models that cannot read images now continue with the text instead of failing the whole reply.",
                "Prompt Shortcut cards use richer colored glass and a clearer visual hierarchy.",
            ]
        ),
        Entry(
            version: "0.7.1",
            date: "2026-08-26",
            features: [
                "A new hover sensitivity level that opens only on click.",
                "Follow-ups accept pasted images.",
                "In Agent, \u{2318}\u{21A9} starts the task and opens its detail page.",
            ],
            improvements: [
                "Selected text appears as a quote below your instruction.",
                "A Prompt Shortcut always runs on the model it shows.",
                "Ask replies run as long as the question needs.",
                "Detached windows scroll to the newest reply.",
            ],
            fixes: [
                "A single ~ no longer swallows the rest of the line.",
                "The panel opens straight down instead of drifting sideways.",
                "An unfocused Notchi window responds to the first click.",
                "The Force Click card no longer leaves a gap when history is open.",
            ]
        ),
        Entry(
            version: "0.7.0",
            date: "2026-08-25",
            features: [
                "Force click selected text in any app to open a composer beside the pointer and use your Prompt Shortcuts.",
                "Force Touch keeps its own history, so you can reopen an earlier answer inside the same card.",
                "Agent’s / menu now lists enabled Codex skills and inserts their $name invocation.",
            ],
            improvements: [
                "Edit a Prompt Shortcut’s prompt, chord, model, and Force Touch visibility in one card.",
                "Prompt Shortcuts now open beside the pointer, keep one width from prompt to answer, and remain draggable.",
                "Selected-text capture now works across more browser, Electron, and PDF surfaces while preserving your clipboard.",
                "Appearance is grouped into Style, Behavior, and Displays, while Dock and menu-bar presence live in General.",
                "Model settings can refresh model lists on demand and distinguish matching names across backends.",
            ],
            fixes: [
                "Closing a Force Touch card no longer interrupts generation, and the completed answer still appears in history.",
            ],
            action: .forceClickPressure,
            actionAfter: 0
        ),
        Entry(
            version: "0.6.3",
            date: "2026-08-19",
            features: [
                "Note and Remind are one Capture mode: name a time and it files a reminder, otherwise a note. Capture stays pinned until you switch.",
                "Several images in an answer stack into a fan you can expand, then open any card in a lightbox.",
                "Ask can save a note or set a reminder for you; confirm on the card first.",
                "A bare image URL in an answer shows as the image itself.",
            ],
            improvements: [
                "Command Code is retired; the same models stay reachable through pi.",
                "Appearance settings group placement and behavior more clearly.",
                "Recent no longer folds away the moment you start typing.",
                "An empty detached composer closes itself when you leave it.",
                "CJK input candidates stay visible above the island while composing.",
            ],
            others: [
                "About credits the Interaction Kit image gallery and its license.",
            ]
        ),
        Entry(
            version: "0.6.2",
            date: "2026-08-18",
            features: [
                "Agent now supports pi, with every provider and model you've signed into through pi.",
                "Type a colon or quotation mark at the start of a prompt to enter Note mode.",
            ],
            improvements: [
                "Agent tasks show thinking, plans, file diffs, and tool output in a clearer work trail.",
                "Queue follow-ups while an Agent is running, or press Command-Return to interrupt the current round and send immediately.",
                "What's New adds version navigation for browsing earlier updates.",
            ],
            fixes: [
                "Instructions sent by interrupt no longer appear twice in Agent task history.",
            ]
        ),
        Entry(
            version: "0.6.1",
            date: "2026-08-16",
            features: [
                "A prompt shortcut can pin its own provider and model, separate from the notch's default.",
            ],
            improvements: [
                "The thinking-strength slider is hidden for models with no adjustable reasoning effort.",
                "The app bundle is about 2.5 MB smaller.",
            ],
            fixes: [
                "Command Code agent runs no longer fail with an unsupported reasoning-effort error.",
            ]
        ),
        Entry(
            version: "0.6.0",
            date: "2026-08-15",
            features: [
                "Stats summarizes chat and Agent messages, captures, token usage, active days, and streaks on this Mac.",
                "The activity calendar shows daily usage intensity and pages back through earlier history.",
            ],
            improvements: [
                "The Agent model picker puts recently used models first for the selected engine.",
                "Settings are reorganized into clearer Model, Capture, Appearance, and Stats sections.",
                "Command Code sign-in and its model catalog are ready immediately after relaunching.",
            ],
            fixes: [
                "Agent tasks reliably run CLIs installed through nvm, fnm, Volta, and other version managers.",
                "Update checks no longer stay busy for long when GitHub or a proxy is unreachable.",
            ]
        ),
        Entry(
            version: "0.5.8",
            date: "2026-08-13",
            features: [
                "Opening Notchi brings in selected text, with controls to drop it or turn the feature off.",
            ],
            improvements: [
                "The Agent model picker lays out models, thinking effort, and engines more clearly.",
                "Long conversations and Agent records open more smoothly.",
                "The copy button stays visible while scrolling through long code blocks.",
                "Prompt shortcut and detached session windows use tighter, more consistent spacing.",
            ],
            fixes: [
                "Agent engine and model choices no longer reset while CLI detection finishes after a relaunch.",
                "Multi-line follow-ups no longer clip against the input field's rounded corners.",
            ]
        ),
        Entry(
            version: "0.5.7",
            date: "2026-08-12",
            features: [
                "Run prompt shortcuts in a compact window beside the pointer, or keep them in the notch.",
                "Global prompt shortcuts can use double-tap Command or Option.",
            ],
            improvements: [
                "Chat and Agent now keep separate Recent lists.",
                "Agent history can be cleared without removing other history.",
                "Plain URLs in answers are now clickable.",
            ],
            fixes: [
                "Codex tasks resume correctly with the current CLI argument format.",
                "Floating menus no longer linger after scrolling Recent or switching between Chat and Agent.",
            ]
        ),
        Entry(
            version: "0.5.6",
            date: "2026-08-10",
            features: [
                "The summon shortcut can now be set to double-tap Command, with quick presets for Command and Option.",
            ],
            improvements: [
                "Settings menus show a checkmark beside the current selection.",
                "Reduce Motion now covers loading dots, agent status, and About controls.",
                "Header and idle controls gain tooltips and clearer VoiceOver labels.",
                "About links now respond visibly on hover.",
            ],
            fixes: [
                "Hovering Permissions or Advanced no longer highlights both sections.",
                "Checking for updates no longer shifts the About layout.",
            ]
        ),
        Entry(
            version: "0.5.5",
            date: "2026-08-09",
            features: [
                "Prompt shortcuts are AI-named and appear as modes in the `/` menu, ready to run on typed input.",
            ],
            improvements: [
                "Slash, model, folder, and agent option menus share a compact floating glass design.",
                "The input box expands smoothly across multiple lines.",
            ],
            fixes: [
                "Wrapping text no longer jumps or clips the first line.",
            ],
            others: [
                "About credits the thinking-orbs loading animation and its license.",
            ]
        ),
        Entry(
            version: "0.5.4",
            date: "2026-08-07",
            features: [
                "Ask and Agent open the page you ask for, in your default browser.",
            ],
            others: [
                "About gains a Buy Me a Coffee button.",
            ]
        ),
        Entry(
            version: "0.5.3",
            date: "2026-08-06",
            features: [
                "Ask's confirmation cards are now Liquid Glass dialogs: each change reads as a full sentence — \"Dock icon will change to Hidden\" — in every language Notchi speaks.",
            ],
            fixes: [
                "The first hover after a relaunch no longer freezes the notch: CLI availability is probed in the background, and the panel catches up the moment it lands.",
            ]
        ),
        Entry(
            version: "0.5.2",
            date: "2026-08-06",
            fixes: [
                "The Prompt action add button is no longer clipped at the top of the Shortcuts pane.",
            ]
        ),
        Entry(
            version: "0.5.1",
            date: "2026-08-06",
            features: [
                "Command Code joins the engines — one account, one sign-in, and about fifty models from a dozen labs to pick from.",
                "CLIs installed by nvm, fnm, volta or another version manager are now found and run correctly.",
            ],
            improvements: [
                "The agent picker's engine control is a dropdown that names each engine, and the card grows to fit it.",
                "Settings keeps one steady height and scrolls inside the panel, with a soft fade at the top edge.",
                "A history entry that settled twice now collapses to one row.",
            ],
            fixes: [
                "A resumed agent run no longer leaves a blank row in Recent.",
            ]
        ),
        Entry(
            version: "0.5.0",
            date: "2026-08-05",
            features: [
                "Shortcuts is its own Settings section — rebind the summon chord and every panel action.",
                "Prompt shortcuts: bind a chord to a prompt and run it on selected text in any app.",
                "Ask can change Notch's own settings; every change is confirmed on a card first.",
                "AnySearch joins the search backends — works without a key, add one for higher limits.",
                "French and Spanish interfaces.",
                "General shows live system permission status and lets you grant missing access.",
            ],
            improvements: [
                "Ask shows images only after you paste them, with multi-image attachments and per-image removal.",
                "What's New links out to the full release archive.",
            ],
            fixes: [
                "Accessibility permission survives updates — builds now carry a stable signing identity.",
            ],
            others: [
                "About links to GitHub, X, and the licenses.",
            ]
        ),
        Entry(
            version: "0.4.4",
            date: "2026-08-02",
            improvements: [
                "Hover sensitivity now has Low, Balanced, and Instant levels.",
                "Available updates appear as an Update to X button in Recent and the home row.",
            ]
        ),
        Entry(
            version: "0.4.3",
            date: "2026-08-01",
            features: [
                "Sensitivity in Settings → General sets how easily hover opens the notch.",
            ],
            fixes: [
                "Moving the mouse across the notch no longer opens it.",
            ]
        ),
        Entry(
            version: "0.4.2",
            date: "2026-08-01",
            improvements: [
                "About's outbound links are one line — GitHub, X, Privacy, Feedback.",
                "Appearance sits above General in Settings.",
                "The What's New cue is a glass chip beside Recent.",
            ],
            fixes: [
                "The sources popover shows all four rows instead of three between blank bands.",
            ]
        ),
        Entry(
            version: "0.4.1",
            date: "2026-08-01",
            improvements: [
                "Choosing a model is a menu now — one level per provider, listing chat models only, one row each, newest first.",
            ]
        ),
        Entry(
            version: "0.4.0",
            date: "2026-07-31",
            features: [
                "First launch plays a short intro instead of the three-step setup guide. About can replay it.",
            ],
            improvements: [
                "Notchi is 4.9 MB on disk, down from 14.6.",
                "With nothing set up, Ask reads “Choose model…” and lists any signed-in CLI.",
                "Settings rows and picker cards highlight on hover.",
                "The detached window's close button matches the header's other controls.",
                "Clearing history starts animating as soon as you confirm.",
            ],
            fixes: [
                "The newest OpenAI models no longer fail outright — Notchi stopped sending a temperature they reject.",
                "Tools work on gpt-5.6.",
                "A failed answer's “Try again” no longer appears in other conversations.",
                "Long tooltips wrap instead of running off the panel.",
            ]
        ),
        Entry(
            version: "0.3.4",
            date: "2026-07-29",
            improvements: [
                "Lists now dissolve at their top edge the way they already did at the bottom — Recent, the model picker, Shortcuts, the archive, and these notes.",
            ],
            fixes: [
                "Recent no longer opens with its first rows resting under the prompt.",
                "The app icon in About no longer carries a white rim on its corners.",
            ]
        ),
        Entry(
            version: "0.3.3",
            date: "2026-07-28",
            improvements: [
                "The keyboard reference moved to About → Shortcuts, and the About links read as grouped rows.",
            ],
            fixes: [
                "Answers no longer come back empty. Three things caused it: a search that kept rewording itself until no room was left to answer, a tool call the model wrote as plain text so nothing ran, and a length cap that cut reasoning models off before they spoke. Search now steps aside after three rounds, a call written as text still runs, the cap is gone — and a round that still ends silent is retried once, then kept in Recent marked Failed instead of vanishing with your question.",
                "Tooltips no longer flash off-centre or get clipped on the left-most icon.",
                "The thinking orb sits level with the word beside it on Chinese lines.",
            ]
        ),
        Entry(
            version: "0.3.2",
            date: "2026-07-27",
            fixes: [
                "The Clear History confirmation no longer shows up in the resting notch on other displays.",
            ]
        ),
        Entry(
            version: "0.3.1",
            date: "2026-07-27",
            features: [
                "A Shortcuts pane in Settings lists every chord the app answers to.",
            ],
            improvements: [
                "Where Enter sends the line now reads on the Ask pill instead of trailing the caret.",
                "Clear History can wipe just the last 24 hours.",
                "Claude Code names the concrete model — \"Opus 5\", not \"Opus\"; the \"Default\" row is gone.",
                "The model menu ends in \"More models…\", into the full catalog.",
                "Model detail drops the Speed / Intelligence bars.",
                "Agent notifications name the task, or why it failed.",
                "Tear-off strips show a grab cursor.",
            ],
            fixes: [
                "Tab while composing an agent task no longer tears the compose down.",
            ]
        ),
        Entry(
            version: "0.3.0",
            date: "2026-07-26",
            features: [
                "Point Notch at your own OpenAI-compatible endpoint — Ollama, LM Studio, vLLM, a gateway, or a vendor not listed. The key is optional.",
                "Ask about your own record: the assistant can search the questions, notes, reminders and agent tasks you've kept here.",
            ]
        ),
        Entry(
            version: "0.2.6",
            date: "2026-07-26",
            features: [
                "Drag the input row out of the notch to get a standalone composer window.",
                "Sending an Ask from that composer turns the window into the conversation.",
            ],
            improvements: [
                "Settings picks the provider first, then that provider's models.",
            ]
        ),
        Entry(
            version: "0.2.5",
            date: "2026-07-25",
            features: [
                "Type / on an empty prompt to pick where the line goes — Ask, Note, Remind, Agent.",
                "Tab now arms a destination before you type; the placeholder says which one.",
            ],
            improvements: [
                "Hover tooltips are built in the island's own glass.",
                "The search line no longer trails off in dots.",
            ],
            fixes: [
                "Tooltips no longer get clipped at the island's edge or nudged off target.",
            ]
        ),
        Entry(
            version: "0.2.4",
            date: "2026-07-25",
            features: [
                "New menu bar icon — open Notch, start a chat, switch model, reach History and Settings. Toggle it in Settings → General.",
            ],
            improvements: [
                "The progress line now names what it's searching for.",
                "The thinking orb changes when a search digs deeper.",
                "Claude Code models show their real name instead of the CLI alias, and follow the CLI when it updates.",
                "Torn-off sessions carry the panel's own composer, and fade softly at the bottom.",
                "Settings actions and the first-run buttons answer a hover; one tooltip style everywhere.",
                "Proxy moved into a folded Advanced block in General.",
            ],
            fixes: [
                "The status line and answer footer no longer crowd the answer.",
                "The placeholder no longer lingers after a ⇧⏎ line break.",
            ]
        ),
        Entry(
            version: "0.2.3",
            date: "2026-07-24",
            features: [
                "Notch now speaks Japanese and Korean — pick 日本語 or 한국어 in Settings, or let it follow your Mac.",
            ],
            improvements: [
                "Ask ⇄ Agent now flips in one continuous move: the word wipes open beside its mark as the well slides across.",
            ]
        ),
        Entry(
            version: "0.2.2",
            date: "2026-07-23",
            features: [
                "New Grok engine — pick Grok CLI for chat or Agent tasks, signed in with your own xAI account (grok login, or XAI_API_KEY).",
            ],
            improvements: [
                "A dotted thinking orb now sits by the status word — a globe while it searches, orbits while a tool runs.",
                "Progress shows the instant the model reaches for a tool, not after its arguments finish streaming.",
                "A search running under a spoken preface keeps its progress line instead of stalling mid-answer.",
            ],
            fixes: [
                "Agent model picker no longer overflows its edges or clips to a single row when you switch engines.",
            ]
        ),
        Entry(
            version: "0.2.1",
            date: "2026-07-21",
            features: [
                "Answers now render LaTeX math as clean symbols (x², α, √) and preview linked images and PDFs inline — tap to open.",
            ],
            improvements: [
                "Follow up on an agent task straight from the notch panel — earlier rounds stay on screen.",
                "Back out of an agent's detail page with ← or the new back button.",
                "Model names show capitalized across the pickers.",
                "Lighter, lit Liquid Glass look for the model and Ask pickers.",
                "Softer top/bottom fade on more scrolling lists.",
            ],
            fixes: [
                "An agent's final answer no longer prints twice in its work trail.",
                "A running agent task no longer shows twice in Recent.",
            ]
        ),
        Entry(
            version: "0.2.0",
            date: "2026-07-19",
            features: [
                "New Agent mode — point Notch at a project folder, describe a task, and it runs autonomously in the background, powered by your own Codex or Claude CLI.",
                "Agent tasks take image attachments, survive a restart with one-tap Resume, notify you when done, and join Recent & History.",
                "Detach any conversation or agent run into a floating window; drag it back over the notch to merge.",
                "The closed notch shows the live step and elapsed time while work runs — toggle in Settings → Appearance.",
                "Proxy support, manual or auto-detected, applied to Notch and the CLIs it spawns — Settings → General.",
            ],
            improvements: [
                "Settings reorganized — a new Appearance tab; General now holds shortcut, language, launch-at-login, and proxy.",
                "⌘⇧I opens a quick picker for the agent's model and reasoning effort.",
                "Correct vendor logos for more model families (Gemma, Qwen QwQ, Yi, Hunyuan, Doubao, Ernie, and more), plus Codex's real mark.",
                "A model picked in Settings now sticks in the Ask quick menu.",
                "Agent mode remembers your last project folder and stays selected after relaunch.",
                "Feedback link added to Settings → About.",
            ],
            fixes: [
                "Fixed a case where two copies of Notch could run at once.",
            ]
        ),
        Entry(
            version: "0.1.16",
            date: "2026-07-12",
            features: [
                "Hide the virtual notch on external displays while an app is full-screen — new toggle in Settings → General.",
            ],
            improvements: [
                "Streaming answers reveal at a smooth, even pace instead of in bursts.",
                "Newly streamed text fades in as it appears.",
                "The wait line shimmers while working, with elapsed time on longer waits.",
            ]
        ),
        Entry(
            version: "0.1.15",
            date: "2026-07-11",
            features: [
                "New Codex model — keyless: uses your ChatGPT sign-in, billed to your ChatGPT plan (needs the Codex CLI).",
                "Notes can save to plain Markdown files in a folder you choose, instead of Apple Notes.",
            ]
        ),
        Entry(
            version: "0.1.14",
            date: "2026-07-10",
            features: [
                "Provider filter in the model picker, with configured providers listed first.",
            ],
            improvements: [
                "Direct answers for stable questions; time-sensitive ones still search the web first.",
                "Free OpenRouter models fail over to an alternate model when one is unavailable.",
                "Model capabilities are shown as tags, and Show all models stays pinned while the list is expanded.",
                "Faster rendering for streaming answers and the Recent list.",
                "Large history archives no longer delay launch or saving.",
                "Model lists are cached for an hour, avoiding a refetch each time Settings opens.",
                "Larger click targets for the idle prompt's trailing icons.",
            ],
            fixes: [
                "Notch controls no longer lose contrast in Light Mode.",
            ]
        ),
        Entry(
            version: "0.1.13",
            date: "2026-07-09",
            features: [
                "One searchable model picker across every provider — speed, context, and capabilities at a glance.",
                "Vercel AI Gateway added as a provider.",
                "A History window holds the full archive — search it, filter by Ask, Notes, or Reminders.",
                "Copy an image and it previews above the prompt.",
                "Pin from the idle prompt — ⌘P no longer needs an answer on screen.",
            ],
            improvements: [
                "Copied text previews above the prompt again.",
                "Provider and API key fold into a collapsed section; picking a model without a key jumps to its setup.",
                "Clear and See all history moved to the end of Recent, out of the ⋯ menu.",
                "Long answers stream more smoothly.",
            ],
            fixes: [
                "Stop freezes exactly the text on screen — a late chunk can no longer overwrite it.",
                "Items past the newest 50 move to History instead of being dropped.",
            ]
        ),
        Entry(
            version: "0.1.12",
            date: "2026-07-07",
            features: [
                "Ask can now read a web page, not just search — it opens a result to dig deeper.",
                "Shows which model actually answered when using OpenRouter's free auto-router.",
                "Free OpenRouter models are ranked by popularity — top picks up front, the rest in a submenu.",
                "Copy an answer as plain text or as Markdown — both from the footer.",
            ],
            improvements: [
                "Cut-off answers now say so instead of trailing off silently.",
                "Very long conversations no longer hit a hard context error — oldest turns trim first.",
                "Settings hints tuck behind a small ⓘ, and tooltips match the app's dark glass look.",
                "Recent captures: tap the row safely; jumping out to Notes or Reminders is its own button now.",
            ],
            fixes: [
                "Removed \"Save to Notes\" (and ⌘S) from answers.",
                "Removed the \"light model for quick tasks\" setting — everything uses your main model now.",
            ]
        ),
        Entry(
            version: "0.1.11",
            date: "2026-07-07",
            features: [
                "Notch is now Notchi — new name, same app.",
            ],
            improvements: [
                "Long questions collapse to a short preview — Show more expands, and very long text scrolls inside the bubble.",
                "Custom instructions now live in Settings → AI.",
                "The copy-sensing setting shows a small diagram of the ⌘C gesture.",
                "About panel regrouped: version and update check beside the name, links under Updates and More.",
                "Tighter hint copy across Settings.",
            ],
            fixes: [
                "Pasting a very long question no longer freezes the panel.",
            ]
        ),
        Entry(
            version: "0.1.10",
            date: "2026-07-05",
            features: [
                "Copy something that reads as a note or reminder, and the closed notch quietly offers to save it — press ⌘C again to file it.",
                "Filter Recent to just Notes, Reminders, or Ask from the menu.",
            ],
            improvements: [
                "Keyboard shortcuts for a finished answer: ⌘C copy, ⌘S save to Notes, ⌘R regenerate.",
                "Translate, summarize, and titles can now route to a lighter, faster model — configurable in Settings.",
                "Check for updates on demand from Settings → About.",
                "Smoother placeholder text and recent-list animations.",
            ]
        ),
        Entry(
            version: "0.1.9",
            date: "2026-07-04",
            features: [
                "Copy a screenshot and ask about it directly — vision-capable models can now see the image.",
                "Save an answer straight to Apple Notes from the footer, right beside Copy.",
            ],
            improvements: [
                "Model shortlists and defaults now update automatically without an app update.",
                "Fixed an intermittent issue where the prompt field could briefly show system text-completion suggestions.",
                "Multi-turn follow-ups are more robust against malformed context.",
            ]
        ),
        Entry(
            version: "0.1.8",
            date: "2026-07-04",
            features: [
                "Pin an answer to keep it open when your cursor leaves — click the pin, or press ⌘P.",
                "Copy answer and Regenerate buttons now sit in the answer's footer.",
            ],
            improvements: [
                "Reopening the notch returns you to the page you left, not a blank prompt.",
                "Typing in Settings no longer folds the panel when the pointer drifts off the island.",
            ]
        ),
        Entry(
            version: "0.1.7",
            date: "2026-07-03",
            features: [
                "The AI can ask a clarifying question — tap an option to answer.",
                "Launch at login, in Settings → General.",
            ],
            improvements: [
                "Hover the busy notch to get back to the streaming answer.",
                "Voice tools like Typeless can now type into the prompt.",
            ]
        ),
        Entry(
            version: "0.1.6",
            date: "2026-07-02",
            features: [
                "Math is now computed with an exact calculator, so answers to arithmetic, percentages, tips, and conversions are always right.",
                "Web search now supports Keenable as a backend — add your key in Settings → Search.",
                "Pick which engine powers web search with the new Search backend picker in Settings.",
                "Press ↑ / ↓ in the prompt to recall your previous questions, like a terminal.",
                "Search status now names the page it's reading (e.g. \"Reading tmtpost.com\").",
            ],
            improvements: [
                "Your half-typed question is now restored when you reopen the notch.",
                "⌘, opens Settings only when Notch is the active app.",
                "The AI stops re-searching and answers instead of looping on unanswerable queries.",
                "Translate chip shows just the destination language (e.g. \"→En\").",
                "Multi-line question bubbles use a cleaner rounded card.",
            ],
            fixes: [
                "Stray tool-call markup from MiniMax/DeepSeek/GLM/Kimi/Qwen no longer leaks into answers.",
            ]
        ),
        Entry(
            version: "0.1.5",
            date: "2026-06-29",
            features: [
                "Guided first-run setup, right in the notch.",
                "Get notified when an answer finishes after you walk away.",
                "Privacy link in Settings.",
            ],
            improvements: [
                "Copied text is now available to the model for any question.",
                "Answers no longer shift when streaming ends.",
                "Calmer \"thinking\" animation.",
                "Clipboard preview now leads with a quotation mark.",
            ],
            fixes: [
                "Transient network failures now retry before erroring.",
                "No more blank frame between rounds.",
                "Refocusing the prompt no longer selects all text.",
                "Stray tool-call markup is filtered out of answers.",
            ]
        ),
        Entry(
            version: "0.1.4",
            date: "2026-06-27",
            improvements: [
                "Recent's settings and Clear controls now sit in a fixed bar at the bottom-left.",
                "Faster to open a long history.",
            ]
        ),
        Entry(
            version: "0.1.3",
            date: "2026-06-27",
            features: [
                "Set your own Exa search key in Settings → Search to power web search for every model.",
                "Thinking dots now stay lit beside the notch even after the panel folds away mid-answer.",
            ],
            fixes: [
                "A question now shows in Recent right away with an \"Answering…\" marker.",
            ]
        ),
        Entry(
            version: "0.1.2",
            date: "2026-06-25",
            features: [
                "While thinking, Notch now drifts through evocative mood words — Gazing, Dreaming, Shimmering — that cross-fade one into the next, instead of bare dots.",
            ],
            fixes: [
                "Answers grow smoothly as they stream — no more per-line jump.",
                "Long answers no longer go pale mid-stream and re-brighten at the end.",
                "The screen no longer blanks for a beat while a web search runs.",
                "Your own question is now selectable — drag to highlight and copy it.",
            ]
        ),
        Entry(
            version: "0.1.1",
            date: "2026-06-24",
            fixes: [
                "In a conversation, every line you type is now a follow-up question — no more accidental Note/Remind routing mid-chat.",
                "Performance: opening the recent list is now snappier.",
            ]
        ),
        Entry(
            version: "0.1.0",
            date: "2026-06-23",
            features: [
                "Notch can now search the web to answer — live results, no extra setup.",
                "Answers grounded by a search show their sources beneath, each opening the original page.",
                "Providers without web search are tucked into a submenu, so the picker leads with the ones that can.",
            ],
            fixes: [
                "Switching models now takes effect immediately — no Save step.",
            ]
        ),
        Entry(
            version: "0.0.8",
            date: "2026-06-22",
            features: [
                "Translate now flips between your two preferred languages and shows the direction on the chip.",
                "A failed answer now shows what went wrong, with a one-tap Try Again or Open Settings.",
            ],
            fixes: [
                "Clipboard action chips no longer stop responding after backing out of a save.",
            ]
        ),
        Entry(
            version: "0.0.7",
            date: "2026-06-22",
            features: [
                "Double-tap ⌥ to summon Notch — the new default shortcut.",
                "Choose which clipboard quick-tools (Summarize, Translate, Proofread…) show up, in Settings → General.",
                "Closing now settles with a soft spring instead of snapping shut.",
            ],
            fixes: [
                "Long clipboard summaries and translations are no longer cut off mid-thought.",
                "Timed reminders no longer occasionally lose their time and never fire.",
            ]
        ),
        Entry(
            version: "0.0.6",
            date: "2026-06-19",
            features: [
                "Set a global shortcut to summon Notch (default ⌥Space) in Settings → General.",
                "Chinese relative dates now become reminders.",
                "Closing now fades the content out before the shell retracts.",
            ],
            fixes: [
                "Chinese/Japanese/Korean input candidates now show above the island while typing.",
                "Re-granting Reminders access after revoking it no longer needs a restart.",
                "A corrupted Recent entry no longer wipes the whole history.",
                "Interrupted answers are marked instead of cut off silently.",
            ]
        ),
        Entry(
            version: "0.0.5",
            date: "2026-06-19",
            features: [
                "Copied text now previews inside the prompt without collapsing Recent.",
                "Clipboard actions show one chip; the rest unfurl on hover.",
                "\"What's New\" is now a permanent link in Settings.",
            ],
            fixes: [
                "Saving to Apple Notes is more reliable, including non-English Notes folders.",
                "Recent rows no longer leave a text halo when scrolling behind the prompt.",
            ]
        ),
        Entry(
            version: "0.0.4",
            date: "2026-06-18",
            features: [
                "After an update, a quiet \"what's new\" hint shows up next to the prompt.",
                "Press ⌘↵ from the prompt to read what changed in each release, any time.",
            ]
        ),
        Entry(
            version: "0.0.3",
            date: "2026-06-10",
            features: [
                "Notch wakes up noticeably faster when you first hover.",
            ],
            fixes: [
                "Coming back from Settings now lands you right back in the prompt.",
            ]
        ),
    ]

    private let lastSeenVersionKey = "whatsnew_last_seen_version"

    /// Debug switch: when on, the cue and panel always appear and never record
    /// "seen", so What's New can be re-opened any number of times. Off by default.
    /// Flip it without a rebuild via either:
    ///   · `defaults write com.notchglass.app whatsnew_always_show -bool YES`
    ///   · launching with the `NOTCH_WHATSNEW_ALWAYS=1` environment variable
    /// (Set the default back to NO / unset the env var to restore normal once-per
    /// -version behaviour.)
    static let alwaysShowKey = "whatsnew_always_show"
    static var alwaysShow: Bool {
        if let env = ProcessInfo.processInfo.environment["NOTCH_WHATSNEW_ALWAYS"],
           env == "1" || env.lowercased() == "true" {
            return true
        }
        return UserDefaults.standard.bool(forKey: alwaysShowKey)
    }

    private init() {
        entries = Self.sorted(Self.bundled)
        unseenVersion = Self.resolveUnseenVersion(key: lastSeenVersionKey)
    }

    // MARK: - "Seen once per version"

    /// The running build, normalized to the same string `UpdaterService` compares.
    private var currentVersion: String { UpdaterService.currentVersion }

    /// Resolve, once at launch, whether the cue should announce this build — and
    /// record a baseline on a brand-new install so the very first launch stays
    /// quiet. A first-ever launch (no stored version) is treated as "seen": we
    /// don't pop What's New before the user has done anything. Only a genuine
    /// version *change* from a known baseline announces.
    private static func resolveUnseenVersion(key: String) -> String? {
        let current = UpdaterService.currentVersion
        // Debug switch wins: always announce, and never record a baseline.
        if alwaysShow { return current }
        guard let seen = UserDefaults.standard.string(forKey: key) else {
            UserDefaults.standard.set(current, forKey: key)
            return nil
        }
        return seen != current ? current : nil
    }

    /// Record that the user has now seen the notes for the running build, so the
    /// cue doesn't fire again until the next update. Clears `unseenVersion`, which
    /// dismisses the input-row cue.
    func markSeen() {
        // With the debug switch on, the cue is meant to persist — don't record a
        // baseline and don't clear the announce, so What's New keeps coming back.
        guard !Self.alwaysShow else { return }
        UserDefaults.standard.set(currentVersion, forKey: lastSeenVersionKey)
        unseenVersion = nil
    }

    // MARK: - Ordering

    /// Newest version first, so the panel leads with the latest release.
    private static func sorted(_ entries: [Entry]) -> [Entry] {
        entries.sorted { UpdaterService.isNewer($0.version, than: $1.version) }
    }
}
