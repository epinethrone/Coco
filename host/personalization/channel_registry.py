"""Reviewed publisher channel registry (data only).

Split from publisher_feeds so generation's interest basis can use
the same registry without a circular import: a channel selected
for an owner is itself interest evidence, and composition/lease
reservation must assess articles against that same basis instead
of re-deriving interests that never name the channel topic.
"""

# Fixed, reviewed endpoints. Never follow a URL supplied by an item or a model.
CHANNELS = {
    'Swift development': ('https://www.swift.org/atom.xml', 'Swift.org', 'technology'),
    'Apple development': ('https://developer.apple.com/news/rss/', 'Apple Developer', 'technology'),
    'Music production': ('https://www.musicradar.com/feeds.xml', 'MusicRadar', 'music'),
    'Home automation': ('https://www.home-assistant.io/atom.xml', 'Home Assistant', 'home'),
    # Selection is signal-driven: a channel is fetched only when an owner's
    # signals match its tags, never by default. Every endpoint returns dated
    # items, article links on its own host and summaries entries() can parse.
    'Music technology': ('https://cdm.link/feed/', 'CDM', 'music'),
    'Synthesizers': ('https://www.synthtopia.com/feed/', 'Synthtopia', 'music'),
    'iOS development': ('https://www.avanderlee.com/feed/', 'SwiftLee', 'technology'),
    'Apple news': ('https://9to5mac.com/feed/', '9to5Mac', 'technology'),
    'Utrecht local': ('https://www.rtvutrecht.nl/rss/nieuws', 'RTV Utrecht', 'local'),
    'Utrecht city': ('https://www.ad.nl/utrecht/rss.xml', 'AD Utrecht', 'local'),
    'Amsterdam city': ('https://www.ad.nl/amsterdam/rss.xml', 'AD Amsterdam', 'local'),
    'Rotterdam local': ('https://www.rijnmond.nl/rss/nieuws', 'Rijnmond', 'local'),
    'The Hague local': ('https://www.omroepwest.nl/rss/nieuws', 'Omroep West', 'local'),
    'Groningen local': ('https://www.rtvnoord.nl/rss/nieuws', 'RTV Noord', 'local'),
    'Drenthe local': ('https://www.rtvdrenthe.nl/rss/nieuws', 'RTV Drenthe', 'local'),
    'Overijssel local': ('https://www.oost.nl/rss/nieuws', 'Oost', 'local'),
    'Gelderland local': ('https://www.gld.nl/rss/nieuws', 'Omroep Gelderland', 'local'),
    'Brabant local': ('https://www.omroepbrabant.nl/rss', 'Omroep Brabant', 'local'),
    'Zeeland local': ('https://www.omroepzeeland.nl/rss/nieuws', 'Omroep Zeeland', 'local'),
    'Netherlands news': ('https://www.nu.nl/rss/Algemeen', 'NU.nl', 'news'),
    'Health insurance': ('https://www.zorgwijzer.nl/nieuws/feed', 'Zorgwijzer', 'health'),
    'Dutch technology': ('https://tweakers.net/feeds/nieuws.xml', 'Tweakers', 'technology'),
    'Public transport': ('https://nieuws.ns.nl/feed/', 'NS', 'transport'),
    # One or two outlets per general subject, for any owner.
    'Live music': ('https://consequence.net/feed/', 'Consequence', 'music'),
    'Film and television': ('https://www.indiewire.com/feed/', 'IndieWire', 'general'),
    'Games': ('https://www.eurogamer.net/feed', 'Eurogamer', 'technology'),
    'Books': ('https://lithub.com/feed/', 'Literary Hub', 'books'),
    'Writing craft': ('https://www.writersdigest.com/feed', "Writer's Digest", 'books'),
    'Art and design': ('https://www.thisiscolossal.com/feed/', 'Colossal', 'general'),
    'Photography': ('https://petapixel.com/feed/', 'PetaPixel', 'general'),
    'Making': ('https://makezine.com/feed/', 'Make', 'general'),
    'Electronics projects': ('https://hackaday.com/blog/feed/', 'Hackaday', 'technology'),
    'Interiors': ('https://www.dezeen.com/interiors/feed/', 'Dezeen', 'home'),
    'AI news': ('https://techcrunch.com/category/artificial-intelligence/feed/', 'TechCrunch AI', 'technology'),
    'Startups': ('https://techcrunch.com/category/startups/feed/', 'TechCrunch Startups', 'briefcase'),
    'Space': ('https://www.space.com/feeds.xml', 'Space.com', 'general'),
    'Archaeology': ('https://www.theguardian.com/science/archaeology/rss', 'The Guardian Archaeology', 'education'),
    'Languages': ('https://globalvoices.org/feed/', 'Global Voices', 'globe'),
    'Wikimedia': ('https://diff.wikimedia.org/feed/', 'Wikimedia Diff', 'globe'),
    'Human rights news': ('https://www.hrw.org/rss/news', 'Human Rights Watch', 'globe'),
    'Human rights campaigns': ('https://www.amnesty.org/en/feed/', 'Amnesty International', 'globe'),
    'Football': ('https://www.theguardian.com/football/rss', 'The Guardian Football', 'sport'),
    'Cycling': ('https://www.cyclingnews.com/feeds.xml', 'Cyclingnews', 'sport'),
    'Running': ('https://www.theguardian.com/lifeandstyle/running/rss', 'The Guardian Running', 'sport'),
    'Wildlife': ('https://news.mongabay.com/feed/', 'Mongabay', 'nature'),
    'Travel': ('https://www.theguardian.com/uk/travel/rss', 'The Guardian Travel', 'travel'),
    'Food': ('https://www.theguardian.com/food/rss', 'The Guardian Food', 'food'),
    'Coffee': ('https://sprudge.com/feed', 'Sprudge', 'food'),
    'Gardening': ('https://www.theguardian.com/lifeandstyle/gardens/rss', 'The Guardian Gardens', 'nature'),
    'Pets': ('https://www.theguardian.com/lifeandstyle/pets/rss', 'The Guardian Pets', 'nature'),
    'Parenting': ('https://www.theguardian.com/lifeandstyle/parents-and-parenting/rss', 'The Guardian Parenting', 'general'),
    'Fashion': ('https://www.theguardian.com/fashion/rss', 'The Guardian Fashion', 'shopping'),
    'Electric cars': ('https://electrek.co/feed/', 'Electrek', 'technology'),
    'Theatre': ('https://www.theguardian.com/stage/rss', 'The Guardian Stage', 'general'),
}

