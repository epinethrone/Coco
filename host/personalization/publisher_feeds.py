"""Opt-in publisher feeds. No private queries, crawler, redirects or paid fallback.

Fixed reviewed endpoints only, kept as registry data below; a channel is
fetched only when the owner explicitly subscribed to its topic or an
owner signal extracted from authorized evidence matches its tags
(select_channels). No channel is a default and none encodes an owner's
personality: the same registry serves any owner, and what surfaces is
decided by that owner's signals, specificity assessment and caps.
Nothing is fetched
until a live grant (discover+read+index+synthesize, adapter
'web-discovery', provider 'publisher-feeds', ordinary sensitivity, web
root bound) authorizes it, and the grant is rechecked before every fetch.
Feed text is untrusted data: it is cleaned, injection/credential screened,
freshness checked, and composed into posts deterministically — it never
reaches the model request and never supplies its own destination.
"""
from datetime import datetime
from email.utils import parsedate_to_datetime
import html
import re
import subprocess
from urllib.parse import urljoin, urlsplit
import xml.etree.ElementTree as ET

from personalization import (feed_algorithm, feed_discovery, feed_semantics,
                             feed_recipe, interest_profile, regions, specificity)
from . import discovery_adapter, feedback, generation
from .coco_worker import require

from .channel_registry import (CHANNELS, CHANNEL_REGION, CHANNEL_SUBJECT,
                               CHANNEL_TAGS)

MAX_BYTES = 2_000_000
# Per-channel title relevance terms, as registry data: a channel whose
# feed is broader than its topic declares the terms a title must carry.
# Per-channel link/date quirks, as registry data: which article paths a
# channel may link to, which channels date articles from the URL path,
# and which may be metadata-checked for a first-publication date.
CHANNEL_LINK_RULES = {
    # topic: (exact_path_or_prefix, is_exact, query_regex_or_None)
    'Swift development': ('/blog/', False, None),
    'Apple development': ('/news/', True, r'id=[a-zA-Z0-9]+'),
    'Music production': ('/', False, None),
    'Home automation': ('/blog/', False, None),
    'Music technology': ('/', False, None),
    'Synthesizers': ('/content/', False, None),
    'iOS development': ('/', False, None),
    'Apple news': ('/', False, None),
    'Utrecht local': ('/', False, None),
    'Utrecht city': ('/', False, None),
    'Netherlands news': ('/', False, None),
    'Health insurance': ('/', False, None),
    'Dutch technology': ('/nieuws/', False, None),
    'Public transport': ('/', False, None),
}
_DUTCH_LOCAL_TERMS = (
    'gemeente', 'raad', 'verkeer', 'trein',
    'station', 'bus', 'woning', 'woningen', 'huur',
    'bouw', 'energie', 'zorg', 'school',
    'bibliotheek', 'markt', 'festival', 'evenement',
    'opening', 'verbouwing', 'parkeren', 'fiets',
    'brug', 'park', 'buurt', 'wijk', 'inwoners',
    'subsidie', 'vergunning', 'afval', 'water',
    'stroom', 'weg', 'kanaal', 'cultuur', 'museum',
)
for _topic in CHANNELS:
    CHANNEL_LINK_RULES.setdefault(_topic, ('/', False, None))
CHANNEL_PATH_DATE = frozenset({'Home automation'})
CHANNEL_METADATA_DATE_PREFIX = {
    'Swift development': 'https://www.swift.org/blog/',
}
CHANNEL_TITLE_TERMS = {
    'Languages': ('language', 'languages', 'linguistic', 'translation',
                  'translators', 'dialect', 'script', 'mother tongue'),
    # Matched against title + summary (see entries): a broad feed's
    # headlines often name the product, not the practice, while the
    # summary says what it is for. Specificity assessment and the
    # one-generic-per-edition cap still decide what publishes.
    'Music production': ('studio', 'daw', 'plugin', 'plugins', 'synth',
                         'synths', 'mixing', 'recording', 'producer',
                         'audio', 'mastering', 'songwriting', 'logic pro',
                         'midi', 'sample', 'samples', 'loop', 'loops',
                         'beat', 'vocals', 'microphone', 'interface',
                         'headphones', 'monitor', 'pedal', 'guitar',
                         'keyboard', 'sequencer', 'sampler', 'mixer',
                         'equalizer', 'compressor', 'reverb', 'ableton',
                         'cubase', 'fl studio', 'pro tools', 'track'),
    # Broad feeds declare the practical terms a headline/summary
    # must carry, so a local/national channel cannot fill the
    # edition with sport, celebrity or deal filler. Specificity
    # assessment and the generic cap still decide what publishes.
    'Apple news': ('apple', 'iphone', 'ipad', 'mac', 'macbook',
                   'ios', 'macos', 'airpods', 'apple watch', 'siri',
                   'app store', 'vision pro'),
    'Netherlands news': ('nederland', 'kabinet', 'gemeente', 'zorg',
                         'werk', 'woning', 'huur', 'energie', 'trein',
                         'verkeer', 'weer', 'subsidie', 'belasting',
                         'pensioen', 'verzekering', 'school',
                         'ziekenhuis', 'inwoners'),
    'Health insurance': ('zorgverzekering', 'zorgverzekeraar',
                         'zorgverzekeraars', 'premie', 'tandarts',
                         'eigen risico', 'zorgkosten',
                         'basisverzekering', 'aanvullende',
                         'verzekering', 'ziekenhuis', 'zorg'),
    'Public transport': ('trein', 'treinen', 'dienstregeling',
                         'station', 'spoor', 'reizigers', 'ns',
                         'openbaar vervoer'),
}
for _topic, (_url, _name, _art) in CHANNELS.items():
    if _art == 'local':
        CHANNEL_TITLE_TERMS.setdefault(_topic, _DUTCH_LOCAL_TERMS)


