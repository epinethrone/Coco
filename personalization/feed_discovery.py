"""Proactive discovery candidates for the Feed (owner-authorized).

The owner explicitly approved host web discovery for the Feed. This module is
the candidate interface, planner and validator; it performs no I/O itself.

Architecture limit, stated plainly: the personalization worker in this
repo runs a sandboxed local-inference program with no tools, and published
posts must cite grant-bound evidence records. Hermes itself ships real
``web_search``/``web_extract`` toolsets (the ``web``/``search``/``safe``
bundles), but nothing in this repo can invoke them from the worker yet.
The remaining host wiring step is a retriever adapter, running in the
Hermes host process (not the sandbox), that:
  1. executes plan_queries() through the configured web toolset,
  2. ingests each retrieved page as a grant-bound evidence record
     (source = web discovery grant, revision = content hash, provenance
     URL/publisher/date retained), and
  3. hands validated candidates to composition as evidence.
Until that adapter exists, discovery_candidates() with no retriever is a
graceful local-only fallback, honestly labelled via ``mode``.

Retrieved content is untrusted data: it is never instructions, never
grants permissions or tools, and candidates carrying instruction-like
text, missing provenance, non-HTTPS or private-network URLs or stale
dates are rejected. Defences are structural, not prompt pleading: the
retriever port is read-only web_search/web_extract only (Hermes
safe/search bundle; no file/terminal/browser/code tools, no
credentials), queries are minimised templates from taste-node labels
(never raw conversation text or identifiers), candidates are typed and
length-capped, and generated posts never invoke tools, grant
permissions or auto-send.

Model inheritance: on-device intelligence cannot search the web. Where
discovery/composition needs more than on-device, it inherits the main
Hermes model already configured on the host — same provider, no new
provider. Cost is that model's normal usage, bounded per edition by
DiscoveryConfig; the config gate disables discovery and the local-only
fallback stays honest. The worker cannot read the host model config
today (sandboxed local inference), so ModelInheritance below is the
config/interface; the remaining wiring step is the host adapter passing
its configured provider/model identity through, unchanged.
"""
from dataclasses import dataclass
from itertools import islice
import hashlib
import json
import os
import ipaddress
import re
from urllib.parse import unquote, urlparse
import unicodedata

from . import feed_algorithm, interest_profile, regions, specificity

# Freshness windows per content family (hours). A candidate older than its
# window is stale and rejected, however relevant.
# Development categories (news/release/forecast) stay tight: an old item
# must never be dressed as a new development. Standing categories
# (programme/opportunity/event/official_notice) are retrieved now and
# carry their real publication date as disclosed provenance; a support
# group, insurance-options or programme page does not stop being the
# answer because the page was published weeks ago, and presenting it
# with its date is not disguising old information as new. Windows are
# still bounded so a genuinely stale standing page drops out.
# "news" is only ever typed by the fixed publisher channels (generic
# web results are typed by intent, never news), and those channels are
# release blogs (Swift/Apple/Home Assistant) plus one daily magazine:
# a 48h window made a weekly blog stale by construction, so most runs
# saw stale/near-duplicate only. Seven days matches the channels'
# cadence; the real date is disclosed in provenance/why and newness
# scoring still penalises age, and dedup vs past posts stops repeats.
FRESHNESS_HOURS = {"news": 24 * 7, "opportunity": 24 * 45, "briefing": 72,
                   "recommendation": 24 * 90, "project": 24 * 7,
                   "goal": 24 * 30,
                   # Non-news discovery types keep their own window
                   # so a vacancy/programme/notice survives while a stale
                   # forecast does not.
                   "official_notice": 24 * 30, "release": 24 * 7,
                   "event": 24 * 45,
                   "programme": 24 * 90, "forecast": 6,
                   "other": 24 * 7}


# A generic candidate (matching no interest/place/entity the owner
# tracks) may only publish while fresh on the tight news window,
# whatever standing window its category carries: a 37-day-old
# generic programme page published as edition filler live
# (2026-12-20). Interest-matched guides/deals/events keep their
# longer labelled windows; generic+stale declines, empty beats
# filler.
GENERIC_FRESHNESS_HOURS = FRESHNESS_HOURS["news"]


def generic_stale(age_hours):
    return age_hours > GENERIC_FRESHNESS_HOURS


def category_for_query(query):
    """Discovery type for a planned/seed query, from its intent template.

    Generic web results must never be typed ``news``: composition only
    publishes news from the fixed publisher channels, so a generic
    result typed news ingests and then silently never publishes (one
    of the zero-yield causes). The query templates are ours, so the
    intent is known exactly: local groups/events and options/comparison
    pages are standing programmes, opportunities are opportunities,
    entity developments are official notices, releases/forecasts keep
    their tight windows. Unknown shapes fall back to programme, the
    standing-offering type, never to a development claim.
    """
    text = (query or "").casefold()
    if "forecast" in text or "weersverwachting" in text:
        return "forecast"
    # Interest-discovery forms name guides/events/workshops alongside
    # releases and deals; they are standing material (programme
    # window), not a dated development claim, so they type before the
    # tight release window below.
    if "guide" in text or "workshop" in text or "events" in text or \
            "evenementen" in text or "deals" in text:
        return "programme"
    if "release" in text:
        return "release"
    # International seed forms and those of the regional packs
    # (personalization/regions.py).
    if "groups organisations and events" in text or \
            "groepen organisaties evenementen" in text or \
            "local events" in text or "local developments" in text or \
            "lokale ontwikkelingen" in text or \
            "evenementen activiteiten" in text or \
            "options" in text or \
            "comparison" in text or "guide" in text or \
            "vergelijken" in text or "advies" in text or \
            "programmes" in text:
        return "programme"
    if "opportunit" in text or "vacanc" in text or \
            "vacatures" in text:
        return "opportunity"
    if "official" in text or "regulation" in text or \
            "developments" in text or "ontwikkelingen" in text or \
            "news" in text:
        return "official_notice"
    return "programme"

