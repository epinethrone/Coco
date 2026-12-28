import SwiftUI
import UIKit

/// Holding a message, iMessage-style (SwiftUI has no tapback API): the
/// chat blurs and dims, the message is re-rendered at its exact frame
/// and lifts, a glass pill of reactions floats above it and a menu
/// below. ONE value drives every layer on one spring, so pill, message
/// and menu travel as a single rigid piece.
struct HoldOverlay: View {
    let message: ChatMessage
    let frame: CGRect
    let topInset: CGFloat
    let onDismiss: () -> Void
    let onReact: (String?) -> Void
    let onMore: () -> Void
    let onReply: () -> Void
    let onSelect: () -> Void
    let onSources: () -> Void

    /// 0: the copy sits exactly on the (hidden) original; 1: at rest.
    @State private var progress: CGFloat = 0
    @State private var closing = false

    private static let pillHeight: CGFloat = 52
    private static let menuWidth: CGFloat = 250
    private static let rowHeight: CGFloat = 49

    var body: some View {
        GeometryReader { geo in
            let p = progress
            let pillH = Self.pillHeight
            let menuH = CGFloat(4 + (message.sources.isEmpty ? 0 : 1)) * Self.rowHeight + 14
            // At rest the pill sits above the message and the menu below;
            // if the menu would hit the tab bar, the stack shifts up by
            // the overflow, as far as the top allows.
            let overflow = frame.maxY + 10 + menuH - (geo.size.height - 96)
            let shift = overflow > 0 ? min(overflow, max(frame.minY - 10 - pillH - topInset - 4, 0)) : 0
            let restPillTop = max(frame.minY - 10 - pillH - shift, topInset + 2)
            let restTop = max(frame.minY - shift, restPillTop + pillH + 10)
            // The copy's top glides from the original's top to its rest;
            // pill and menu stay glued to its edges the whole way.
            let travel = (restTop - frame.minY) * p
            let copyTop = frame.minY + travel
            let interactive = p > 0.9 && !closing

            ZStack {
                ZStack {
                    Rectangle().fill(.ultraThinMaterial).opacity(p)
                    Color.black.opacity(0.12 * p)
                }
                .allowsHitTesting(false)
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(perform: close)
                    .allowsHitTesting(interactive)

                AssistantCard(message: message)
                    .frame(width: frame.width)
                    .scaleEffect(1 + 0.03 * p)
                    .shadow(color: .black.opacity(0.18 * p), radius: 24, y: 8)
                    .position(x: frame.midX, y: copyTop + frame.height / 2)
                    .allowsHitTesting(false)

                reactionPill
                    .frame(width: geo.size.width - 48, height: pillH)
                    .glass(in: Capsule())
                    .shadow(color: .black.opacity(0.15 * p), radius: 16, y: 6)
                    .position(x: geo.size.width / 2, y: copyTop - 10 - pillH / 2)
                    .scaleEffect(0.55 + 0.45 * p, anchor: .bottom)
                    .opacity(p)
                    .allowsHitTesting(interactive)

                actionMenu
                    .frame(width: Self.menuWidth)
                    .glass(in: RoundedRectangle(cornerRadius: 28))
                    .shadow(color: .black.opacity(0.18 * p), radius: 20, y: 8)
                    .position(x: frame.minX + Self.menuWidth / 2, y: frame.maxY + 10 + travel + menuH / 2)
                    .scaleEffect(0.65 + 0.35 * p, anchor: .topLeading)
                    .opacity(p)
                    .allowsHitTesting(interactive)
            }
            .geometryGroup()
        }
        .onAppear {
            withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) { progress = 1 }
        }
    }

    private var reactionPill: some View {
        HStack(spacing: 0) {
            ForEach(Reaction.quick, id: \.emoji) { reaction in
                Button {
                    // Tapping the current reaction again removes it.
                    onReact(message.userReaction == reaction.emoji ? nil : reaction.emoji)
                    close()
                } label: {
                    Text(reaction.emoji)
                        .font(.system(size: 23))
                        .frame(maxWidth: .infinity, minHeight: 42)
                        .background {
                            if message.userReaction == reaction.emoji {
                                Circle().fill(Color.surface).frame(width: 38, height: 38)
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(reaction.name)
            }
            Button {
                onMore()
                onDismiss()
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 30, height: 30)
                    .glass(in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("More reactions")
            .padding(.leading, 3)
        }
        .padding(.horizontal, 7)
    }

    private var actionMenu: some View {
        VStack(spacing: 0) {
            menuButton("arrowshape.turn.up.left", "Reply", then: onReply)
            Divider().padding(.leading, 52)
            Button {
                UIPasteboard.general.string = message.text
                close()
            } label: { menuRow("doc.on.doc", "Copy") }
            Divider().padding(.leading, 52)
            menuButton("selection.pin.in.out", "Select", then: onSelect)
            Divider().padding(.leading, 52)
            ShareLink(item: message.text) { menuRow("square.and.arrow.up", "Share") }
            if !message.sources.isEmpty {
                Divider().padding(.leading, 52)
                menuButton("globe", "View sources", then: onSources)
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
    }

    /// A row that runs its action and removes the overlay at once.
    private func menuButton(_ icon: String, _ label: String, then action: @escaping () -> Void) -> some View {
        Button {
            action()
            onDismiss()
        } label: { menuRow(icon, label) }
    }

    private func menuRow(_ icon: String, _ label: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).frame(width: 24)
            Text(label)
            Spacer()
        }
        .font(.system(size: 17))
        .padding(.horizontal, 16)
        .frame(height: Self.rowHeight)
        .contentShape(Rectangle())
    }

    /// Springs back to the original, and removes the overlay only when
    /// the copy has landed (the animation's own completion, not a timer).
    private func close() {
        guard !closing else { return }
        closing = true
        withAnimation(.spring(response: 0.26, dampingFraction: 0.9), completionCriteria: .logicallyComplete) {
            progress = 0
        } completion: {
            onDismiss()
        }
    }
}

/// The pages the agent read for a message; tapping one opens it.
struct SourcesSheet: View {
    let sources: [Source]
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Sources")
                .font(.system(size: 28, weight: .bold))
                .padding(.horizontal, 20)
                .padding(.top, 24)
                .padding(.bottom, 8)
            List(sources) { source in
                Button {
                    if let url = URL(string: source.url) { openURL(url) }
                } label: {
                    HStack(spacing: 10) {
                        Favicon(host: source.host)
                            .frame(width: 40, height: 40)
                            .background(Color.surface, in: Circle())
                            .clipShape(Circle())
                        VStack(alignment: .leading, spacing: 2) {
                            Text(source.site)
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(.primary)
                            Text(source.title)
                                .font(.system(size: 15))
                                .foregroundStyle(.secondary)
                        }
                        .lineLimit(1)
                    }
                    .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)
        }
    }
}

/// The hold menu's "+" — every emoji, in named sections, with
/// a search that actually searches: each emoji carries its
/// name and keywords, and typing filters across all sections.
struct EmojiPickerSheet: View {
    var onPick: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private struct Entry {
        let emoji: String
        let name: String
        let keys: String
        init(_ emoji: String, _ name: String, _ keys: String = "") {
            self.emoji = emoji
            self.name = name
            self.keys = keys
        }
        func matches(_ words: [String]) -> Bool {
            let haystack = name + " " + keys
            return words.allSatisfy { haystack.contains($0) }
        }
    }

    private struct Section {
        let title: String
        let icon: String
        let entries: [Entry]
    }

    private static let sections: [Section] = [
        Section(title: "Smileys & Emotion", icon: "😀", entries: [
            Entry("😀", "grinning face", "happy smile"),
            Entry("😁", "beaming face", "happy grin teeth"),
            Entry("😂", "face with tears of joy", "laugh cry funny"),
            Entry("🤣", "rolling on the floor laughing", "rofl lol"),
            Entry("😅", "grinning face with sweat", "relief nervous"),
            Entry("😆", "grinning squinting face", "laugh xd"),
            Entry("😉", "winking face", "flirt"),
            Entry("😊", "smiling face with smiling eyes", "happy blush"),
            Entry("😍", "smiling face with heart eyes", "love adore"),
            Entry("🥰", "smiling face with hearts", "love affection"),
            Entry("😘", "face blowing a kiss", "kiss love"),
            Entry("😎", "smiling face with sunglasses", "cool"),
            Entry("🤔", "thinking face", "hmm wonder"),
            Entry("🤨", "face with raised eyebrow", "skeptical suspicious"),
            Entry("😐", "neutral face", "meh blank"),
            Entry("🙄", "face with rolling eyes", "annoyed sarcasm"),
            Entry("😏", "smirking face", "smug"),
            Entry("😒", "unamused face", "annoyed bored"),
            Entry("😴", "sleeping face", "zzz tired"),
            Entry("🥱", "yawning face", "tired bored"),
            Entry("🤯", "exploding head", "mind blown shock"),
            Entry("🥳", "partying face", "celebrate party hat birthday"),
            Entry("😢", "crying face", "sad tear"),
            Entry("😭", "loudly crying face", "sob tears sad"),
            Entry("🥺", "pleading face", "puppy eyes please"),
            Entry("😮", "face with open mouth", "surprised wow"),
            Entry("😱", "face screaming in fear", "shock scared scream"),
            Entry("😳", "flushed face", "embarrassed shy"),
            Entry("🫣", "face with peeking eye", "shy peek"),
            Entry("🤭", "face with hand over mouth", "oops giggle"),
            Entry("🤫", "shushing face", "quiet secret"),
            Entry("🤗", "smiling face with open hands", "hug"),
            Entry("🫡", "saluting face", "respect yes sir"),
            Entry("🫠", "melting face", "hot awkward"),
            Entry("🙃", "upside down face", "silly sarcasm"),
            Entry("😇", "smiling face with halo", "angel innocent"),
            Entry("🤠", "cowboy hat face", "western yeehaw"),
            Entry("🤑", "money mouth face", "rich dollar"),
            Entry("😈", "smiling face with horns", "devil evil"),
            Entry("😤", "face with steam from nose", "triumph huff proud"),
            Entry("😡", "enraged face", "angry mad red"),
            Entry("🤬", "face with symbols on mouth", "swearing cursing angry"),
            Entry("😖", "confounded face", "frustrated"),
            Entry("😫", "tired face", "exhausted"),
            Entry("😩", "weary face", "tired fed up"),
            Entry("😞", "disappointed face", "sad down"),
            Entry("😔", "pensive face", "sad thoughtful"),
            Entry("😬", "grimacing face", "awkward nervous teeth"),
            Entry("😌", "relieved face", "calm content"),
            Entry("🥹", "face holding back tears", "emotional touched"),
            Entry("🤢", "nauseated face", "sick green ill"),
            Entry("🤮", "face vomiting", "sick throw up"),
            Entry("😷", "face with medical mask", "sick doctor"),
            Entry("🤒", "face with thermometer", "sick fever ill"),
            Entry("🤕", "face with head bandage", "hurt injured"),
            Entry("🥴", "woozy face", "drunk dizzy"),
            Entry("🥵", "hot face", "heat sweating"),
            Entry("🥶", "cold face", "freezing winter"),
            Entry("😵", "face with crossed out eyes", "dizzy dead"),
            Entry("🤥", "lying face", "pinocchio liar nose"),
            Entry("😶", "face without mouth", "speechless silent"),
            Entry("💀", "skull", "dead skeleton"),
            Entry("🤡", "clown face", "circus"),
            Entry("👻", "ghost", "halloween boo"),
            Entry("💩", "pile of poo", "poop shit"),
            Entry("😺", "grinning cat", "cat happy"),
            Entry("😻", "smiling cat with heart eyes", "cat love"),
            Entry("😹", "cat with tears of joy", "cat laugh"),
            Entry("🙀", "weary cat", "cat scared surprised"),
        ]),
        Section(title: "Hands & Gestures", icon: "👍", entries: [
            Entry("👍", "thumbs up", "like yes ok good approve"),
            Entry("👎", "thumbs down", "no dislike bad"),
            Entry("👌", "ok hand", "perfect okay"),
            Entry("🤌", "pinched fingers", "italian chef what do you want"),
            Entry("🤏", "pinching hand", "small little bit"),
            Entry("✌️", "victory hand", "peace two"),
            Entry("🤞", "crossed fingers", "luck hope wish"),
            Entry("🫰", "hand with index finger and thumb crossed", "money love snap"),
            Entry("🤟", "love you gesture", "ily rock"),
            Entry("🤘", "sign of the horns", "rock metal"),
            Entry("🤙", "call me hand", "shaka hang loose phone"),
            Entry("👏", "clapping hands", "applause bravo well done"),
            Entry("🙌", "raising hands", "celebrate hooray praise"),
            Entry("👐", "open hands", "hug jazz"),
            Entry("🤲", "palms up together", "prayer offering"),
            Entry("🤝", "handshake", "deal agreement"),
            Entry("🙏", "folded hands", "please pray thanks hope"),
            Entry("💪", "flexed biceps", "strong muscle gym power"),
            Entry("👊", "oncoming fist", "fist bump punch"),
            Entry("✊", "raised fist", "power protest"),
            Entry("👋", "waving hand", "hello hi bye"),
            Entry("🤚", "raised back of hand", "stop hi"),
            Entry("🖐️", "hand with fingers splayed", "five stop"),
            Entry("✋", "raised hand", "stop high five"),
            Entry("🫶", "heart hands", "love"),
            Entry("🫵", "index pointing at the viewer", "you"),
            Entry("👉", "backhand index pointing right", "there right"),
            Entry("👈", "backhand index pointing left", "there left"),
            Entry("👆", "backhand index pointing up", "up above"),
            Entry("👇", "backhand index pointing down", "down below"),
            Entry("✍️", "writing hand", "write note"),
            Entry("🤳", "selfie", "phone photo"),
        ]),
        Section(title: "People & Body", icon: "🧑", entries: [
            Entry("🧑", "person", "human adult"),
            Entry("👶", "baby", "infant child"),
            Entry("🧓", "older person", "elderly grandparent"),
            Entry("👮", "police officer", "cop law"),
            Entry("🕵️", "detective", "spy investigate"),
            Entry("👷", "construction worker", "builder hard hat"),
            Entry("🫅", "person with crown", "royal king queen"),
            Entry("🦸", "superhero", "hero cape"),
            Entry("🧙", "mage", "wizard magic"),
            Entry("👀", "eyes", "look see watch"),
            Entry("🧠", "brain", "think smart mind"),
            Entry("🫀", "anatomical heart", "organ heartbeat"),
            Entry("🦷", "tooth", "dental dentist"),
            Entry("👂", "ear", "listen hear"),
            Entry("👃", "nose", "smell"),
            Entry("👅", "tongue", "taste lick"),
            Entry("💋", "kiss mark", "lips lipstick"),
        ]),
        Section(title: "Animals & Nature", icon: "🐶", entries: [
            Entry("🐶", "dog face", "puppy pet"),
            Entry("🐱", "cat face", "kitten pet"),
            Entry("🐭", "mouse face", "rodent"),
            Entry("🐹", "hamster", "pet"),
            Entry("🐰", "rabbit face", "bunny easter"),
            Entry("🦊", "fox", "clever"),
            Entry("🐻", "bear", "teddy"),
            Entry("🐼", "panda", "china"),
            Entry("🐨", "koala", "australia"),
            Entry("🐯", "tiger face", "wild"),
            Entry("🦁", "lion", "king wild"),
            Entry("🐷", "pig face", "oink farm"),
            Entry("🐸", "frog", "green pond"),
            Entry("🐵", "monkey face", "ape"),
            Entry("🙈", "see no evil monkey", "hide eyes"),
            Entry("🙉", "hear no evil monkey", "hide ears"),
            Entry("🙊", "speak no evil monkey", "hide mouth oops"),
            Entry("🐔", "chicken", "hen farm egg"),
            Entry("🐧", "penguin", "bird cold"),
            Entry("🐦", "bird", "tweet fly"),
            Entry("🦄", "unicorn", "magic rainbow"),
            Entry("🐝", "honeybee", "bee sting buzz"),
            Entry("🦋", "butterfly", "insect pretty"),
            Entry("🐢", "turtle", "slow shell"),
            Entry("🐙", "octopus", "sea tentacles"),
            Entry("🌸", "cherry blossom", "flower spring pink"),
            Entry("🌹", "rose", "flower love red"),
            Entry("🌻", "sunflower", "flower summer"),
            Entry("🍀", "four leaf clover", "luck irish lucky"),
            Entry("🌙", "crescent moon", "night sleep"),
            Entry("☀️", "sun", "sunny day hot"),
            Entry("❄️", "snowflake", "winter cold snow"),
            Entry("🌈", "rainbow", "colour weather pride"),
        ]),
        Section(title: "Food & Drink", icon: "🍔", entries: [
            Entry("🍏", "green apple", "fruit"),
            Entry("🍎", "red apple", "fruit teacher"),
            Entry("🍐", "pear", "fruit"),
            Entry("🍊", "tangerine", "orange fruit"),
            Entry("🍋", "lemon", "sour fruit"),
            Entry("🍌", "banana", "fruit monkey"),
            Entry("🍉", "watermelon", "fruit summer"),
            Entry("🍇", "grapes", "fruit wine"),
            Entry("🍓", "strawberry", "fruit berry"),
            Entry("🫐", "blueberries", "fruit berry"),
            Entry("🍒", "cherries", "fruit"),
            Entry("🍑", "peach", "fruit"),
            Entry("🍍", "pineapple", "fruit tropical"),
            Entry("🥥", "coconut", "fruit tropical"),
            Entry("🥝", "kiwi fruit", "fruit green"),
            Entry("🍅", "tomato", "vegetable red"),
            Entry("🥑", "avocado", "fruit toast"),
            Entry("🌽", "ear of corn", "vegetable maize"),
            Entry("🥕", "carrot", "vegetable orange"),
            Entry("🧀", "cheese wedge", "dairy"),
            Entry("🍔", "hamburger", "burger fast food"),
            Entry("🍟", "french fries", "fast food chips"),
            Entry("🍕", "pizza", "italian cheese"),
            Entry("🌮", "taco", "mexican food"),
            Entry("🍩", "doughnut", "donut sweet"),
            Entry("🍪", "cookie", "biscuit sweet"),
            Entry("🎂", "birthday cake", "celebrate party"),
            Entry("🍰", "shortcake", "cake slice dessert"),
            Entry("🍦", "soft ice cream", "dessert summer"),
            Entry("🍫", "chocolate bar", "sweet cocoa"),
            Entry("🍿", "popcorn", "movie snack cinema"),
            Entry("☕", "hot beverage", "coffee tea cup morning"),
            Entry("🍺", "beer mug", "drink alcohol"),
            Entry("🍷", "wine glass", "drink alcohol red"),
            Entry("🥂", "clinking glasses", "cheers toast celebrate"),
            Entry("🍾", "bottle with popping cork", "champagne celebrate new year"),
            Entry("🧋", "bubble tea", "boba drink"),
        ]),
        Section(title: "Activities & Travel", icon: "⚽", entries: [
            Entry("⚽", "soccer ball", "football sport"),
            Entry("🏀", "basketball", "sport hoop"),
            Entry("🏈", "american football", "sport nfl"),
            Entry("⚾", "baseball", "sport"),
            Entry("🎾", "tennis", "sport ball"),
            Entry("🎱", "pool 8 ball", "billiards game luck"),
            Entry("🎲", "game die", "dice random chance board"),
            Entry("🎯", "bullseye", "target dart direct hit"),
            Entry("🎮", "video game", "controller gaming play"),
            Entry("🎸", "guitar", "music rock instrument"),
            Entry("🎧", "headphone", "music listen audio"),
            Entry("🎤", "microphone", "sing karaoke music"),
            Entry("🎬", "clapper board", "movie film action"),
            Entry("✈️", "airplane", "travel flight holiday plane"),
            Entry("🚗", "automobile", "car drive"),
            Entry("🚲", "bicycle", "bike cycling"),
            Entry("🚀", "rocket", "launch space ship fast"),
            Entry("🏠", "house", "home building"),
            Entry("📱", "mobile phone", "iphone smartphone"),
            Entry("💻", "laptop", "computer macbook work"),
            Entry("⌚", "watch", "time clock wrist"),
            Entry("📷", "camera", "photo picture"),
            Entry("🔑", "key", "lock password access"),
            Entry("💡", "light bulb", "idea bright think"),
            Entry("💰", "money bag", "rich dollar cash"),
            Entry("💎", "gem stone", "diamond jewel precious"),
            Entry("🎁", "wrapped gift", "present birthday surprise"),
            Entry("🎈", "balloon", "party birthday"),
            Entry("🎉", "party popper", "celebrate confetti tada"),
            Entry("🔥", "fire", "hot flame lit popular"),
            Entry("💯", "hundred points", "100 perfect score full"),
            Entry("✨", "sparkles", "magic shiny new stars"),
            Entry("🌟", "glowing star", "shine favourite"),
        ]),
        Section(title: "Hearts & Symbols", icon: "❤️", entries: [
            Entry("❤️", "red heart", "love"),
            Entry("🧡", "orange heart", "love"),
            Entry("💛", "yellow heart", "love friendship"),
            Entry("💚", "green heart", "love nature"),
            Entry("💙", "blue heart", "love trust"),
            Entry("💜", "purple heart", "love"),
            Entry("🖤", "black heart", "love dark"),
            Entry("🤍", "white heart", "love pure"),
            Entry("🤎", "brown heart", "love"),
            Entry("💔", "broken heart", "sad heartbreak love"),
            Entry("💕", "two hearts", "love affection"),
            Entry("💞", "revolving hearts", "love"),
            Entry("💓", "beating heart", "love pulse"),
            Entry("💗", "growing heart", "love"),
            Entry("💖", "sparkling heart", "love"),
            Entry("💘", "heart with arrow", "cupid love valentine"),
            Entry("💝", "heart with ribbon", "gift love valentine"),
            Entry("⭐", "star", "favourite rating"),
            Entry("✅", "check mark button", "done yes tick correct"),
            Entry("❌", "cross mark", "no wrong delete x"),
            Entry("💤", "zzz", "sleep tired snore"),
            Entry("💢", "anger symbol", "mad annoyed"),
            Entry("💥", "collision", "boom bang explosion"),
            Entry("💦", "sweating droplets", "water splash"),
            Entry("💨", "dashing away", "wind fast gone smoke"),
            Entry("🔔", "bell", "notification ring alert"),
            Entry("🔕", "bell with slash", "mute silent notifications off"),
            Entry("🎵", "musical note", "music song"),
            Entry("🎶", "musical notes", "music song melody"),
            Entry("♻️", "recycling symbol", "recycle green environment"),
            Entry("🚫", "prohibited", "no forbidden banned"),
            Entry("⚠️", "warning", "alert caution"),
            Entry("🔞", "no one under eighteen", "adults only nsfw"),
            Entry("☮️", "peace symbol", "peace hippie"),
            Entry("☯️", "yin yang", "balance tao"),
            Entry("✝️", "latin cross", "christian religion church"),
            Entry("☪️", "star and crescent", "islam religion"),
            Entry("🕉️", "om", "hindu religion yoga"),
            Entry("✡️", "star of david", "jewish religion"),
        ]),
    ]

    private var words: [String] {
        query.lowercased().split(separator: " ").map(String.init)
    }

    private var results: [Entry] {
        Self.sections.flatMap(\.entries).filter { $0.matches(words) }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { reader in
                ScrollView {
                    if query.isEmpty {
                        // The quick row: one tap rides to a section.
                        HStack {
                            ForEach(Self.sections, id: \.title) { section in
                                Button {
                                    withAnimation { reader.scrollTo(section.title, anchor: .top) }
                                } label: {
                                    Text(section.icon).font(.system(size: 28))
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                        ForEach(Self.sections, id: \.title) { section in
                            sectionView(section)
                                .id(section.title)
                        }
                    } else if results.isEmpty {
                        Text("No emoji found")
                            .foregroundStyle(.secondary)
                            .padding(.top, 40)
                            .frame(maxWidth: .infinity)
                    } else {
                        grid(results)
                    }
                }
            }
            .navigationTitle("Reactions")
            .navigationBarTitleDisplayMode(.large)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search emoji")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
    }

    private func sectionView(_ section: Section) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(section.title)
                .font(.system(size: 19))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 20)
                .padding(.top, 18)
            grid(section.entries)
        }
    }

    private func grid(_ entries: [Entry]) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 7), spacing: 12) {
            ForEach(entries, id: \.emoji) { entry in
                Button {
                    onPick(entry.emoji)
                    dismiss()
                } label: {
                    Text(entry.emoji).font(.system(size: 32))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(entry.name)
            }
        }
        .padding(.horizontal, 16)
    }
}

/// Select: the message's text, selectable, for partial copying.
struct SelectTextSheet: View {
    let text: String
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ScrollView {
                Text(text)
                    .textSelection(.enabled)
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle("Select text")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