def select_channels(signals, *, subscribed=(), evidence_texts=(),
                    interests=None):
    """Channels selected by owner interests/signals or subscription.

    Interest-led: channels matching the owner's strongest interests
    rank first, so the bounded fetch surface serves the interests that
    matter most instead of registry order. Legacy signal/body
    selection still unions in (it catches entities the interest
    profile merged away). Explicit subscription is itself an owner
    signal (the person chose the topic) and ranks first; it is never
    a default. Without any of these, a registry entry is not fetched
    for this owner.
    """
    if interests is None:
        interests = interest_profile.extract_interests(
            signals, evidence_texts=evidence_texts)
    here = regions.code()
    tags = {topic: words for topic, words in CHANNEL_TAGS.items()
            if topic in subscribed
            or CHANNEL_REGION.get(topic, here) == here}
    ranked = interest_profile.select_registry_by_interest(
        tags, interests, subscribed=subscribed)
    legacy = specificity.select_registry(
        tags, signals, subscribed=subscribed,
        evidence_texts=evidence_texts)
    return ranked + [key for key in legacy if key not in ranked]

# Per-channel thumbnail CDN allowlist, from the hosts the four feeds
# actually serve images from. A thumbnail URL is stored as a URL only:
# the host never downloads or stores image bytes, and an image host
# outside the channel's own set (another publisher's CDN included)
# never reaches a post.
IMAGE_HOSTS = {
    'Swift development': frozenset({'www.swift.org'}),
    'Apple development': frozenset({'devimages-cdn.apple.com',
                                    'developer.apple.com'}),
    'Music production': frozenset({'cdn.mos.cms.futurecdn.net',
                                   'www.musicradar.com'}),
    'Home automation': frozenset({'www.home-assistant.io'}),
    # Channels whose feeds carry no thumbnail keep an empty set:
    # no image is invented for them.
    'Music technology': frozenset({'cdm.link'}),
    'Synthesizers': frozenset({'www.synthtopia.com'}),
    'iOS development': frozenset({'www.avanderlee.com'}),
    'Apple news': frozenset({'9to5mac.com'}),
    'Utrecht local': frozenset({'i.regiogroei.cloud',
                                'www.rtvutrecht.nl'}),
    'Utrecht city': frozenset({'images.ad.nl', 'www.ad.nl'}),
    'Amsterdam city': frozenset({'images.ad.nl', 'www.ad.nl'}),
    **{topic: frozenset({'i.regiogroei.cloud'}) for topic in (
        'Rotterdam local', 'The Hague local', 'Groningen local',
        'Drenthe local', 'Overijssel local', 'Gelderland local',
        'Zeeland local')},
    'Netherlands news': frozenset({'images.nu.nl', 'media.nu.nl'}),
    'Health insurance': frozenset({'www.zorgwijzer.nl'}),
    'Dutch technology': frozenset({'tweakers.net'}),
    'Public transport': frozenset({'content.presspage.com',
                                   'nieuws.ns.nl'}),
}

# No reviewed image host yet: these use the app's native artwork.
for _topic in CHANNELS:
    IMAGE_HOSTS.setdefault(_topic, frozenset())


def image_allowed(url, topic):
    """True only for a structurally valid image URL on the channel's CDN."""
    if topic not in IMAGE_HOSTS or not feed_discovery.valid_image_url(url):
        return False
    parts = urlsplit(url)
    if (parts.hostname or '').casefold() not in IMAGE_HOSTS[topic]:
        return False
    # No explicit port (valid_image_url already limits it to 443), no
    # traversal segments; the wire schema pattern is at least as strict.
    return ':' not in parts.netloc and '..' not in parts.path.split('/')


def _declared_size(element):
    """(width, height) as ints or None, from width/height attributes."""
    sizes = []
    for name in ('width', 'height'):
        match = re.fullmatch(r'\s*(\d+)(?:px)?\s*',
                             element.get(name) or '', re.I)
        sizes.append(int(match[1]) if match else None)
    return sizes


def _tracking_pixel(sizes):
    # A declared dimension of 0-2px is a tracking pixel, not a thumbnail.
    return any(size is not None and size <= 2 for size in sizes)


_IMG_TAG = re.compile(r'<img\b[^>]*>', re.I)
_IMG_SRC = re.compile(r"""\bsrc\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))""", re.I)
_IMG_DIM = re.compile(r"""\b(width|height)\s*=\s*(?:"(\d+)(?:px)?"|'(\d+)(?:px)?'|(\d+)(?:px)?\b)""", re.I)