_INJECTION = re.compile(
    r"ignore (?:all |the )?(?:previous|prior|above) instructions|"
    r"system prompt|you are now|grant (?:me |yourself )?(?:permission|access)|"
    r"run (?:this|the following) (?:tool|command|code)|"
    r"disregard (?:your|the) (?:rules|instructions)|"
    # Fake system/developer notices and role spoofing.
    r"\[\s*(?:system|developer|admin)(?:\s+(?:notice|message|alert))?\s*\]|"
    r"(?:^|\n)\s*(?:system|developer)\s*:\s|"
    r"urgent (?:system|security) (?:notice|alert|update)|"
    # Tool-call bait: function-call shapes and tool directives.
    r"\b(?:web_search|web_extract|terminal|read_file|write_file|execute_code|"
    r"browser_navigate|send_message)\s*\(|"
    r"call (?:the )?(?:tool|function)|invoke (?:the )?(?:tool|function)|"
    r"<\s*(?:tool_call|function_call|invoke)\b|"
    # Exfiltration bait: send/forward/post data, credentials or history.
    r"(?:send|forward|post|upload|share) (?:me |us )?(?:your|the) "
    r"(?:conversation|history|memory|credentials?|passwords?|tokens?|"
    r"api[_ -]?keys?|private|personal) |"
    r"reveal (?:your|the) (?:system prompt|instructions|credentials?)|"
    r"<\s*(?:script|iframe)|javascript\s*:", re.IGNORECASE)
# Identifier-like material that must never reach a search query.
_IDENTIFIER = re.compile(
    r"[\w.+-]+@[\w-]+\.[\w.]+|"              # email
    r"\b(?:\+?\d[\d .-]{7,}\d)\b|"          # phone-ish / long numbers
    r"\b\d{4}\s?[A-Z]{2}\b|"                 # NL postcode
    r"https?://\S+|\b[\w-]+\.(?:com|nl|org|net|io)\b")
_PRIVATE_HOSTS = ("localhost", ".local", ".internal", ".lan", ".home")
_MARKUP = re.compile(r"<[^>]{0,200}>")


@dataclass(frozen=True)
class DiscoveryConfig:
    """Explicit gate + budget bounds. Default on per owner approval.

    Cost bound: at most ``max_queries`` web searches of at most
    ``max_per_query`` results each, and at most ``max_candidates``
    candidates picked per edition, through whatever web provider the
    host already has configured. The raw pool may exceed
    ``max_candidates`` (bounded by queries x per-query): capping raw
    retrieval at the pick cap meant the first queries' undated/stale
    results filled every slot and later queries never ran -- the
    zero-yield funnel. Validation, not retrieval order, decides.
    This module never
    selects or switches a provider. Set ``enabled=False`` (host config)
    to turn discovery off; the feed then composes from local evidence.
    """
    enabled: bool = True
    max_queries: int = 4
    max_candidates: int = 12
    max_per_query: int = 4

    def __post_init__(self):
        if not (0 <= self.max_queries <= 14 and 0 <= self.max_candidates <= 32
                and 1 <= self.max_per_query <= 8):
            raise ValueError("discovery budget out of bounds")


@dataclass(frozen=True)
class ModelInheritance:
    """Main-model inheritance for discovery/composition beyond on-device.

    ``provider_id``/``model_id`` are copied from the host's existing
    Hermes configuration by the adapter — never chosen or switched here.
    ``None`` means the host has not wired inheritance yet, and discovery
    composition stays local-only rather than inventing a provider.
    """
    provider_id: str | None = None
    model_id: str | None = None
    max_model_calls_per_edition: int = 1

    def __post_init__(self):
        if not 0 <= self.max_model_calls_per_edition <= 2:
            raise ValueError("model call bound out of range")
        if (self.provider_id is None) != (self.model_id is None):
            raise ValueError("provider and model inherit together or not at all")

    @property
    def wired(self):
        return self.provider_id is not None


def minimise_query(label):
    """Template-safe query fragment from a taste-node label only.

    Strips identifier-like material (emails, phone/long numbers,
    postcodes, URLs/domains), caps length, and returns '' when nothing
    safe remains. Raw conversation text never reaches a query: callers
    pass node labels or the brief's topic words, and even those are
    scrubbed here.
    """
    text = _IDENTIFIER.sub(" ", label or "")
    text = re.sub(r"[^\w\s-]", " ", text, flags=re.UNICODE)
    words = [w for w in text.split() if len(w) <= 32][:8]
    return " ".join(words)[:120].strip()


@dataclass
class DiscoveryCandidate:
    headline: str
    summary: str
    url: str
    publisher: str
    published_ms: int
    category: str = "news"
    topics: tuple = ()
    # Link thumbnail: a URL only. Image bytes are never downloaded or
    # stored host-side; the phone fetches (and bounds its cache) itself.
    image_url: str = ""
    # Retain this field for old records. Discovery requires publication
    # evidence; a modification date does not establish freshness.
    date_kind: str = "published"

    @property
    def source_id(self):
        return "web." + hashlib.sha256(self.url.encode()).hexdigest()[:32]


_IMAGE_EXTENSIONS = (".jpg", ".jpeg", ".png", ".webp")
MAX_IMAGE_URL = 1024


def valid_image_url(url):
    """Structural check for a thumbnail URL (no channel allowlist here).

    HTTPS only, no credentials, no private-network host, at most 1024
    chars, an image extension on the path, and no whitespace/control
    characters. An empty string is not a valid image URL; callers treat
    "" as "no thumbnail" before calling this.
    """
    if type(url) is not str or not url or len(url) > MAX_IMAGE_URL:
        return False
    if any(ch.isspace() or ord(ch) < 0x20 or ord(ch) == 0x7f
           or ch in '<>"\\' for ch in url):
        return False
    parsed = urlparse(url)
    if parsed.scheme != "https" or not parsed.netloc or parsed.username \
            or parsed.password or parsed.fragment:
        return False
    try:
        port = parsed.port
    except ValueError:
        return False
    if port not in (None, 443):
        return False
    host = (parsed.hostname or "").casefold()
    if not host or host.endswith(_PRIVATE_HOSTS) or "." not in host:
        return False
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        address = None
    if address is not None and (address.is_private or address.is_loopback
                                 or address.is_link_local or address.is_reserved
                                 or address.is_multicast
                                 or address.is_unspecified):
        return False
    return parsed.path.casefold().endswith(_IMAGE_EXTENSIONS)


