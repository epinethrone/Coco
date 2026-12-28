<p align="center"><img src="docs/showcase/coco.png" width="100%" alt="Coco. Your Hermes Agent, on your iPhone."></p>
<p align="center"><a href="#the-tour"><b>Take the tour</b></a> · <a href="#what-you-need"><b>Build Coco</b></a> · <a href="docs/feed-and-ideas.md">Set up Feed &amp; Ideas</a> · <a href="../../discussions">Discussions</a></p>

# Coco for iPhone

**Your Hermes Agent, away from the desk.** Coco is a native SwiftUI client for [Hermes Agent](https://github.com/NousResearch/hermes-agent). Point it at your Hermes dashboard, open a conversation and follow the work from your iPhone. The agent runs on the computer you connect to, not on your phone. That computer still needs to be reachable, and Hermes uses the models and tools configured there.

## Why Coco?

- **See what happened, not just what the assistant said.** Open Activity to see a task’s steps and outcome. Check an in-chat approval before you let a pending action proceed.
- **Pick up where you left off.** Open an existing conversation, search its transcript, or select a model for the conversation when your host exposes that choice.
- **Go from something worth reading to something worth doing.** Bring a Feed story into chat with Discuss, or review an Idea before asking Hermes to start. Neither opening a story nor reading an Idea starts agent work.
- **Keep the host and account choices yours.** Coco connects to your configured dashboard. Connector availability comes from the host, and enabling a connector doesn’t itself authorize that source for personalization.

Coco’s soft corners, quiet icons and playful approach to showing work in progress were inspired by **Muse’s design**. Coco is independent; it isn’t a Muse client or an official Hermes Agent app.

## The tour

These are **real Coco screens**, captured from a demo build and filled with made-up sample data. The phone frames and backgrounds were added. No real conversation or signed-in account is shown.

### 01 · Chat

<img src="docs/showcase/ride.png" width="100%" alt="Coco chat: a question about commuter e-bike battery size, an answer, and a sketched weekend route.">

Ask from your phone and follow the reply as it streams. Dictate a message, attach photos and files, swipe to reply to one message, or search inside a long conversation. [Composer](Hermes/Composer.swift) · [Search in a conversation](Hermes/ChatInConversationSearch.swift) · [Approvals](Hermes/Backend/HermesChat.swift)

### 02 · Activity

<img src="docs/showcase/activity.png" width="100%" alt="Two Coco screens. Activity while connected, with four sample tasks including one that failed. The e-bike route task, opened to its four completed steps.">

Tap your agent’s picture to see what it has been doing. Open a task for its summary and recorded steps. Look at the last row: sending the invite failed, and Coco says so. **Drafted and sent are different outcomes**, and Coco keeps them apart. [Task details](Hermes/ActivityViews.swift) · [How outcomes are recorded](Hermes/ActivityWork.swift)

### 03 · Feed

<img src="docs/showcase/read.png" width="100%" alt="Coco Feed: a sample story about e-bike range with a small comparison table, a Discuss button and an info button.">

Something to read, chosen around interests your Mac works out from sources you allow. The info button explains why a story is there. **Discuss** brings it into chat. Like a story, hide it, or write your own instructions for the feed. Feed is optional and needs the [paired Mac setup](docs/feed-and-ideas.md). [Feed](Hermes/Feed.swift) · [Host posts and source links](Hermes/FeedHostProjection.swift)

### 04 · Ideas

<img src="docs/showcase/plan.png" width="100%" alt="Two Coco screens. A list of sample ideas. A weekend ride idea, opened to what is included, why it was suggested and a Let’s do it button.">

Work your agent offers to do. Open an idea to see what you would get and why it was suggested. Reading one starts nothing. When you go ahead, Hermes’ normal permissions and model costs still apply. [Ideas](Hermes/IdeasTab.swift)

### 05 · Connectors

<img src="docs/showcase/tools.png" width="100%" alt="Coco Connectors: Gmail, Google Calendar and Google Drive, followed by Slack.">

Search the services your Hermes computer offers, then connect, reconnect or disconnect an account. You sign in on the service’s own page. The list comes from your host, so yours may differ from the picture. [Connectors](Hermes/SettingsConnectors.swift) · [Host calls](Hermes/Backend/ConnectorLink.swift)

## Everything else in the app

| | What it does | Code |
|:--|:--|:--|
| 🛡️ **Permissions** | Review a request before a pending action goes ahead. | [Profile](Hermes/ProfileView.swift) |
| 🕰️ **Scheduled** | See routines, edit them and read their run history where the host supports it. | [Editor](Hermes/RoutineEditorView.swift) · [History](Hermes/RoutineRunHistoryView.swift) |
| 🎯 **Goals** | Keep goals, milestones and progress on your device. Discuss a plan in chat. | [Goals](Hermes/GoalsTab.swift) |
| 🗂️ **Library** | Browse and preview files and media from your Hermes computer. | [Library](Hermes/LibraryTab.swift) |
| 🧩 **Skills and tools** | Read skills. Turn skills and tool groups on or off over HTTPS. | [Skills](Hermes/SettingsSkills.swift) · [Tools](Hermes/SettingsToolsets.swift) |
| 📊 **Usage** | See the last 30 days by model, as counted by Hermes. | [Usage](Hermes/SettingsUsage.swift) |
| 💻 **Installations** | Save more than one Hermes dashboard. | [Installations](Hermes/SettingsInstallations.swift) |
| 🔒 **App lock** | Optionally require Face ID, Touch ID or your passcode to open Coco. | [App lock](Hermes/Backend/AppLockManager.swift) |
| 🎨 **Seven chat themes** | Ice, sand, sky, lavender, pink, amber and mint, each for light and dark. | [Themes](Hermes/HermesApp.swift) |

## What you need

**Build from source.** This is an Xcode project, not an App Store download. Start with chat; Feed and Ideas are optional.

- A Mac with Xcode 27 and an iPhone on iOS 27.
- An Apple account signed in to Xcode. A free one works; apps signed with it stop opening after
  7 days, so build again to renew.
- Hermes Agent running on a computer your iPhone can reach.

## Build it

```sh
# Paste the HTTPS URL from the green Code menu at the prompt.
printf "Repository URL: "
read -r REPO_URL
git clone "$REPO_URL" coco
cd coco
cp Config/Local.xcconfig.example Config/Local.xcconfig
```

Put your Apple team ID in `Config/Local.xcconfig` (Xcode, Settings, Accounts). Git ignores that
file. Then open `Hermes.xcodeproj`, choose your iPhone and press Run. The bundle identifier is
derived from your team ID for a new installation.

**Updating an existing installation:** set `COCO_BUNDLE_ID` in `Config/Local.xcconfig` to the
existing app's exact bundle identifier before building. The new team-derived default is different
from older custom identifiers: using it installs a separate app and does not migrate the old app's
data or Keychain. Verify the signed app's identifier before installing; never uninstall the old app
to perform an update. This configuration does not itself migrate data between identifiers.

## Connect it

On the computer that runs Hermes:

```sh
hermes dashboard password          # choose a username and password
hermes dashboard --host 0.0.0.0    # serve it on your network, port 9119
```

In the app, enter the address, username and password. Plain `http://` is accepted only for local
and private addresses, such as `http://my-mac.local:9119`. Anywhere else needs `https://`;
[Tailscale Serve](https://tailscale.com/kb/1312/serve) is an easy way to get it. Never put the
dashboard on the open internet without HTTPS.

Chat and settings work with an unmodified Hermes. Two small plugins improve what the app can show;
see [host-extension](host-extension/README.md).

## Feed and Ideas (optional)

These need a Mac with Apple Intelligence and a small addition to the Hermes dashboard. Follow
[docs/feed-and-ideas.md](docs/feed-and-ideas.md). Personalized editions and host proposals need that setup. Ideas also includes general starting points that aren’t based on your personal conversations.

## Privacy

- Dashboard credentials are stored in the [device Keychain](Hermes/Backend/Keychain.swift).
- Nothing is read for Feed or Ideas until you grant that source. Interests are worked out on your
  Mac by Apple's on-device model. The selected Hermes writer receives published material for Feed and subject and tool names for Ideas. Cloud providers may charge for generation. See the [writer implementation](host/personalization/public_writer.py).
- `scripts/check_privacy.py` checks for patterns that may indicate personal data. See
  [CONTRIBUTING.md](CONTRIBUTING.md).

## Join in

[Ask a setup question](../../discussions) · [Report a bug](../../issues/new) · [Run the checks](CONTRIBUTING.md)

Use sample data in screenshots. Leave out personal conversations, server addresses and pairing codes.

## Where things are

| Folder | Contents |
|---|---|
| `Hermes/` | The app |
| `HermesTests/`, `HermesUITests/` | App tests |
| `personalization/`, `host/personalization/` | Feed and Ideas, run on your Mac |
| `contracts/personalization/v1/` | The wire format shared by app and host |
| `host-extension/` | Hermes plugins and the dashboard addition |
| `probes/`, `qa/` | Cross-checks and the activity replay rig |
| `scripts/` | Checks and build helpers |

## License

Coco's original code and documentation are [MIT licensed](LICENSE). The license excludes bundled media and third-party marks. See [third-party notices](THIRD_PARTY.md) and the [asset inventory](ASSET_PROVENANCE.md).

Coco is an independent project, not affiliated with Nous Research or Apple.