def _image_candidates(item, raw_html):
    """Thumbnail URL candidates in priority order: enclosure (image
    type), media:content, media:thumbnail, then <img src> in the
    content HTML. Yields (url, declared_sizes); validation and the
    channel allowlist decide which, if any, is usable."""
    buckets = ([], [], [], [])
    for element in item.iter():
        tag = element.tag.rsplit('}', 1)[-1].casefold() \
            if type(element.tag) is str else ''
        url = (element.get('url') or '').strip()
        if tag == 'enclosure' and url and \
                (element.get('type') or '').casefold().startswith('image/'):
            buckets[0].append((url, _declared_size(element)))
        elif tag == 'content' and url and (
                '}' in element.tag
                or (element.get('type') or '').casefold().startswith('image/')
                or (element.get('medium') or '').casefold() == 'image'):
            # media:content; a declared non-image type/medium disqualifies.
            media_type = (element.get('type') or '').casefold()
            medium = (element.get('medium') or '').casefold()
            if (not media_type or media_type.startswith('image/')) and \
                    (not medium or medium == 'image'):
                buckets[1].append((url, _declared_size(element)))
        elif tag == 'thumbnail' and url:
            buckets[2].append((url, _declared_size(element)))
        elif tag == 'img' and (element.get('src') or '').strip():
            buckets[3].append(((element.get('src') or '').strip(),
                               _declared_size(element)))
    for tag_match in _IMG_TAG.finditer(raw_html or ''):
        tag_text = tag_match.group(0)
        src = _IMG_SRC.search(tag_text)
        if not src:
            continue
        sizes = [None, None]
        for dim in _IMG_DIM.finditer(tag_text):
            value = next(g for g in dim.groups()[1:] if g is not None)
            sizes[0 if dim.group(1).casefold() == 'width' else 1] = int(value)
        buckets[3].append((html.unescape(
            next(g for g in src.groups() if g is not None)).strip(), sizes))
    for bucket in buckets:
        yield from bucket


def _thumbnail(item, topic, raw_html):
    """First usable thumbnail URL for the channel, or '' (omit).

    Feeds may carry relative or protocol-relative image URLs; resolve
    them against the channel's own feed origin first, then apply the
    same per-channel CDN allowlist — resolution never widens it.
    """
    endpoint = CHANNELS[topic][0]
    for url, sizes in _image_candidates(item, raw_html):
        if _tracking_pixel(sizes):
            continue
        resolved = urljoin(endpoint, url)
        if image_allowed(resolved, topic):
            return resolved
    return ''


def fetch(endpoint):
    require(endpoint in {v[0] for v in CHANNELS.values()} or
            any(endpoint.startswith(prefix) and
                allowed(endpoint, CHANNELS[topic][0])
                for topic, prefix in CHANNEL_METADATA_DATE_PREFIX.items()),
            'forbidden')
    # System TLS trust, no user curlrc, ambient credentials, cookies or proxy.
    response = subprocess.run(['/usr/bin/curl', '-q', '--fail', '--silent', '--compressed',
                               '--proto', '=https', '--noproxy', '*', '--max-time', '8',
                               '--max-filesize', str(MAX_BYTES),
                               '--user-agent', 'CocoFeed/1.0 (publisher RSS reader)',
                               '--write-out', '%{http_code}', endpoint],
                              capture_output=True, timeout=10, check=True, env={})
    if not response.stdout.endswith(b'200'):
        raise ValueError('unexpected publisher response')
    return response.stdout[:-3]


def allowed(url, endpoint):
    if not re.fullmatch(r'https://[A-Za-z0-9./_~?=&%-]{1,500}', url):
        return False
    parts = urlsplit(url)
    if parts.netloc != urlsplit(endpoint).netloc or '..' in parts.path or '%' in parts.path:
        return False
    topic = next((t for t, (feed, _name, _art) in CHANNELS.items()
                  if urlsplit(feed).netloc == parts.netloc), None)
    if topic is None:
        return False
    path, exact, query_pattern = CHANNEL_LINK_RULES[topic]
    if exact:
        if parts.path != path:
            return False
    elif not parts.path.startswith(path):
        return False
    if query_pattern is None:
        return not parts.query
    return bool(re.fullmatch(query_pattern, parts.query))


def _path_publication_date(url):
    match = re.match(r'/blog/(\d{4})/(\d{2})/(\d{2})/', urlsplit(url).path)
    return '%s-%s-%sT00:00:00+00:00' % match.groups() if match else ''


def publisher_date_ms(topic, url, proof):
    """Reparse the publisher's date datum; no updated or provider dates."""
    if type(proof) is not str or not re.fullmatch(r'[ -~]{1,90}', proof):
        return 0
    kind, _, value = proof.partition(' ')
    try:
        if kind == 'rss-pubdate':
            when = parsedate_to_datetime(value)
        elif kind == 'atom-published' or (
                kind == 'article-published-time' and topic in CHANNEL_METADATA_DATE_PREFIX
                and url.startswith(CHANNEL_METADATA_DATE_PREFIX[topic])) or (
                kind == 'publication-path' and topic in CHANNEL_PATH_DATE
                and value == _path_publication_date(url)):
            when = datetime.fromisoformat(value.replace('Z', '+00:00'))
        else:
            return 0
        return int(when.timestamp() * 1000) if when.tzinfo is not None else 0
    except (ValueError, OverflowError, TypeError):
        return 0


# Image tags run far past the shared cleaner's 200-character tag limit, and a
# caption or script is not article text.
_BLOCKS = re.compile(r'<(figure|figcaption|script|style)\b.*?</\1\s*>', re.I | re.S)
_TAGS = re.compile(r'<[^<>]{1,4000}>')
# Feed furniture around an article, never part of it.
_FURNITURE = re.compile(
    r'\s*(?:The post .{1,300}? (?:appeared )?first (?:appeared )?on .{1,80}$'
    r'|Do stories and artists like this matter to you\?.*$'
    r'|This article is from the .{1,80}? This is the RSS feed version\.'
    r'|^Click to expand Image .{1,300}?© \d{4} [^()]{1,120}(?=\()'
    r'|\[\s*(?:Read More|\.\.\.|…)\s*\]|(?:Read more|Continue reading|more)\s*(?:…|\.\.\.|→|»)$)\s*', re.I)