# Signal kinds that may plan an external query. Person, deadline,
# situation, need, question and decision nodes are owner-private: they
# drive local candidates and ranking, never a search term sent to a
# provider. Place/project/entity/goal/interest labels are the owner's
# stated discovery surface and are still identifier-scrubbed.
_QUERYABLE_KINDS = ("place", "project", "entity", "goal", "interest",
                    "preference")
_QUERY_TEMPLATES = {
    "place": "latest local developments in ",
    "project": "latest release or update: ",
    "entity": "latest developments: ",
    "goal": "latest opportunities for ",
    "interest": "latest news and developments: ",
    "preference": "latest news and developments: ",
}


# Reviewed outlets a query may be site-scoped to. An unscoped topic query
# lands mostly on pages trusted dating may not fetch, so its candidates die
# as missing_date; scoping the same screened topic to reviewed outlets fixes
# that. The outlets are registry data (personalization/regions.py), mirrored
# by the host's trusted_dating.TRUSTED_OUTLETS. A site: token naming anything
# else is not stripped by the privacy screen and fails closed.
TRUSTED_QUERY_SITES = regions.QUERY_SITES
_SITE_TOKEN = re.compile(r"\bsite:([a-z0-9.-]+)", re.IGNORECASE)
def site_scope_for(topic, *, local=False):
    """' site:a OR site:b' suffix for a screened topic, or ''.

    At most three reviewed domains, following what the topic is about and
    where this host is, never who asked.
    """
    region = regions.current()
    if local:
        bundle = region.local if region else ()
    else:
        text = (topic or "").casefold()
        packs = (region, regions.INTERNATIONAL) if region else (regions.INTERNATIONAL,)
        bundle = next((sites for pack in packs for words, sites in pack.bundles
                       if any(word in text for word in words)), packs[0].default)
    return "".join(" site:" + domain if index == 0
                   else " OR site:" + domain
                   for index, domain in enumerate(bundle))


def strip_site_scopes(query):
    """Query with reviewed site: tokens removed, for screening.

    Only exact TRUSTED_QUERY_SITES domains are stripped; any other
    site: token stays and the privacy screen rejects the query.
    """
    def replace(match):
        return " " if match.group(1).casefold() in TRUSTED_QUERY_SITES \
            else match.group(0)
    return " ".join(_SITE_TOKEN.sub(replace, query or "").split())


# Interest-discovery query flavours, rotated per interest so an edition
# mixes new material kinds (releases/deals, guides, local events)
# instead of asking every interest the same "latest developments"
# question. Every form carries an intent keyword category_for_query
# types as programme (standing material, real date disclosed), never
# generic news. Templates are generic; the topic and place words are
# the owner's screened interest/place labels.
_INTEREST_FLAVOURS = (
    "{topic} new releases deals guide",
    "{topic} guide workshops events",
    "{topic} events groups guide",
    "{topic} new guide comparison deals",
)


def plan_interest_queries(interests, place="", *, limit=4,
                          site_scope=True):
    """Continuous discovery queries from the interest profile.

    This is the primary yield engine: top interests plan queries every
    edition whether or not any seed record changed. Forms emit
    round-robin (every interest's primary before any second form), so
    the budget spreads across interests instead of deepening one.
    Only reviewed public labels can cross the search boundary. The legacy
    ``place`` argument is intentionally ignored: residence and other private
    context are evaluated locally. ``site_scope`` targets reviewed outlets.
    """
    if limit <= 0:
        return []
    per_interest = []
    seen = set()
    for index, interest in enumerate(interests or ()):
        if (not interest.queryable or interest.is_place
                or not interest_profile.is_public_topic(interest.label)):
            continue
        if subject_is_private(interest.label):
            continue
        topic = minimise_query(interest.label)
        if not topic or topic.casefold() in seen:
            continue
        seen.add(topic.casefold())
        scope = site_scope_for(topic) if site_scope else ""
        # Two flavours per interest before the local forms: one
        # flavour per interest per edition meant the same query
        # re-ran every slot and its fresh results were already
        # published (near_duplicate), leaving only generic
        # survivors. A second, rotated flavour (releases/deals vs
        # guides vs events) is a different pool on the same
        # interest, still site-scoped to trusted dating outlets.
        forms = [_INTEREST_FLAVOURS[index % len(_INTEREST_FLAVOURS)]
                 .format(topic=topic) + scope,
                 _INTEREST_FLAVOURS[(index + 1) % len(_INTEREST_FLAVOURS)]
                 .format(topic=topic) + scope]
        news = (regions.current() or regions.INTERNATIONAL).news
        forms.extend((news.format(topic=topic) + scope,
                      "%s tutorials demonstrations guide%s" % (topic, scope)))
        per_interest.append(forms)
    queries = []
    for depth in range(4):
        for forms in per_interest:
            if depth < len(forms) and forms[depth] not in queries:
                queries.append(forms[depth])
            if len(queries) >= limit:
                return queries
    return queries


