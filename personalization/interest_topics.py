"""General public subjects an interest can be, for any owner (data only).

The on-device model may only choose from these, so a stray word in a private
record can never become an interest. Health conditions, mental health and
religion are deliberately absent: they are never inferred from records.
"""

# subject -> whole phrases that identify it in a public headline or excerpt.
TOPICS = {
    "music making": ("music production", "synthesizer", "synth", "logic pro", "ableton", "midi",
                     "drum machine", "audio plugin", "guitar", "songwriting", "dj controller"),
    "live music and bands": ("concert", "tour dates", "new album", "music festival", "live show"),
    "film and tv": ("film", "movie", "tv series", "box office", "documentary"),
    "video games": ("video game", "playstation", "xbox", "nintendo", "steam deck", "game studio"),
    "books and reading": ("novel", "bookshop", "literary prize", "publisher"),
    "creative writing": ("creative writing", "writing fiction", "novelist", "self-publishing"),
    "visual art and design": ("graphic design", "typography", "illustration", "exhibition", "painting"),
    "photography": ("photography", "photographer", "camera lens", "mirrorless camera"),
    "crafts and diy": ("woodworking", "3d printing", "soldering", "sewing", "knitting", "maker project"),
    "interior and home": ("interior design", "furniture", "home renovation", "home decor"),
    "smart home": ("smart home", "home assistant", "home automation", "homekit", "zigbee"),
    "consumer electronics": ("iphone", "macbook", "headphones", "smartphone", "laptop", "smartwatch"),
    "software development": ("software development", "software developer", "swiftui", "swift package", "python", "open source",
                             "programming", "xcode", "github"),
    "artificial intelligence": ("artificial intelligence", "ai model", "machine learning", "chatbot",
                                "openai", "anthropic"),
    "science and space": ("space", "astronomy", "nasa", "physics", "researchers", "telescope"),
    "history": ("archaeology", "archaeologists", "historian", "ancient", "medieval"),
    "languages": ("linguistics", "endangered language", "language learning", "translation"),
    "open knowledge": ("wikipedia", "wikimedia", "digital archive", "open access"),
    "human rights": ("human rights", "lgbtq", "refugees", "press freedom", "civil rights"),
    "politics": ("parliament", "election", "government", "minister"),
    "business and startups": ("startup", "entrepreneur", "venture capital", "small business"),
    "football": ("football", "soccer", "champions league", "goalkeeper"),
    "cycling": ("cycling", "bicycle", "e-bike", "tour de france"),
    "running and fitness": ("marathon", "running", "strength training", "workout"),
    "other sports": ("tennis", "basketball", "formula 1", "swimming", "climbing"),
    "outdoors and wildlife": ("hiking", "birdwatching", "wildlife", "national park", "camping"),
    "travel": ("travel", "city break", "night train", "airline"),
    "cooking and food": ("recipe", "cooking", "chef", "restaurant", "baking"),
    "coffee and drinks": ("coffee", "espresso", "tea", "wine", "craft beer"),
    "gardening and plants": ("gardening", "garden", "houseplant", "allotment"),
    "pets": ("cats", "dogs", "kitten", "puppy", "veterinary"),
    "parenting": ("parenting", "children", "toddler", "family activities"),
    "fashion": ("fashion", "clothing brand", "sneakers", "streetwear"),
    "cars": ("electric car", "motorsport", "classic car", "car maker"),
    "dance and theatre": ("theatre", "ballet", "choreographer", "musical"),
}