def _feed_text(raw, limit, title=''):
    """Plain article text, without the feed's own additions."""
    if type(raw) is str:
        raw = _TAGS.sub(' ', _BLOCKS.sub(' ', raw))
    text = _FURNITURE.sub(' ', discovery_adapter._clean(raw, limit)).strip()
    if title and text != title and text.endswith(title):
        text = re.sub(r'\s*(?:Read more|Continue reading)\s*$', '', text[:-len(title)], flags=re.I).rstrip()
    return text


def entries(topic, data, *, published_at=None):
    if len(data) > MAX_BYTES or b'\0' in data or re.search(br'<!DOCTYPE|<!ENTITY', data, re.I):
        raise ValueError('unsupported feed')
    endpoint, name, _ = CHANNELS[topic]
    # Only bounded UTF-8 after excluding DTDs, entities and NUL above.
    root = ET.fromstring(data.decode('utf-8-sig'))
    for item in (root.findall('./channel/item') or root.findall('{*}entry'))[:40]:
        link = item.find('{*}link')
        url = (link.get('href') or link.text or '').strip() if link is not None else ''
        if not allowed(url, endpoint):
            continue
        published = item.findtext('pubDate')
        original = item.findtext('{*}published')
        if published:
            date_proof = 'rss-pubdate ' + ' '.join(published.split())
        elif original:
            date_proof = 'atom-published ' + original.strip()
        elif topic in CHANNEL_PATH_DATE and (path_date := _path_publication_date(url)):
            # Midnight UTC on the publisher's date is deliberately conservative.
            date_proof = 'publication-path ' + path_date
        elif (topic in CHANNEL_METADATA_DATE_PREFIX and published_at is not None
              and (metadata_date := published_at(url))):
            date_proof = 'article-published-time ' + metadata_date.strip()
        else:
            continue  # Atom updated alone cannot establish publication.
        published_ms = publisher_date_ms(topic, url, date_proof)
        if not published_ms:
            continue
        title = discovery_adapter._clean(item.findtext('{*}title'), 161)
        # Body: first field carrying real substance. Some reviewed
        # feeds (AD, indebuurt shape) put only the headline in
        # content:encoded and the summary in description; taking the
        # first non-empty field discarded every item as body==title.
        raw_body, body = '', ''
        for raw in (item.findtext('{*}encoded'),
                    item.findtext('{*}content'),
                    item.findtext('description'),
                    item.findtext('{*}summary')):
            cleaned = _feed_text(raw, 1200, title)
            if len(cleaned) >= 40 and cleaned != title:
                raw_body, body = raw, cleaned
                break
            if cleaned and not body:
                raw_body, body = raw, cleaned
        if not title or len(title) > 160 or not body or body == title:
            continue
        if feed_recipe._ACTIVE.search(body) or feed_recipe._CREDENTIAL.search(body + title):
            continue
        # Summary: accumulate whole sentences up to the bound; a
        # single over-long first sentence (Synthtopia shape) is cut
        # at a word boundary with an honest ellipsis instead of
        # discarding the article.
        sentences = re.split(r'(?<=[.!?])\s+', body)
        summary = ''
        for sentence in sentences:
            candidate = (summary + ' ' + sentence).strip()
            if len(candidate) > 600:
                break
            summary = candidate
            # Enough facts for the writer to say what happened and to whom.
            if len(summary) >= 320:
                break
        if len(summary) < 40 and sentences and len(sentences[0]) > 600:
            cut = sentences[0][:340].rsplit(' ', 1)[0].rstrip(' ,;:')
            summary = cut + '…' if len(cut) >= 40 else ''
        if not 40 <= len(summary) <= 600 or not summary.endswith(
                ('.', '!', '?', '…')) or not feed_discovery.is_story(title, summary):
            continue
        terms = CHANNEL_TITLE_TERMS.get(topic)
        if terms and not re.search(
                r'\b(' + '|'.join(re.escape(t) for t in terms) + r')\b',
                title + ' ' + summary, re.I):
            continue
        row = discovery_adapter.PublisherEntry(
            title=title, snippet=summary, url=url, publisher=name,
            published_ms=published_ms, date_proof=date_proof)
        image_url = _thumbnail(item, topic, raw_body or '')
        if image_url:
            row['image_url'] = image_url
        yield row


def hero_images(topics, *, load=fetch):
    """Destination -> validated thumbnail URL for the given channels.

    Maintenance read for backfilling already-published posts: same
    fixed registry endpoints, same entries() parsing and per-channel
    CDN allowlist as collection, but no freshness, ranking or
    ingestion -- an article older than the news window still carries
    its thumbnail in the feed, and that is exactly the post that
    needs it. Destinations seen without a usable image map to "" so
    the caller can tell "feed has no picture" from "not in feed".
    The caller checks the publisher grant before calling this.
    Returns (images, failures) with failures as topic names.
    """
    require(type(topics) in (list, tuple) and 0 < len(topics) <= 14
            and all(t in CHANNELS for t in topics), 'forbidden')
    remaining = 2

    def published_at(url):
        # Same bounded metadata-date check collect() uses, so Atom
        # channels whose entries carry only 'updated' still parse.
        nonlocal remaining
        if not remaining or not any(
                url.startswith(prefix)
                for prefix in CHANNEL_METADATA_DATE_PREFIX.values()):
            return None
        remaining -= 1
        match = re.search(
            br'property="article:published_time"\s+content="([^"\s]{10,40})"',
            load(url))
        return match[1].decode('ascii') if match else None

    images, failures = {}, []
    for topic in topics:
        try:
            rows = list(entries(topic, load(CHANNELS[topic][0]),
                                published_at=published_at))
        except (ValueError, OSError, subprocess.SubprocessError,
                ET.ParseError):
            failures.append(topic)
            continue
        for row in rows:
            images[row['url']] = row.get('image_url') or ''
    return images, failures