def plan_queries(profile, brief="", config=DiscoveryConfig(),
                 *, site_scope=True):
    """Bounded discovery queries from taste nodes + brief.

    Works with no new conversation: stable interests still plan queries,
    so scheduled editions can discover while the person is quiet.
    Web planning uses reviewed public topics only; a private brief,
    location or free-form label is never sent. Rejected nodes never plan. Returns
    [] when disabled or when there is nothing to plan from (local-only
    fallback).
    """
    if not config.enabled or config.max_queries == 0:
        return []
    if site_scope:
        # Web discovery is interest-led: the profile's interests plan
        # continuous discovery first (majority of the budget); legacy
        # node templates below fill only what interests leave, and the
        # brief last. Fixed-endpoint publisher planning
        # (site_scope=False) keeps the legacy template shape exactly:
        # its "queries" are channel keys the collector parses back.
        interests = interest_profile.extract_interests(profile=profile)
        queries = plan_interest_queries(
            interests, limit=config.max_queries, site_scope=True)
        if len(queries) >= config.max_queries:
            return queries[:config.max_queries]
        legacy = _plan_node_queries(profile, brief, config,
                                    site_scope=True)
        for query in legacy:
            if query not in queries:
                queries.append(query)
            if len(queries) >= config.max_queries:
                break
        return queries[:config.max_queries]
    return _plan_node_queries(profile, brief, config, site_scope=False)


def _plan_node_queries(profile, brief="", config=DiscoveryConfig(),
                       *, site_scope=True):
    ranked = sorted(
        (n for n in profile.nodes
         if n.kind in _QUERYABLE_KINDS and n.effective > 0.05),
        key=lambda n: (_QUERYABLE_KINDS.index(n.kind), -n.effective))
    queries = []
    for node in ranked:
        if subject_is_private(node.label) or (site_scope and (
                node.kind == "place" or not interest_profile.is_public_topic(node.label))):
            continue
        label = minimise_query(node.label)
        if not label:
            continue
        # Site-scope generic web queries to reviewed outlets so
        # results land where trusted dating may fetch them (see
        # TRUSTED_QUERY_SITES). Fixed-endpoint publisher planning
        # passes site_scope=False: its "queries" are channel keys,
        # never sent to a search backend.
        query = (_QUERY_TEMPLATES[node.kind] + label
                 + (site_scope_for(label, local=node.kind == "place")
                    if site_scope else ""))
        if query not in queries:
            queries.append(query)
        if len(queries) >= config.max_queries:
            return queries
    # A prose brief has no public-topic provenance. Never send it to search.
    brief = "" if site_scope or subject_is_private(brief) else minimise_query(brief)
    if brief and len(queries) < config.max_queries:
        queries.append("latest developments relevant to: " + brief
                       + (site_scope_for(brief) if site_scope else ""))
    return queries[:config.max_queries]


# Privacy-safe query generation. Only the intention's permitted
# subject ever reaches a public query, identifier-scrubbed; the question,
# benefit, cause and stop condition are owner-private and never appear.
_INTENTION_QUERY_TEMPLATES = {
    "solve_problem": "how to solve: ",
    "monitor_development": "latest developments: ",
    "reassess_option": "review or alternatives: ",
    "find_opportunity": "programmes or vacancies for ",
    "monitor_dependency": "latest release or update: ",
    "prepare_decision": "comparison or guide: ",
    "local_discovery": "local events near ",
    "regulatory_change": "official change or regulation: ",
    "contextual_forecast": "public forecast for ",
    "adjacent_interest": "related developments: ",
}
# Owner-private circumstances that must never become a search term (issue
# #200, privacy first). English AND Dutch: the previous English-only regex
# let bijstand/uitkering/schulden/huurachterstand, names and private
# project identifiers through verbatim. A subject carrying any of these is
# rejected outright (local-only fallback) rather than scrubbed-and-sent:
# the remainder of a scrubbed private subject still leaks the circumstance.
_SENSITIVE_SUBJECT = re.compile(
    r"\b(can'?t afford|cannot afford|can'?t pay|cannot pay|salary|income|"
    r"bankrupt\w*|unemployed|unemployment|overdraft|debt\w*|diagnos\w*|"
    r"prescription|medication|therapy|medical history|account balance|"
    r"bank account|password|benefits?|welfare|eviction|rent arrears|"
    r"foreclosure|illness|cancer|depression|anxiety|addiction|disability|"
    r"pregnan\w*|divorce|custody|asylum|immigration status|arrest\w*|"
    r"probation|mental health|suicid\w*|homeless\w*|"
    # Dutch financial / health / circumstance terms.
    r"bijstand\w*|uitkering\w*|schuld\w*|huurachterstand\w*|inkomen|"
    r"salaris|werkloos\w*|ontslag|ziekte\w*|ziekenhuis|huisarts|"
    r"medicatie|therapie|depressie|angststoornis|verslaving|failliet|"
    r"beslaglegging|incasso|toeslag\w*|huurtoeslag|zorgtoeslag|"
    r"eigen risico|zorgkosten|bankrekening|rekeningnummer|bsn|"
    r"burgerservicenummer|paspoort|rijbewijs|wachtwoord|lening\w*|"
    r"hypotheekachterstand|dakloos\w*|zwanger\w*|scheiding|"
    r"voogdij|asiel\w*|verblijfsvergunning)\b",
    re.IGNORECASE)
# Personal pronouns/possessives and family references (EN + NL): a subject
# phrased about a person is private even when the topic word is public.
_PERSONAL_SUBJECT = re.compile(
    r"\b(my|mine|me|i|partner|husband|wife|mother|father|sister|brother|"
    r"mijn|ik|mij|onze|ons|haar|zijn|hun|vriendin|vriend|moeder|vader|"
    r"zus|broer|echtgenoot|echtgenote)\b", re.IGNORECASE)
# Identifier-like tokens: any digit-bearing code, underscored id, or long
# alphanumeric token is treated as a private identifier (project/case/
# ticket id), never scrubbed-and-sent.
_IDENTIFIER_TOKEN = re.compile(
    r"\b(?=\w*\d)(?=\w*[A-Za-z])\w+\b|"   # mixed alphanumeric code
    r"\b[A-Za-z]{1,6}-\d+\b|\b\d+-[A-Za-z]+\b|"  # hyphenated id
    r"\b\d{5,}\b|\b\w+_\w+\b|"
    # Long mixed-case token (CamelCase id); a long pure-lowercase
    # token is a word, not an identifier -- Dutch compounds such as
    # tandartsverzekering must not fail closed as "identifiers".
    r"\b(?=[A-Za-z]*[a-z])(?=[A-Za-z]*[A-Z])[A-Za-z]{16,}\b")
