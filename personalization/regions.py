"""Where this host is, as reviewed data: outlets, query wording, time zone.

Nothing here describes an owner. The region is the country of the host's own
time zone, or COCO_FEED_REGION (an ISO country code, or "none") when set. A
region without a pack uses the international defaults, so a new country works
before anyone writes a pack for it. Adding a country is adding a Region row,
plus trusted_dating rows for the outlets it names.
"""
from dataclasses import dataclass
import os
import re
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

_ZONEINFO = "/usr/share/zoneinfo"


@dataclass(frozen=True)
class Region:
    # Topic keywords -> outlets to scope that topic to.
    bundles: tuple = ()
    # Outlets for any other topic, and for place-only discovery.
    default: tuple = ()
    local: tuple = ()
    # Extra reviewed outlets a query may name.
    sites: tuple = ()
    # Local-language query forms. Each takes a topic (and a place where named).
    news: str = ""
    decision: str = ""
    developments: str = ""
    topic_in_place: str = ""
    place: str = ""


INTERNATIONAL = Region(
    bundles=(
        (("swift", "ios", "xcode", "swiftui", "apple", "iphone", "macos"),
         ("developer.apple.com", "avanderlee.com", "9to5mac.com")),
        (("music", "synth", "daw", "ableton", "logic pro", "midi", "plugin"),
         ("cdm.link", "musicradar.com", "synthtopia.com")),
        (("home assistant", "smart home", "zigbee", "homekit"),
         ("home-assistant.io", "theverge.com")),
    ),
    default=("bbc.com", "theguardian.com", "apnews.com"),
    local=(),
    sites=("swift.org", "appleinsider.com", "djmag.com"),
    news="{topic} events activities news",
    decision="{topic} options comparison and guide",
    developments="latest developments: {topic}",
)

REGIONS = {
    "NL": Region(
        bundles=(
            (("zorg", "tandarts", "verzekering", "premie", "gezondheid",
              "health insurance", "dental"),
             ("zorgwijzer.nl", "consumentenbond.nl", "rijksoverheid.nl")),
            (("muziek",), ("cdm.link", "musicradar.com", "synthtopia.com")),
            (("home assistant", "smart home", "zigbee", "homekit"),
             ("home-assistant.io", "tweakers.net")),
            (("trein", "openbaar vervoer", "dienstregeling", "station"),
             ("ns.nl", "nu.nl", "rijksoverheid.nl")),
            (("werk", "vacature", "baan", "job", "career"),
             ("werk.nl", "uwv.nl", "rijksoverheid.nl")),
        ),
        default=("nos.nl", "nu.nl", "rijksoverheid.nl"),
        local=("indebuurt.nl", "ad.nl", "nu.nl"),
        sites=("overheid.nl", "rtl.nl", "nibud.nl", "independer.nl",
               "thuisarts.nl", "anwb.nl", "knmi.nl", "rivm.nl", "unive.nl",
               "vgz.nl", "vgzbewuzt.nl", "cz.nl", "zilverenkruis.nl",
               "menzis.nl", "knmt.nl"),
        news="{topic} evenementen activiteiten nieuws Nederland",
        decision="{topic} vergelijken advies Nederland",
        developments="laatste ontwikkelingen: {topic}",
        topic_in_place="{topic} groepen organisaties evenementen in {place}",
        place="evenementen activiteiten groepen in {place}",
    ),
}


def _sites(region):
    return {site for _words, sites in region.bundles for site in sites} | set(
        region.default + region.local + region.sites)


# Every outlet any pack may name: the only site: tokens a query may carry.
QUERY_SITES = frozenset().union(
    *(_sites(region) for region in (INTERNATIONAL, *REGIONS.values())))


def timezone_name():
    """The host's IANA time zone name, or "UTC" when it cannot be read."""
    for name in (os.environ.get("TZ", "").lstrip(":"),
                 os.path.realpath("/etc/localtime").rpartition("zoneinfo/")[2]):
        try:
            if name and not name.startswith("/"):
                ZoneInfo(name)
                return name
        except (ValueError, ZoneInfoNotFoundError, OSError):
            continue
    return "UTC"


def _country(zone):
    try:
        with open(os.path.join(_ZONEINFO, "zone.tab"), encoding="utf-8") as table:
            for line in table:
                columns = line.rstrip("\n").split("\t")
                if not line.startswith("#") and len(columns) > 2 \
                        and columns[2] == zone:
                    return columns[0]
    except OSError:
        pass
    return ""


def code():
    """The host's ISO country code, or "" when unknown or turned off."""
    chosen = os.environ.get("COCO_FEED_REGION", "").strip().upper()
    if chosen:
        return chosen if re.fullmatch(r"[A-Z]{2}", chosen) else ""
    return _country(timezone_name())


def current():
    """This host's pack, or None when its country has none."""
    return REGIONS.get(code())