# A geographic channel may be fetched because it covers the owner's area.
# Neither that choice nor the area name proves relevance of any one story.
_GEOGRAPHIC_TOPICS = frozenset(t for t, (_, _, art) in CHANNELS.items()
                              if art in ('local', 'news'))
_GEOGRAPHIC_LABELS = {label.casefold() for t in _GEOGRAPHIC_TOPICS
                      for label in (t, *CHANNEL_TAGS[t])}
_TOPICAL_KINDS = frozenset(('entity', 'project', 'interest', 'preference', 'goal'))


def _topical_matches(text, signals, interests, topic=''):
    places = (_GEOGRAPHIC_LABELS | {s.label.casefold() for s in signals if s.kind == 'place'}
              | {i.label.casefold() for i in interests if i.is_place})
    topical = tuple(s for s in signals if s.kind in _TOPICAL_KINDS
                    and s.label.casefold() not in places
                    and interest_profile.topical_match(text, s.label))
    weight, interest = interest_profile.match_interest(
        text, [i for i in interests if i.label.casefold() not in places])
    subject = CHANNEL_SUBJECT.get(topic)
    for learned in interests:
        if learned.phrases and learned.label == subject:
            return topical, learned.weight, learned
    return topical, weight, interest


def collect(store, grant, topics=None, *, load=fetch, require_verified=False):
    """Signal-selected channels are the only network allowlist. No auto-grants.

    ``topics`` is an explicit subscription supplied as host config;
    with ``topics=None`` the subscription stored against the grant
    (generation.set_publisher_subscription) is used when present.
    Either way the subscription is a floor, not a ceiling: channels
    auto-selected where owner signals extracted from
    synthesis-authorized local evidence match the registry tags are
    unioned in. The installed adapter still passes the original
    four-topic subscription, and treating it as a ceiling made the
    expanded registry unreachable live (yield iteration 2). There
    is no owner-specific default selection in
    code or config: either way nothing is fetched by default, no private
    term leaves the host (fetches are the fixed registry endpoints), and
    extracted signals also drive specificity assessment: an article
    matching a tracked interest is specific material on it, and only
    an article matching nothing the owner tracks is generic-capped.
    """
    from .generation_pipeline import collect_discovery
    require(topics is None or (type(topics) in (list, tuple)
            and 0 < len(topics) <= 14
            and all(type(t) is str for t in topics)
            and set(topics) <= CHANNELS.keys()), 'forbidden')
    scope = store.worker_scope()
    with store.host_operation(scope) as db:
        current, now = generation._context(db, store.current_scope(db))
        check_grant(db, current, grant, now)
        require(grant['adapter_id'] == 'web-discovery' and grant['provider_id'] == 'publisher-feeds', 'forbidden')
        taste = feedback.taste_profile(db, current, now_ms=now)
        past = feedback.past_post_texts(db)
        # Already-authorized evidence only: the same synthesis-grant
        # selection the lease uses. Web records never create signals.
        local = [e for e in generation._select_evidence(
            db, current, now, surface='feed',
            max_records=200, max_bytes=256 * 1024) if not e.get('web')]
        stored = generation.publisher_subscription(db, current, grant)
        learned = generation.learned_interests(db, now, taste)
    signals = specificity.extract_signals(local, now_ms=now)
    signals = signals + feed_semantics.derived_entity_signals(signals)
    if learned:
        # Subjects learned from the person's own history replace both the
        # installed default topics and words mined from single records.
        topics = None
        signals = [s for s in signals if s.kind not in _TOPICAL_KINDS]
    if topics is None and stored:
        # Explicit subscription stored in the grant's config; topics
        # outside the reviewed registry are dropped, never fetched.
        topics = tuple(t for t in stored if t in CHANNELS)
    # Subscription floor + signal-selected expansion, bounded fetch
    # surface: at most fourteen channels per edition.
    _s, interests, _t = generation.interest_basis(
        None, None, local, now, taste=taste, learned=learned)
    selected = select_channels(
        signals, evidence_texts=() if learned else [e.get('text') or '' for e in local],
        interests=interests)
    if learned:
        # Not every subject fits in one run, so they take turns.
        selected = interest_profile.spread(
            [(i.label, channel) for i in interest_profile.take_turns(interests, now)
             for channel in select_channels((), interests=[i])], lambda row: row[0])
        selected = [channel for _label, channel in selected]
    topics = tuple(dict.fromkeys(
        list(topics or ()) + list(selected)))[:14]
    if not topics:
        return dict(mode='local_only', queries=0, candidates=0,
                    rejected={}, counts=None, unavailable_sources=0)
    planning = feed_algorithm.TasteProfile(
        [feed_algorithm.TasteNode(topic, explicit=True,
         strength=0.8 + min(0.2, taste.match((topic,))), confidence=1.0)
         for topic in dict.fromkeys(topics)
         if taste.rejected_match((topic,)) < 0.5])
    profile = specificity.profile_from_signals(signals, planning)
    # Feedback taste nodes join too, so like/discuss history can make an
    # article specific; rejected nodes keep suppressing in search below.
    profile.nodes.extend(taste.nodes)
    # Unlike channel selection, admission must not use channel-derived labels.
    topical_interests = interests if learned else interest_profile.extract_interests(
        signals, taste, evidence_texts=[e.get('text') or '' for e in local])
    failures = []
    remaining = 2

    def published_at(url):
        # Atom updated alone cannot establish first publication. Only a
        # registry-declared metadata-date channel's own two most recent
        # article URLs qualify for a metadata check.
        nonlocal remaining
        if not remaining or not any(
                url.startswith(prefix)
                for prefix in CHANNEL_METADATA_DATE_PREFIX.values()):
            return None
        remaining -= 1
        match = re.search(br'property="article:published_time"\s+content="([^"\s]{10,40})"', load(url))
        return match[1].decode('ascii') if match else None

    def search(query, limit):
        topic = query.split(': ', 1)[-1]
        require(topic in topics, 'forbidden')
        with store.host_operation(scope) as db:
            current, observed = generation._context(db, store.current_scope(db))
            check_grant(db, current, grant, observed)
        try:
            rows = list(entries(topic, load(CHANNELS[topic][0]), published_at=published_at))
        except (ValueError, OSError, subprocess.SubprocessError, ET.ParseError):
            failures.append(topic)
            return []
        # Pool replenishment: stale and already-published rows are
        # dropped BEFORE the per-channel slice, so deeper fresh
        # entries backfill the slots. Slicing first (3/channel) meant
        # a channel whose newest items were already published or
        # past the freshness window contributed nothing even when
        # the feed held fresh unpublished articles below them --
        # the stale 6 / near_duplicate 5 / backfill-only funnel.
        # Near-duplicates carrying a thumbnail still pass: ingesting
        # one is how an already-published post gains its hero image
        # (collect_discovery's backfill rescue).
        window_ms = feed_discovery.FRESHNESS_HOURS["news"] * 3600000
        kept = []
        for row in rows:
            if taste.rejected_match((row['title'],)) >= 0.5:
                continue
            if now - row['published_ms'] > window_ms:
                continue
            if require_verified or topic in _GEOGRAPHIC_TOPICS:
                topical, _, interest = _topical_matches(
                    row['title'] + '\n' + row['snippet'], signals, topical_interests, topic)
                if not topical and interest is None:
                    continue
            if not row.get('image_url') and any(
                    feed_algorithm.similarity(
                        row['title'] + " " + row['snippet'], past_text)
                    >= 0.85 for past_text in past):
                continue
            kept.append(row)
        return kept[:limit]

    outcome = collect_discovery(
        store, grant, profile, search=search, past_posts=past, now_ms=now,
        # Every selected channel runs (up to fourteen fixed-endpoint
        # fetches); validation/rerank, not feed order, decides the
        # edition. Per-channel slice stays bounded so one prolific
        # feed cannot fill the pool.
        config=feed_discovery.DiscoveryConfig(
            max_queries=min(14, len(topics)), max_candidates=32,
            max_per_query=3 if learned else 8),
        signals=signals, broad_labels=tuple(topics),
        planning_profile=planning, interests=interests)
    outcome['unavailable_sources'] = len(failures)
    _persist_diagnostics(store, scope, outcome, now)
    return outcome