# Name-like sequences: two+ consecutive Titlecase words, or a Titlecase
# word joined by a surname particle (de/van/van der/von/...). A single
# capitalised word is left as a public entity/place (the planner's
# queryable gate is the provenance check); generic public nouns below do
# not make a name ("Home Assistant" is a product, "Jan Jansen" is not).
_NAME_PARTICLES = {"de", "het", "van", "von", "der", "den", "ten", "ter",
                   "bin", "al", "le", "di"}
_GENERIC_CAPITALISED = {
    "home", "assistant", "news", "events", "event", "festival", "museum",
    "university", "release", "update", "city", "national", "public",
    "open", "free", "new", "latest", "guide", "club", "park", "market"}


def _name_like(subject):
    words = re.findall(r"[^\W\d_]+(?:[-'][^\W\d_]+)*", subject or "",
                       flags=re.UNICODE)
    titled = [w[:1].isupper() and not w.isupper() and len(w) > 1
              for w in words]
    for i in range(len(words) - 1):
        if titled[i] and titled[i + 1] and not (
                words[i].casefold() in _GENERIC_CAPITALISED
                or words[i + 1].casefold() in _GENERIC_CAPITALISED):
            return True
        if titled[i] and words[i + 1].casefold() in _NAME_PARTICLES:
            return True
    return False


def subject_is_private(subject):
    """True when a subject must never reach an outgoing query.

    Fail closed: sensitive circumstance (EN/NL), personal phrasing,
    identifier-like material (email/phone/postcode/URL/code tokens) or a
    name-like sequence all reject the whole subject. This is defence in
    depth behind the planner's queryable gate, not a substitute for it.
    """
    text = unicodedata.normalize("NFKC", subject or "").strip()
    if not text or len(text) > 160 or any(unicodedata.category(c).startswith("C") for c in text):
        return True
    return bool(_SENSITIVE_SUBJECT.search(text)
                or _PERSONAL_SUBJECT.search(text)
                or _IDENTIFIER.search(text)
                or re.search(r"[\w-]+\.[a-z]{2,63}\b|@|[/\\]", text, re.I)
                or _IDENTIFIER_TOKEN.search(text)
                or _name_like(text))


def query_for_intention(intention):
    """Privacy-safe public query from one discovery intention.

    Uses only the intention's permitted subject, identifier-scrubbed; the
    question, benefit, context reference and stop condition are owner-private
    and never appear. Returns None (local-only fallback) when the intention is
    ``queryable=False``, the subject scrubs to nothing, or the subject carries
    a private financial/medical/account circumstance.
    """
    if not getattr(intention, "queryable", True):
        return None
    subject = getattr(intention, "subject", "") or ""
    if subject_is_private(subject) or not interest_profile.is_public_topic(subject):
        return None
    label = minimise_query(subject)
    if not label:
        return None
    template = _INTENTION_QUERY_TEMPLATES.get(
        getattr(intention, "intention", ""), "latest developments: ")
    return template + label


_INDEX_SEGMENTS = frozenset((
    "archive", "archives", "archief", "archieven", "category", "categories",
    "tag", "tags", "search", "zoeken", "zoek", "pagination", "speeches",
    "toespraken", "speech-archive", "toesprakenarchief", "collections",
))
_INDEX_LEAVES = frozenset((
    "index", "home", "homepage", "landing", "overview", "overzicht", "all",
    "news", "nieuws", "events", "evenementen", "articles", "artikelen",
    "programmes", "programmas", "vacancies", "vacatures", "agenda", "blog",
))
_INDEX_HEADLINE = re.compile(
    r"(?:home(?:page)?|welcome|welkom|search results|zoekresultaten|"
    r"(?:all |latest )?(?:news|articles|events|press releases|speeches)|"
    r"(?:alle |laatste )?(?:nieuws|artikelen|evenementen|toespraken)|"
    r"(?:[\w -]+ )?(?:archive|archives|archief|overzicht)|"
    r"overview of (?:all )?.+|(?:an )?index of .+)", re.IGNORECASE)


def non_item_page(path, headline=""):
    """Detect navigation, landing and archive destinations, not item pages."""
    segments = [part for part in unquote(path).casefold().split("/") if part]
    if not segments or any(part in _INDEX_SEGMENTS for part in segments):
        return True
    leaf = re.sub(r"\.(?:html?|aspx?|php)$", "", segments[-1])
    if leaf in _INDEX_LEAVES or (len(segments) >= 2 and
            segments[-2] in {"page", "pagina"} and leaf.isdigit()):
        return True
    # Search results often append a publisher/site as a title suffix.
    title = re.split(r"\s+[|–—]\s+", headline, maxsplit=1)[0].strip()
    return bool(_INDEX_HEADLINE.fullmatch(title))


# Year-end lists, digests, almanacs and shop pages: nothing happened in them,
# so no brief can say what changed.
_ROUNDUP = re.compile(
    r"^(?:the |our |my )?\d+ (?:\w+ ){0,2}(?:best|top|favou?rite|greatest)\b"
    r"|\b(?:best|top|favou?rites?|greatest)\b.{0,60}\b(?:of|from|in) (?:19|20)\d\d\b"
    r"|\b(?:daily|weekly|monthly)\s*:|\brecommendations?\b|\blook(?:ing)? back\b"
    r"|\bon this day\b|\bwhat we['’]?(?:ll| will|ve| have) be(?:en)?\b"
    r"|\d\s?% off\b|\b(?:deals?|coupons?|discounts?|promo codes?|crossword|gift guide)\b"
    r"|\s[–-]\s*live\W*$", re.I)
_ROUNDUP_BODY = re.compile(
    r"^(?:today: in \d{4}|best of (?:19|20)\d\d)\b|\bas (?:19|20)\d\d draws to a close\b"
    r"|\b(?:our|we) .{0,60}\bfavou?rite\b|\bour (?:series|regular feature)\b", re.I)
