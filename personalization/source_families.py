"""Source families: discovery source taxonomy + dynamic selection.

Describes, for each family, the preferred source types. Nothing here is
fetched by default: the families that surface are selected dynamically from
the owner's planned discovery intentions (their ``source_types``), never from
a hardcoded personal-interest default. ``FAMILY_TAGS`` exists for the
signal-driven selection path (reused via ``specificity.select_registry``) when
no intention declares a family, e.g. a fixed-endpoint publisher collector
planning from subscribed topics.

Pure and deterministic: no I/O, no fetch, no network allowlist beyond the
descriptive registry below. The actual per-family endpoints stay a host
configuration concern; this module fixes the vocabulary and the selection.
"""

from __future__ import annotations

# Family -> preferred source types. Data, not personality: the same registry
# serves any owner; what surfaces is decided by that owner's context.
SOURCE_FAMILIES = {
    "development": "Official platform documentation, release notes and technical announcements",
    "ai": "Official provider announcements, pricing pages and model documentation",
    "open_source": "Project releases, maintainers' programmes and official repositories",
    "dutch_government": "National government, implementing agencies and official publications",
    "local_government": "Municipal announcements and local service providers",
    "employment": "Employer vacancy pages and verified recruitment listings",
    "transport": "Local transport operators and official service announcements",
    "weather": "Structured forecasts with valid timestamps",
    "events": "Official venues and organizers",
    "music_production": "Manufacturers, developers and reputable specialist publications",
    "home_automation": "Official integrations, project releases and documented capabilities",
    "consumer_services": "Provider announcements, official tariff documents and supported product changes",
}

FAMILY_NAMES = tuple(SOURCE_FAMILIES)

# family -> topic tags for signal-driven selection. A family stays unselected
# for any owner whose signals do not match its tags.
FAMILY_TAGS = {
    "development": ("development", "release notes", "api", "sdk", "framework",
                    "ios", "swift", "xcode"),
    "ai": ("ai", "artificial intelligence", "llm", "machine learning", "model"),
    "open_source": ("open source", "oss", "repository", "library", "package",
                    "github"),
    "dutch_government": ("belastingdienst", "toeslagen", "rijksoverheid",
                         "government"),
    "local_government": ("gemeente", "municipality", "city council"),
    "employment": ("job", "vacancy", "vacature", "employment", "career",
                   "hiring"),
    "transport": ("transport", "train", "tram", "bus", "public transit", "ns"),
    "weather": ("weather", "forecast", "weer", "rain", "temperature"),
    "events": ("event", "concert", "festival", "conference", "meetup"),
    "music_production": ("music production", "daw", "plugin", "synth",
                         "mixing", "mastering"),
    "home_automation": ("home assistant", "smart home", "zigbee", "homekit",
                        "esphome"),
    "consumer_services": ("tariff", "subscription", "provider", "pricing",
                          "service change"),
}


def select_families(intentions):
    """Source families selected by the owner's planned intentions.

    Aggregates each intention's declared ``source_types`` in plan order,
    dropping duplicates and unknown names. Returns () when nothing is planned,
    so no family is fetched by default.
    """
    seen, families = set(), []
    for intention in intentions:
        for family in getattr(intention, "source_types", ()) or ():
            if family in SOURCE_FAMILIES and family not in seen:
                seen.add(family)
                families.append(family)
    return tuple(families)