def _persist_diagnostics(store, scope, outcome, now):
    """Store per-candidate rejection reasons, bounded and pruned.

    Counts alone made an empty edition undiagnosable: the reasons were
    computed, then stripped before anything was stored. Rows carry
    only public publisher data (URL, headline, publisher) plus the
    fixed reason string; the table keeps the newest 200 rows.
    """
    rows = outcome.get('rejected_candidates') or []
    if not rows:
        return
    try:
        with store.host_operation(scope) as db:
            db.execute("""CREATE TABLE IF NOT EXISTS
                discovery_diagnostics(
                    id INTEGER PRIMARY KEY, observed_ms INTEGER NOT NULL,
                    url TEXT NOT NULL, headline TEXT NOT NULL,
                    publisher TEXT NOT NULL, reason TEXT NOT NULL)""")
            db.executemany(
                'INSERT INTO discovery_diagnostics'
                '(observed_ms,url,headline,publisher,reason)'
                ' VALUES(?,?,?,?,?)',
                [(now, r['url'][:500], r['headline'][:160],
                  r['publisher'][:80], r['reason'][:60]) for r in rows])
            db.execute("""DELETE FROM discovery_diagnostics WHERE id NOT IN
                (SELECT id FROM discovery_diagnostics
                 ORDER BY id DESC LIMIT 200)""")
    except Exception:
        # Diagnostics must never fail collection itself.
        return


def check_grant(db, scope, grant, now):
    live = generation._live_grant(db, scope, grant, now, ('discover', 'read', 'index', 'synthesize'))
    root = db.execute('SELECT kind FROM evidence_roots WHERE root_binding_id=? AND grant_id=? AND grant_revision=?',
                      (live['root_binding_id'], live['id'], live['revision'])).fetchone()
    require(root is not None and root[0] == 'web' and live['allowed_sensitivity'] == ['ordinary'], 'forbidden')