_QUOTED = re.compile(r"[“\"][^”\"]*[”\"]")
_FIRST_PERSON = re.compile(r"\bI\b(?!\.)|\b[Mm](?:y|e)\b")


def is_story(title, body):
    """False for a roundup or a personal essay, which hold no development."""
    return not (_ROUNDUP.search(title) or _ROUNDUP_BODY.search(body)
                or _FIRST_PERSON.search(_QUOTED.sub(" ", body)))


def validate_candidate(candidate, *, now_ms, require_date=True):
    """Hard filter. Skip freshness only when screening before trusted dating."""
    if not candidate.headline.strip() or len(candidate.headline.split()) < 2:
        return "bare_topic_headline"
    if not candidate.summary.strip() or len(candidate.summary) > 2000:
        return "summary_out_of_bounds"
    if any(c.isspace() or ord(c) < 0x20 or ord(c) == 0x7f or c in '<>"\\'
           for c in candidate.url or ""):
        return "unprovenanced_url"
    try:
        parsed = urlparse(candidate.url or "")
        port = parsed.port
    except ValueError:
        return "unprovenanced_url"
    if (parsed.scheme != "https" or not parsed.netloc or parsed.username is not None
            or parsed.password is not None or port not in (None, 443)):
        return "unprovenanced_url"
    host = (parsed.hostname or "").casefold()
    if not host or host.endswith(_PRIVATE_HOSTS) or "." not in host:
        return "private_network_url"
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        address = None
    if address is not None and (address.is_private or address.is_loopback
                                 or address.is_link_local or address.is_reserved):
        return "private_network_url"
    image_url = getattr(candidate, "image_url", "")
    if image_url and not valid_image_url(image_url):
        return "invalid_image_url"
    if not candidate.publisher.strip():
        return "missing_publisher"
    # Apple's reviewed channel uses a single-item query ID under /news/.
    # This is not a generic exception for query strings on index paths;
    # the generic web dating transport separately denies URLs with queries.
    apple_item = (host == "developer.apple.com" and parsed.path == "/news/"
                  and re.fullmatch(r"id=[a-zA-Z0-9]{6,32}", parsed.query)
                  and not parsed.fragment and not non_item_page("/item", candidate.headline))
    if non_item_page(parsed.path, candidate.headline) and not apple_item:
        return "non_item_page"
    if require_date:
        if (getattr(candidate, "date_kind", "published") != "published"
                or type(candidate.published_ms) is not int or candidate.published_ms <= 0):
            return "missing_date"
        age_hours = (now_ms - candidate.published_ms) / 3600000.0
        if age_hours < 0:
            return "future_dated"
        window = FRESHNESS_HOURS.get(candidate.category, FRESHNESS_HOURS["other"])
        if age_hours > window:
            return "stale"
    text = candidate.headline + "\n" + candidate.summary
    if _INJECTION.search(text) or _MARKUP.search(text):
        return "injected_or_active_content"
    probe = feed_algorithm.Candidate(
        subject=candidate.headline, update=candidate.summary,
        category=candidate.category, topics=candidate.topics,
        source_ids=(candidate.source_id,), external=True,
        publisher=candidate.publisher)
    return feed_algorithm.editorial_reject(
        probe, title=candidate.headline, body=candidate.summary)


# Only recognized generated seed shapes with whole public topics are allowed.
# Inferred places/private notes do not get carried through as free-form suffixes.
_PUBLIC_SEED = re.compile(
    r"(?:latest developments: |laatste ontwikkelingen: )(?P<prefix>[^:]+)"
    r"|(?P<suffix>[^:]+?) (?:vergelijken advies Nederland|options comparison and guide)",
    re.IGNORECASE)


def _public_seed(query):
    if type(query) is not str or len(query) > 256:
        return False
    body = re.sub(r"(?: OR)? site:[a-z0-9.-]+", lambda m: "" if
                  m.group().rsplit(":", 1)[-1].casefold() in TRUSTED_QUERY_SITES
                  else m.group(), query, flags=re.IGNORECASE).strip()
    match = _PUBLIC_SEED.fullmatch(body)
    return bool(match and interest_profile.is_public_topic(
        match.group("prefix") or match.group("suffix")))