# Generic topic/entity tags per registry entry (data, not personality):
# signal-driven selection matches these against the owner's extracted
# signals. Adding a source is adding a reviewed registry row; it stays
# unselected for every owner whose signals do not match.
CHANNEL_TAGS = {
    'Swift development': ('swift', 'swift development', 'ios development',
                          'swiftui', 'xcode', 'swift package', 'ios app'),
    'Apple development': ('apple', 'ios', 'macos', 'app store',
                          'apple development', 'xcode', 'iphone', 'ipad',
                          'testflight', 'wwdc'),
    'Music production': ('music production', 'daw', 'studio plugin',
                         'synth', 'mixing', 'mastering', 'audio production',
                         'music', 'logic pro', 'ableton', 'midi',
                         'songwriting', 'music studio', 'audio plugin'),
    'Home automation': ('home assistant', 'home automation', 'zigbee',
                        'smart home', 'esphome', 'homekit', 'zwave',
                        'matter', 'thread border router'),
    'Music technology': ('music technology', 'electronic music',
                         'synthesizer', 'modular synth', 'drum machine',
                         'ableton live', 'music software', 'dsp'),
    'Synthesizers': ('synthesizer', 'synth', 'eurorack', 'modular',
                     'drum machine', 'electronic music'),
    'iOS development': ('swiftui', 'swift concurrency',
                        'ios development', 'xcode', 'swift package'),
    'Apple news': ('iphone', 'macos', 'apple watch', 'airpods',
                   'macbook', 'ipad', 'apple'),
    'Utrecht local': ('utrecht',),
    'Utrecht city': ('utrecht',),
    'Amsterdam city': ('amsterdam',),
    'Rotterdam local': ('rotterdam', 'dordrecht', 'schiedam'),
    'The Hague local': ('den haag', 'the hague', 'leiden', 'delft'),
    'Groningen local': ('groningen',),
    'Drenthe local': ('drenthe', 'assen', 'emmen'),
    'Overijssel local': ('overijssel', 'enschede', 'zwolle', 'deventer'),
    'Gelderland local': ('gelderland', 'arnhem', 'nijmegen', 'apeldoorn'),
    'Brabant local': ('noord-brabant', 'eindhoven', 'tilburg', 'breda', 'den bosch'),
    'Zeeland local': ('zeeland', 'middelburg', 'vlissingen'),
    'Netherlands news': ('nederland', 'nederlands nieuws',
                         'dutch news', 'netherlands'),
    'Health insurance': ('zorgverzekering', 'zorgverzekeraar',
                         'tandartsverzekering', 'health insurance',
                         'aanvullende verzekering', 'basisverzekering'),
    'Dutch technology': ('technologie', 'gadgets', 'smartphone',
                         'laptop', 'tweakers'),
    'Public transport': ('trein', 'openbaar vervoer', 'dienstregeling',
                         'public transport', 'station'),
}

# Channels about one country's own services. Their tags are ordinary words
# anyone may use ("health insurance", "station"), so they are only offered to
# a host in that country, or to someone who subscribed to them.
CHANNEL_REGION = {
    'Health insurance': 'NL',
    'Dutch technology': 'NL',
    'Public transport': 'NL',
}

# Outlets that only cover one subject: everything they publish is about it,
# though a headline rarely says so ("wildlife" is not in a story about otters).
CHANNEL_SUBJECT = {
    'Home automation': 'smart home',
    'Live music': 'live music and bands',
    'Film and television': 'film and tv',
    'Games': 'video games',
    'Books': 'books and reading',
    'Writing craft': 'creative writing',
    'Art and design': 'visual art and design',
    'Photography': 'photography',
    'Making': 'crafts and diy',
    'Electronics projects': 'crafts and diy',
    'Interiors': 'interior and home',
    'AI news': 'artificial intelligence',
    'Startups': 'business and startups',
    'Space': 'science and space',
    'Archaeology': 'history',
    'Wikimedia': 'open knowledge',
    'Human rights news': 'human rights',
    'Human rights campaigns': 'human rights',
    'Football': 'football',
    'Cycling': 'cycling',
    'Running': 'running and fitness',
    'Wildlife': 'outdoors and wildlife',
    'Travel': 'travel',
    'Food': 'cooking and food',
    'Coffee': 'coffee and drinks',
    'Gardening': 'gardening and plants',
    'Pets': 'pets',
    'Parenting': 'parenting',
    'Fashion': 'fashion',
    'Electric cars': 'cars',
    'Theatre': 'dance and theatre',
}
CHANNEL_TAGS.update({channel: (subject,) for channel, subject in CHANNEL_SUBJECT.items()
                     if channel not in CHANNEL_TAGS})
CHANNEL_TAGS['Languages'] = ('languages',)