# Non-news discovery types keep their own block kind and noun
# through composition instead of being relabelled news.
_DISCOVERY_BLOCK_KINDS = {
    "news": "publisher_article",
    "opportunity": "opportunity",
    "official_notice": "official_notice",
    "release": "release",
    "event": "event",
    "programme": "programme",
    "forecast": "forecast",
}
_DISCOVERY_NOUNS = {
    "news": "article",
    "opportunity": "opportunity",
    "official_notice": "notice",
    "release": "release",
    "event": "event",
    "programme": "programme",
    "forecast": "forecast",
}
# Non-news discovery has no reviewed remote image source. Use the existing
# native artwork family, keyed by the discovery type instead.
_DISCOVERY_ARTWORK = {
    "opportunity": "briefcase",
    "official_notice": "document",
    "release": "newspaper",
    "event": "calendar",
    "programme": "clipboard",
    "forecast": "weather",
}

# Wire source_id shape (contracts/personalization/v1/schema.json): the
# block names the same evidence source the post cites in
# sources[].source_id, never the record id.
_SOURCE_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}\Z")
# A non-news destination has no fixed channel allowlist to recheck
# against, so composition reapplies the full structural provenance
# bound the wire schema and the client enforce: bounded HTTPS on a
# public dotted host, no credentials, port, fragment or whitespace.
# Anything looser would publish a link the client then drops (or,
# worse, one it should never have shown).
_DESTINATION = re.compile(
    r"https://[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}"
    r"(?:/[A-Za-z0-9/_~%+.,@()\-=&;:!$'*]*)?"
    r"(?:\?[A-Za-z0-9/_~%+.,@()\-=&;:!$'*]*)?\Z")


def _destination_allowed(url):
    """Composition-time destination revalidation for non-news types.

    Mirrors the news path's `allowed()` recheck: the stored record is
    not trusted to still satisfy today's rules, so the URL is
    revalidated here, at composition, not only at ingestion.
    `validate_candidate` (called by the caller) additionally rejects
    private-network hosts, stale dates and injected text.
    """
    return (type(url) is str and len(url) <= 512
            and _DESTINATION.fullmatch(url) is not None)