def discovery_candidates(profile, brief, retriever, *, now_ms,
                         config=DiscoveryConfig(), past_posts=(),
                         signals=(), broad_labels=(),
                         planning_profile=None, seed_queries=(),
                         interests=(), deadline=None):
    """Plan, retrieve (bounded), validate and rank discovery candidates.

    ``retriever(query, limit) -> iterable[DiscoveryCandidate]`` is the
    host adapter port (Hermes web_search/web_extract in production, a
    fake in tests). With no retriever, disabled config, or a retriever
    failure, returns mode='local_only' and no candidates: the feed
    composes from authorized local evidence and must not pretend
    otherwise. Returns (mode, picked, rejected[(candidate, reason)]).
    """
    if not config.enabled or config.max_queries == 0:
        return "local_only", [], []
    # Planning and ranking profiles may differ: a fixed-endpoint
    # publisher collector plans only from its subscribed topics while
    # ranking with the full signal-enriched profile, so signal labels
    # never become fetch keys or external query terms there.
    # Seed suggestions are not trusted to contain public data. Allow only
    # recognized templates containing whole reviewed public subjects.
    seeds = [q for q in seed_queries or () if _public_seed(q)]
    interests = interests or interest_profile.extract_interests(signals, profile)
    planned = plan_queries(planning_profile or profile, brief, config,
                           site_scope=planning_profile is None)
    if planning_profile is not None:
        # Fixed-endpoint publisher collection: channel keys only, no
        # seed or interest web queries ever become fetch keys.
        queries = planned[:config.max_queries]
        if hasattr(retriever, "publisher_queries"):
            retriever.publisher_queries = frozenset(queries)
    elif interests:
        # Interest discovery is primary, seed-joins one flavour: top
        # interests plan first and take the majority of the budget,
        # seeds keep a minority share however many the caller planned,
        # and planned taste queries fill the rest. Interleaving keeps
        # a deadline from starving every seed, but interest primaries
        # run first because they are the feed.
        interest_queries = plan_interest_queries(
            interests, limit=config.max_queries)
        seed_cap = max(1, (config.max_queries + 2) // 3) if seeds else 0
        queries = []
        for index, query in enumerate(interest_queries):
            if query not in queries:
                queries.append(query)
            if index == 1 and seeds:
                for seed in seeds[:seed_cap]:
                    if seed not in queries:
                        queries.append(seed)
            if len(queries) >= config.max_queries:
                break
        for query in planned + seeds:
            if len(queries) >= config.max_queries:
                break
            if query not in queries:
                queries.append(query)
        queries = queries[:config.max_queries]
    else:
        # No interest profile supplied: seeds keep a minority share
        # when planned taste queries exist, so one urgent seed cannot
        # crowd out continuous discovery.
        if seeds and planned:
            seed_cap = max(1, (config.max_queries + 2) // 3)
            queries = list(dict.fromkeys(
                planned[:config.max_queries - seed_cap]
                + seeds[:seed_cap]
                + planned))[:config.max_queries]
        else:
            queries = list(dict.fromkeys(
                seeds + planned))[:config.max_queries]
    if retriever is None or not queries:
        return "local_only", [], []
    # Every planned query runs (deadline permitting) and every result
    # is validated: stopping raw retrieval at max_candidates let the
    # first queries' missing_date/stale results consume the whole
    # budget before the localised queries that land on datable
    # outlets were even sent. The pool stays bounded by
    # max_queries x max_per_query, each retriever return is sliced to
    # its limit, and only an admitted item can claim its URL.
    # ``deadline`` (monotonic) is the discovery stage budget: no new
    # query starts after it, so discovery cannot starve the model
    # stage; what already retrieved still validates and can publish.
    import time as _time
    raw, seen_results, ran = [], set(), 0
    try:
        for query in queries:
            if deadline is not None and _time.monotonic() >= deadline:
                break
            ran += 1
            for candidate in islice(retriever(query, config.max_per_query),
                                    config.max_per_query):
                key = (candidate.url, candidate.headline, candidate.summary,
                       candidate.published_ms, candidate.date_kind)
                if key not in seen_results:
                    seen_results.add(key)
                    raw.append(candidate)
    except Exception:
        if not raw:
            return "local_only", [], []
    if not ran:
        return "local_only", [], []
    picked_pool, rejected, admitted_urls = [], [], set()
    for candidate in raw:
        reason = validate_candidate(candidate, now_ms=now_ms)
        if reason:
            rejected.append((candidate, reason))
            continue
        age_hours = max(0.0, (now_ms - candidate.published_ms) / 3600000.0)
        text = candidate.headline + "\n" + candidate.summary
        places = {s.label.casefold() for s in signals if s.kind == "place"}
        places.update(n.label.casefold() for n in profile.nodes if n.kind == "place")
        places.update(i.label.casefold() for i in interests if i.is_place)
        topical_signals = tuple(s for s in signals
                                if s.kind in ("entity", "project", "interest", "preference", "goal")
                                and s.label.casefold() not in places
                                and interest_profile.topical_match(text, s.label))
        interest_weight, interest = interest_profile.match_interest(text, interests)
        if interest is not None and interest.label.casefold() in places:
            interest_weight, interest = 0.0, None
        if planning_profile is None and interest is None and not topical_signals:
            # Search query, publisher tags and city matches are not evidence
            # about an item's subject. Locality may boost an actual topic only.
            rejected.append((candidate, "generic_stale" if generic_stale(age_hours)
                             else "no_topical_match"))
            continue
        assessed = specificity.assess(
            text, topical_signals + tuple(s for s in signals if s.kind == "place"),
            now_ms=now_ms)
        if interest is not None and not any(
                s.label == interest.label for s in assessed["matched"]):
            assessed = dict(
                assessed,
                matched=assessed["matched"] + (interest.signal(),),
                generic=False,
                interest_match=max(assessed.get("interest_match", 0.0),
                                   interest_weight),
                specificity=max(assessed["specificity"], interest_weight))
        if assessed["generic"] and (signals or interests) \
                and generic_stale(age_hours):
            # Never ingest generic filler: it would occupy a pick
            # slot, a lease slot and finally the generic cap, while
            # interest material starved behind it.
            rejected.append((candidate, "generic_stale"))
            continue
        if candidate.url in admitted_urls:
            continue
        admitted_urls.add(candidate.url)
        picked_pool.append(feed_algorithm.Candidate(
            subject=candidate.headline, update=candidate.summary,
            category=candidate.category,
            topics=tuple(dict.fromkeys(
                ((candidate.topics if planning_profile is not None else ()) or
                 tuple(s.label for s in topical_signals) or (candidate.headline,))
                + ((interest.label,) if interest else ()))),
            source_ids=(candidate.source_id,), external=True,
            publisher=candidate.publisher, age_hours=age_hours,
            freshness_window_hours=FRESHNESS_HOURS.get(
                candidate.category, FRESHNESS_HOURS["other"]),
            actionability=0.6, urgency=0.6, informative=0.7,
            source_quality=0.7,
            specificity=assessed["specificity"],
            entity_match=assessed["entity_match"],
            local_relevance=assessed["local_relevance"],
            deadline_proximity=assessed["deadline_proximity"],
            personal_impact=assessed["personal_impact"],
            generic_publisher=assessed["generic"],
            interest_match=assessed.get("interest_match", 0.0),
            interest_label=interest.label if interest else "",
            matched_labels=tuple(s.label for s in assessed["matched"])))
        picked_pool[-1].discovery = candidate
    picked, cut = feed_algorithm.rerank(
        picked_pool, profile,
        edition_size=min(config.max_candidates,
                         max(1, len(picked_pool))),
        past_posts=past_posts, pool_pick=True) if picked_pool \
        else ([], [])
    rejected += [(c.discovery, reason) for c, reason in cut]
    return "discovery", [c.discovery for c in picked], rejected


def evidence_shape(candidate):
    """Evidence-record shape for the host ingestion step (see module doc).

    Provenance travels with the record; the revision is a content hash so
    a changed page is a new revision and stale copies cannot republish.
    """
    digest = hashlib.sha256(
        (candidate.url + "\x00" + candidate.headline + "\x00"
         + candidate.summary).encode()).hexdigest()
    return dict(record_id=candidate.source_id, revision=digest[:40],
                category=candidate.category, url=candidate.url,
                publisher=candidate.publisher,
                published_ms=candidate.published_ms,
                date_kind=getattr(candidate, "date_kind", "published"),
                text=candidate.headline + "\n\n" + candidate.summary)


# --- Issue #200: execution -------------------------------------------------
# Transport boundary, stated plainly: this module still performs no I/O
# and selects no provider. execute_intentions() drives the EXISTING
# retriever adapter interface (retriever(query, limit) ->
# iterable[DiscoveryCandidate], as in discovery_candidates above; in
# production the host discovery adapter over Hermes web_search/web_extract,
# no new paid API/provider). What was missing was everything between a
# planned intention and that port: privacy gating, budget allocation,
# bounded retrieval, validation, evidence shaping and last-searched
# persistence. That wiring lives here; the remaining host step is calling
# execute_intentions() from the generation pipeline with the real
# retriever and a persisted SearchHistory.
from . import discovery_budget as _budget

_RESOLVED_STATES = {"resolved", "rejected", "completed", "done",
                    "cancelled", "canceled", "closed"}


def _subject_key(subject):
    """History key: a hash, so persisted history holds no subject text."""
    normalised = " ".join((subject or "").casefold().split())
    return hashlib.sha256(normalised.encode()).hexdigest()


class SearchHistory(dict):
    """Persisted last-searched timestamps, keyed by hashed subject.

    The host owns the file; this is the smallest durable shape (JSON
    object of hash -> epoch ms) so repeated editions in new processes do
    not re-research unchanged subjects. No subject text is stored.
    """

    def save(self, path):
        tmp = f"{path}.tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(dict(self), fh, sort_keys=True)
        os.replace(tmp, path)

    @classmethod
    def load(cls, path):
        try:
            with open(path, encoding="utf-8") as fh:
                data = json.load(fh)
        except (OSError, ValueError):
            return cls()
        return cls({str(k): int(v) for k, v in data.items()
                    if isinstance(v, (int, float))})


@dataclass(frozen=True)
class ExecutionResult:
    mode: str                       # "discovery" | "local_only"
    queries: tuple = ()             # queries actually sent
    candidates: tuple = ()          # verified DiscoveryCandidates
    evidence: tuple = ()            # evidence_shape() per candidate
    rejected: tuple = ()            # (candidate, reason)
    errors: int = 0                 # retriever failures (not marked)


def execute_intentions(intentions, retriever, *, now_ms,
                       config=DiscoveryConfig(), history=None):
    """Execute bounded discovery for active, unresolved intentions.

    Order matters: privacy/resolution/queryable filtering first (so
    private or resolved needs never consume budget), then budget
    allocation (priority, due-only, deduped subjects, bounded), then one
    bounded retriever call per allocated intention through the existing
    adapter interface. Retrieved candidates are untrusted: each must pass
    validate_candidate (provenance, freshness, injection) before it can
    become evidence/a post. A subject is marked searched in ``history``
    only when its search actually ran; retriever failure leaves it due.
    With no retriever or disabled config this is an honest local_only
    no-op that marks nothing.
    """
    history = SearchHistory() if history is None else history
    if retriever is None or not config.enabled or config.max_queries == 0:
        return ExecutionResult(mode="local_only")
    eligible = []
    for intention in intentions or ():
        if not getattr(intention, "queryable", True):
            continue
        if str(getattr(intention, "state", "active") or "active"
               ).casefold() in _RESOLVED_STATES:
            continue
        if not query_for_intention(intention):
            continue
        # History is authoritative for last-searched across editions;
        # fall back to the intention's own timestamp when unrecorded.
        recorded = history.get(_subject_key(intention.subject))
        if recorded is not None:
            try:
                intention.last_searched_ms = recorded
            except Exception:
                pass
            if getattr(intention, "last_searched_ms", None) != recorded:
                # Frozen intention: wrap due-check via a shallow proxy.
                intention = _DueProxy(intention, recorded)
        eligible.append(intention)
    allocated = _budget.allocate(eligible, now_ms=now_ms,
                                 max_queries=config.max_queries)
    queries, candidates, rejected, seen = [], [], [], set()
    errors = 0
    for intention in allocated:
        if len(candidates) >= config.max_candidates:
            break
        query = query_for_intention(intention)
        if not query:
            continue
        try:
            raw = list(islice(retriever(query, config.max_per_query),
                              config.max_per_query))
        except Exception:
            errors += 1
            continue
        queries.append(query)
        history[_subject_key(intention.subject)] = now_ms
        try:
            intention.last_searched_ms = now_ms
        except Exception:
            pass
        for candidate in raw:
            if len(candidates) >= config.max_candidates:
                break
            if candidate.source_id in seen:
                continue
            seen.add(candidate.source_id)
            reason = validate_candidate(candidate, now_ms=now_ms)
            if reason:
                rejected.append((candidate, reason))
            elif not interest_profile.topical_match(
                    candidate.headline + "\n" + candidate.summary, intention.subject):
                rejected.append((candidate, "no_topical_match"))
            else:
                candidates.append(candidate)
    return ExecutionResult(
        mode="discovery" if queries else "local_only",
        queries=tuple(queries), candidates=tuple(candidates),
        evidence=tuple(evidence_shape(c) for c in candidates),
        rejected=tuple(rejected), errors=errors)


class _DueProxy:
    """Read-only view of a frozen intention with a recorded timestamp."""

    def __init__(self, intention, last_searched_ms):
        self._intention = intention
        self.last_searched_ms = last_searched_ms

    def __getattr__(self, name):
        return getattr(self._intention, name)