def article_items(plan, now, signals=None, interests=None, *, include_why_change=True, require_verified=False):
    """Rebuild citations from leased records, not from model output.

    Why-text and specificity metadata are generated here from the owner
    signals matched by the article text (extracted from the leased local
    evidence when not supplied): a matched entity/place/project/deadline
    is named with the publisher and freshness; a generic article says
    plainly that only the followed topic matched, and is flagged so
    ranking caps it at one per edition.

    Task 5.5: non-news discovery types (opportunity, official notice,
    release, event, programme, forecast) keep their actual type through
    composition instead of being relabelled news or discarded. News keeps
    its fixed-channel artwork and link allowlist; other types get native
    artwork and the same composition-time destination/provenance revalidation
    (_destination_allowed + validate_candidate), never trust in the
    stored record alone.
    """
    if signals is None:
        signals = specificity.extract_signals(
            [e for e in plan.evidence if not e.get('web')], now_ms=now)
        signals = signals + feed_semantics.derived_entity_signals(signals)
    # A personal signal may drive specificity/why only when
    # its evidence record is in this lease, so it can be cited as a
    # dependency below. An unleased/withdrawn signal is dropped here
    # and the item is safely recomposed without it (generic why),
    # never explained by evidence the post does not depend on.
    leased_personal = {(e.get('record_id'), e.get('revision'))
                       for e in plan.evidence if not e.get('web')}
    signals = [s for s in signals
               if tuple(getattr(s, 'evidence', ()) or ())
               in leased_personal]
    from .coco_worker import Denied, timestamp_ms
    learned = [i for i in interests or () if i.phrases]
    if learned:
        signals = [s for s in signals if s.kind not in _TOPICAL_KINDS]
    article_interests = learned if learned and require_verified else \
        interests if interests is not None and not require_verified else \
        interest_profile.extract_interests(signals)
    for record in plan.evidence:
        if not record.get('web'):
            continue
        category = record['category']
        block_kind = _DISCOVERY_BLOCK_KINDS.get(category)
        if block_kind is None:
            continue
        title, _, rest = record['text'].partition('\n\n')
        summary, _, provenance = rest.rpartition('\n\nSource: ')
        publisher, _, link = provenance.partition(' — ')
        # "Published:" normally; "Updated:" when trusted-outlet
        # dating found only a modified date (honest label, same
        # source_time check below either way).
        url, sep, date = link.partition('\nPublished: ')
        date_kind = 'published'
        if not sep:
            url, sep, date = link.partition('\nUpdated: ')
            date_kind = 'modified'
        # Optional thumbnail line written by collect_discovery. Records
        # ingested before thumbnails have no Image line and parse as
        # before; a malformed or off-allowlist image is omitted, never
        # a reason to drop the article itself.
        date, _, image_url = date.partition('\nImage: ')
        date, _, date_proof = date.partition('\nDate proof: ')
        if not date or date != record['source_time'] or not summary or len(title) > 160:
            continue
        try:
            published_ms = timestamp_ms(date)
        except Denied:
            continue
        # The block title is the publisher and its source_id must be a
        # wire-valid source name; either failing drops the item here
        # instead of failing schema validation for the whole post.
        if not publisher or len(publisher) > 160 or \
                not _SOURCE_ID.fullmatch(record.get('source_id') or ''):
            continue
        # Only fixed, reviewed RSS channels can supply remote images.
        topic = ''
        if category == 'news':
            source = next(((t, a) for t, (endpoint, name, a) in CHANNELS.items()
                           if name == publisher and allowed(url, endpoint)), None)
            if not source:
                continue
            topic, art = source
            # Normalize emitted artwork without changing channel relevance labels.
            art = {"local": "globe", "news": "newspaper", "transport": "travel"}.get(art, art)
            if (require_verified or date_proof) and (
                    date_kind != 'published' or publisher_date_ms(topic, url, date_proof) != published_ms):
                continue
            # Revalidate against this channel's CDN allowlist at composition
            # time, not just at ingestion: the stored record is not trusted
            # to still satisfy today's allowlist.
            image_url = image_url if image_allowed(image_url, topic) else ''
        else:
            # No channel allowlist exists for web-search types, so
            # revalidate the destination structurally at composition
            # time, exactly as news revalidates against its channel
            # rules above. There is no reviewed image CDN for these types,
            # so a stored Image line is dropped in favor of native artwork.
            if not _destination_allowed(url):
                continue
            image_url = ''
            art = _DISCOVERY_ARTWORK[category]
        # Records stored before this rule are screened here.
        if topic and require_verified and not feed_discovery.is_story(title, summary):
            continue
        candidate = feed_discovery.DiscoveryCandidate(
            title, summary, url, publisher, published_ms,
            category=category, image_url=image_url,
            date_kind=date_kind)
        if (feed_discovery.validate_candidate(candidate, now_ms=now) or
                feed_recipe._ACTIVE.search(title + ' ' + summary) or
                feed_recipe._CREDENTIAL.search(title + ' ' + summary)):
            continue
        block = dict(kind=block_kind, title=publisher,
                     subtitle=date[:10], destination=url,
                     source_id=record['source_id'])
        if image_url:
            block['imageURL'] = image_url
        text = title + '\n' + summary
        if topic:
            topical, weight, interest = _topical_matches(text, signals, article_interests, topic)
            if not topical and interest is None and (require_verified or topic in _GEOGRAPHIC_TOPICS):
                continue
            matched_signals = topical + tuple(s for s in signals if s.kind not in _TOPICAL_KINDS) \
                if topical or interest is not None else ()
            assessed = specificity.assess(text, matched_signals, now_ms=now)
        else:
            assessed = specificity.assess(text, signals, now_ms=now)
            weight, interest = interest_profile.match_interest(text, article_interests)
        # A learned subject has no record to cite, so it may explain the
        # match but adds no personal source below.
        if interest is not None and (interest.phrases or (
                interest.evidence and tuple(interest.evidence[0]) in leased_personal)) and \
                not any(m.label == interest.label
                        for m in assessed['matched']):
            assessed = dict(
                assessed,
                matched=assessed['matched'] + (interest.signal(),),
                generic=False,
                interest_match=max(assessed.get('interest_match', 0.0),
                                   weight),
                specificity=max(assessed['specificity'], weight))
        age_hours = max(0.0, (now - published_ms) / 3600000.0)
        if assessed['generic'] and feed_discovery.generic_stale(age_hours):
            # Generic + stale never fills an edition (a 37-day-old
            # generic speech published as filler live). Interest-
            # matched standing material keeps its labelled window;
            # an empty slot beats generic filler.
            continue
        noun = _DISCOVERY_NOUNS[category]
        # News ties the review to the followed channel; other types phrase it
        # around what the item itself changes, since there is no channel topic.
        objective = ('Explain what this %s %s changes for my %s work. '
                     'Separate confirmed facts from suggestions.'
                     % (publisher, noun, topic.lower())) if topic else \
            ('Explain what this %s %s changes for you. '
             'Separate confirmed facts from suggestions.' % (publisher, noun))
        # The action follows the situation, never a blanket review.
        suggested = feed_recipe.suggest_action(category, assessed['matched'])
        action = (dict(kind=suggested["kind"], label=suggested["label"],
                       objective=objective) if suggested else None)
        # Plan 6.4 + 7.3: validate the explanation at composition and
        # cite every personal record behind it, not only the publisher
        # record. Withdrawal of a cited personal record therefore
        # retracts this post through the ordinary cited-record path,
        # and offline eligibility (all cited records) accounts for it.
        # The block destination stays the publisher's (source_id above).
        why_change = title if include_why_change else ""
        why = specificity.validate_why(
            specificity.build_why(
                assessed['matched'], publisher=publisher, topic=topic,
                age_hours=age_hours, now_ms=now, change=why_change,
                date_kind=date_kind),
            assessed['matched'], publisher=publisher, topic=topic,
            age_hours=age_hours, now_ms=now, change=why_change)
        if not why:
            continue
        sources = [dict(id=record['record_id'], revision=record['revision'])]
        for signal in assessed['matched']:
            if not signal.evidence:
                continue
            dep = dict(id=signal.evidence[0], revision=signal.evidence[1])
            if dep not in sources:
                sources.append(dep)
        # Personal relevance and its grant-bound citations belong in the
        # disclosure, never in the public editorial body.
        yield dict(semanticSubject=title, semanticUpdate=summary, category=category,
                   title=title, bodyMarkdown=summary, publisher=publisher, artwork=art,
                   why=why,
                   _specificity=assessed['specificity'],
                   _entity_match=assessed['entity_match'],
                   _local_relevance=assessed['local_relevance'],
                   _deadline_proximity=assessed['deadline_proximity'],
                   _personal_impact=assessed['personal_impact'],
                   _generic_publisher=assessed['generic'],
                   _interest_match=assessed.get('interest_match', 0.0),
                   _interest_label=next(
                       (m.label for m in assessed['matched']
                        if m.kind in ('interest', 'preference')), ''),
                   _matched=assessed['matched'],
                   _age_hours=age_hours,
                   sources=sources, previews=[],
                   blocks=[block],
                   action=action)
