"""Trusted-outlet publication dating: bounded page fetch, metadata only.

Why this exists: the configured web-search backend returns no
publication dates and its extract strips structured metadata, so every
generic discovery candidate would die as ``missing_date``. This module
fixes that for safe URLs from trusted outlets, and nothing more: for a candidate whose only defect is a missing
date, and whose URL is on the reviewed allowlist below, fetch the
page head under hard bounds and read its structured publication
metadata (JSON-LD, meta tags, <time> elements). The fetched content
is data, never instructions: only two integers (published/modified
epoch ms) ever leave this module. Page text is never returned,
stored, summarised or shown to a model.

Default deny, fail closed, at every step:

- Allowlist: ``TRUSTED_OUTLETS`` is reviewed registry data (international
  news and topic outlets, plus the official, news and consumer bodies
  of each regional pack in personalization/regions.py). Each row allows only its exact hosts (apex and www by default).
  Adding an outlet is adding a reviewed row; nothing is inferred
  from search results, page content or the owner. A non-allowlisted
  URL is never fetched and its candidate stays undated/rejected.
- HTTPS only, port 443 only, no credentials in the URL, no IP
  literals, ASCII hostnames only. Redirects (max 3) are followed
  manually and every hop is re-validated against the allowlist;
  a redirect off-allowlist or down to http ends the fetch.
- SSRF: the hostname is resolved once per hop, EVERY resolved
  address must be a globally routable public IP (any private,
  loopback, link-local, CGNAT, reserved or multicast answer denies
  the fetch), and the TCP connection is pinned to a validated
  address -- DNS is never consulted a second time, so rebinding
  between check and connect has no window. The fetch itself is
  system curl (the publisher_feeds egress shape: -q, empty env,
  https-only, no cookies, OS TLS trust -- some government
  chains verify there, not in every Python root bundle), with
  --resolve pinning the validated address while curl verifies
  the certificate for the original hostname.
- Bounds: one total deadline per fetch, a hard cap on bytes read
  (metadata lives in the head; reading stops at the cap), HTML
  content types only, no cookies, no credentials, no referer, no
  proxy environment, identity/gzip encoding only with bounded
  decompression.
- Metadata only: explicit publication metadata for the document itself.
  Creation, modification, HTTP headers and bare time elements cannot
  establish when the item was published.
"""
from dataclasses import dataclass
from html.parser import HTMLParser
import ipaddress
import json
import os
import re
import select
import socket
import subprocess
import time
from urllib.parse import unquote, urljoin, urlsplit

from .discovery_adapter import _date_value_ms
from personalization.feed_discovery import non_item_page

MAX_BYTES = 512 * 1024          # bytes read per page, head metadata only
MAX_REDIRECTS = 3
DEADLINE_SECONDS = 8.0
MAX_URL = 2048
_USER_AGENT = "CocoFeed/1.0 (trusted-outlet publication-date check)"
# Publication timestamps must be plausible and not in the future.
_MIN_MS = 946684800000          # 2000-01-01 UTC

@dataclass(frozen=True)
class Outlet:
    """One reviewed allowlist row.

    ``hosts`` is an exact set, defaulting to the apex and www.
    ``kind`` is registry classification; it grants nothing.
    """
    domain: str
    label: str
    kind: str
    hosts: tuple = ()


# Reviewed registry. The same list serves any owner; no row encodes an
# owner's circumstances.
# Extension rule: a new row needs an identifiable publisher with
# editorial/official accountability and structured date metadata;
# user-content hosts, aggregators and URL shorteners never qualify.
TRUSTED_OUTLETS = (
    # International news.
    Outlet("bbc.com", "BBC", "news", hosts=("www.bbc.com", "bbc.com")),
    Outlet("theguardian.com", "The Guardian", "news"),
    Outlet("apnews.com", "Associated Press", "news"),
    # Netherlands: municipality and province.
    Outlet("utrecht.nl", "Gemeente Utrecht", "municipality"),
    Outlet("provincie-utrecht.nl", "Provincie Utrecht", "government"),
    # National government and official bodies.
    Outlet("rijksoverheid.nl", "Rijksoverheid", "government"),
    Outlet("government.nl", "Government of the Netherlands", "government"),
    Outlet("overheid.nl", "Overheid.nl", "government"),
    Outlet("belastingdienst.nl", "Belastingdienst", "government"),
    Outlet("toeslagen.nl", "Dienst Toeslagen", "government"),
    Outlet("uwv.nl", "UWV", "government"),
    Outlet("werk.nl", "Werk.nl", "government"),
    Outlet("svb.nl", "SVB", "government"),
    Outlet("duo.nl", "DUO", "government"),
    Outlet("hetcak.nl", "CAK", "government"),
    Outlet("ind.nl", "IND", "government"),
    Outlet("rivm.nl", "RIVM", "government"),
    Outlet("knmi.nl", "KNMI", "government"),
    Outlet("cbs.nl", "CBS", "government"),
    Outlet("cpb.nl", "CPB", "government"),
    Outlet("dnb.nl", "De Nederlandsche Bank", "government"),
    Outlet("acm.nl", "ACM", "government"),
    Outlet("politie.nl", "Politie", "government"),
    Outlet("brandweer.nl", "Brandweer", "government"),
    Outlet("rechtspraak.nl", "Rechtspraak", "government"),
    Outlet("juridischloket.nl", "Het Juridisch Loket", "government"),
    Outlet("huurcommissie.nl", "Huurcommissie", "government"),
    Outlet("rijkswaterstaat.nl", "Rijkswaterstaat", "government"),
    Outlet("zorginstituutnederland.nl", "Zorginstituut Nederland",
           "government"),
    Outlet("nza.nl", "Nederlandse Zorgautoriteit", "government"),
    # Reputable Dutch news (national, regional, public broadcasters).
    Outlet("nos.nl", "NOS", "news"),
    Outlet("nieuwsuur.nl", "Nieuwsuur", "news"),
    Outlet("nu.nl", "NU.nl", "news"),
    Outlet("rtl.nl", "RTL Nieuws", "news"),
    Outlet("ad.nl", "AD", "news"),
    Outlet("telegraaf.nl", "De Telegraaf", "news"),
    Outlet("volkskrant.nl", "de Volkskrant", "news"),
    Outlet("nrc.nl", "NRC", "news"),
    Outlet("trouw.nl", "Trouw", "news"),
    Outlet("parool.nl", "Het Parool", "news"),
    Outlet("fd.nl", "Het Financieele Dagblad", "news"),
    Outlet("bnr.nl", "BNR Nieuwsradio", "news"),
    Outlet("hartvannederland.nl", "Hart van Nederland", "news"),
    Outlet("metronieuws.nl", "Metro", "news"),
    Outlet("rtvutrecht.nl", "RTV Utrecht", "news"),
    Outlet("duic.nl", "DUIC", "news"),
    Outlet("indebuurt.nl", "indebuurt", "news"),
    Outlet("anp.nl", "ANP", "news"),
    Outlet("avrotros.nl", "AVROTROS", "news",
           hosts=("eenvandaag.avrotros.nl", "www.avrotros.nl",
                  "avrotros.nl")),
    Outlet("kro-ncrv.nl", "KRO-NCRV", "news",
           hosts=("pointer.kro-ncrv.nl", "www.kro-ncrv.nl",
                  "kro-ncrv.nl")),
    Outlet("bnnvara.nl", "BNNVARA", "news"),
    Outlet("human.nl", "HUMAN", "news"),
    Outlet("omroepmax.nl", "Omroep MAX", "news"),
    # Major Dutch health insurers.
    Outlet("unive.nl", "Univé", "insurer"),
    Outlet("vgz.nl", "VGZ", "insurer"),
    Outlet("vgzbewuzt.nl", "VGZbewuzt", "insurer"),
    Outlet("cz.nl", "CZ", "insurer"),
    Outlet("zilverenkruis.nl", "Zilveren Kruis", "insurer"),
    Outlet("menzis.nl", "Menzis", "insurer"),
    Outlet("onvz.nl", "ONVZ", "insurer"),
    Outlet("zorgenzekerheid.nl", "Zorg en Zekerheid", "insurer"),
    Outlet("ditzo.nl", "Ditzo", "insurer"),
    Outlet("fbto.nl", "FBTO", "insurer"),
    Outlet("interpolis.nl", "Interpolis", "insurer"),
    Outlet("deamersfoortse.nl", "De Amersfoortse", "insurer"),
    Outlet("asr.nl", "a.s.r.", "insurer"),
    Outlet("nn.nl", "Nationale-Nederlanden", "insurer"),
    Outlet("achmea.nl", "Achmea", "insurer"),
    Outlet("salland.nl", "Salland Zorgverzekeringen", "insurer"),
    Outlet("zorgdirect.nl", "ZorgDirect", "insurer"),
    # Official consumer / health / transport information.
    Outlet("consumentenbond.nl", "Consumentenbond", "consumer"),
    Outlet("nibud.nl", "Nibud", "consumer"),
    Outlet("wijzeringeldzaken.nl", "Wijzer in geldzaken", "consumer"),
    Outlet("independer.nl", "Independer", "consumer"),
    Outlet("zorgwijzer.nl", "Zorgwijzer", "consumer"),
    Outlet("thuisarts.nl", "Thuisarts.nl", "health"),
    Outlet("apotheek.nl", "Apotheek.nl", "health"),
    Outlet("ns.nl", "NS", "transport"),
    Outlet("prorail.nl", "ProRail", "transport"),
    Outlet("9292.nl", "9292", "transport"),
    Outlet("anwb.nl", "ANWB", "transport"),
    Outlet("buienradar.nl", "Buienradar", "weather"),
    # Topic outlets the publisher registry and site-scoped queries
    # land on. Same rule as every row: identifiable publisher with
    # editorial accountability and structured date metadata; no
    # user-content hosts, aggregators or shorteners.
    Outlet("cdm.link", "CDM", "news"),
    Outlet("synthtopia.com", "Synthtopia", "news"),
    Outlet("musicradar.com", "MusicRadar", "news"),
    Outlet("djmag.com", "DJ Mag", "news"),
    Outlet("avanderlee.com", "SwiftLee", "news"),
    Outlet("9to5mac.com", "9to5Mac", "news"),
    Outlet("appleinsider.com", "AppleInsider", "news"),
    Outlet("cultofmac.com", "Cult of Mac", "news"),
    Outlet("swift.org", "Swift.org", "technology"),
    Outlet("developer.apple.com", "Apple Developer", "technology",
           hosts=("developer.apple.com",)),
    Outlet("home-assistant.io", "Home Assistant", "technology"),
    Outlet("tweakers.net", "Tweakers", "news"),
    Outlet("theverge.com", "The Verge", "news"),
    Outlet("knmt.nl", "KNMT", "health"),
    Outlet("umcutrecht.nl", "UMC Utrecht", "health"),
    Outlet("uu.nl", "Universiteit Utrecht", "education"),
)

_HOST_LABEL = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\Z")


def _valid_host(host):
    if not host or len(host) > 253 or host.endswith(".") \
            or "." not in host or not host.isascii():
        return False
    try:
        ipaddress.ip_address(host)
        return False            # IP literals never match an outlet
    except ValueError:
        pass
    return all(_HOST_LABEL.match(label) for label in host.split("."))


def outlet_for_host(host):
    """The allowlist row for a hostname, or None (default deny)."""
    host = (host or "").casefold()
    if not _valid_host(host):
        return None
    for outlet in TRUSTED_OUTLETS:
        if host in (outlet.hosts or (outlet.domain, "www." + outlet.domain)):
            return outlet
    return None


def _parse_url(url):
    """(parts, outlet) for a fetchable trusted URL, else (None, None)."""
    if type(url) is not str or not url or len(url) > MAX_URL:
        return None, None
    if any(ord(ch) <= 0x20 or ord(ch) == 0x7f or ch in '<>\\"'
           for ch in url):
        return None, None
    try:
        parts = urlsplit(url)
        port = parts.port
    except ValueError:
        return None, None
    if (parts.scheme != "https" or not parts.netloc or parts.username is not None
            or parts.password is not None or port not in (None, 443)
            or parts.query or parts.fragment):
        return None, None
    path = unquote(parts.path)
    if (path.count("/") != parts.path.count("/") or "%" in path
            or "\\" in path or ";" in path or "//" in path
            or any(part in (".", "..") for part in path.split("/"))):
        return None, None
    outlet = outlet_for_host(parts.hostname or "")
    if outlet is None:
        return None, None
    return parts, outlet


def is_trusted_url(url):
    """True only for an https URL on the reviewed allowlist."""
    return _parse_url(url)[1] is not None


@dataclass(frozen=True)
class DatingResult:
    """The only thing a fetch may return: dates, never page content."""
    published_ms: int = 0
    modified_ms: int = 0
    final_url: str = ""
    outlet: str = ""
    reason: str = ""            # failure reason; "" on success

    def date(self, now_ms, category=""):
        """Only a verified publication can establish freshness."""
        return ((self.published_ms, "published")
                if not self.reason and _sane(self.published_ms, now_ms) else (0, ""))


def _sane(ms, now_ms):
    return type(ms) is int and _MIN_MS <= ms <= now_ms


# --- metadata extraction (pure; page text in, integers out) -----------

_PUBLISHED_META = ("article:published_time", "og:article:published_time",
                   "parsely-pub-date", "sailthru.date", "pubdate",
                   "publishdate", "datepublished", "dc.date.issued",
                   "dcterms.issued")
_MODIFIED_META = ("article:modified_time", "og:article:modified_time",
                  "dcterms.modified", "dc.date.modified",
                  "last-modified", "revised")


class _MetadataParser(HTMLParser):
    """Collects meta/time/JSON-LD metadata; body text is discarded."""

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.meta = []          # (key, content) in document order
        self.times = []         # (datetime, itemprop)
        self.ld_json = []       # raw JSON-LD blocks, capped
        self._in_ld = False
        self._ld_buf = []
        self._ld_total = 0
        self._in_body = False

    def handle_starttag(self, tag, attrs):
        attr = {k.casefold(): (v or "") for k, v in attrs}
        if tag == "body":
            self._in_body = True
        elif tag == "meta" and not self._in_body:
            key = (attr.get("property") or attr.get("name")
                   or attr.get("itemprop") or "").strip().casefold()
            content = attr.get("content", "").strip()
            if key and content and len(content) <= 128:
                self.meta.append((key, content))
        elif tag == "time" and attr.get("datetime"):
            self.times.append((attr["datetime"].strip()[:64],
                               attr.get("itemprop", "").casefold()))
        elif tag == "script" and not self._in_body and attr.get("type", "").strip() \
                .casefold() == "application/ld+json":
            self._in_ld = True
            self._ld_buf = []

    def handle_endtag(self, tag):
        if tag == "script" and self._in_ld:
            self._in_ld = False
            block = "".join(self._ld_buf)[:131072]
            if block and self._ld_total < 262144:
                self.ld_json.append(block)
                self._ld_total += len(block)
            self._ld_buf = []

    def handle_data(self, data):
        # Only JSON-LD script data is retained, and only to parse its
        # date fields; all other page text is dropped on the floor.
        if self._in_ld and sum(len(c) for c in self._ld_buf) < 131072:
            self._ld_buf.append(data)


_ITEM_TYPES = frozenset((
    "article", "newsarticle", "blogposting", "report", "techarticle",
    "scholarlyarticle", "event", "jobposting", "softwareapplication",
    "governmentservice", "socialevent", "musicevent", "educationevent",
))
_INDEX_TYPES = {"collectionpage", "searchresultspage", "itemlist"}


def _schema_types(node):
    values = node.get("@type", ())
    values = (values,) if isinstance(values, str) else values
    if not isinstance(values, (tuple, list)):
        return set()
    return {value.rsplit("/", 1)[-1].casefold() for value in values
            if type(value) is str}


def _same_item(identity, page_url):
    if type(identity) is not str or not identity:
        return True
    try:
        candidate = urlsplit(urljoin(page_url, identity))
        page = urlsplit(page_url)
    except ValueError:
        return False
    return (candidate.scheme == "https" and not candidate.query
            and candidate.username is None and candidate.password is None
            and outlet_for_host(candidate.hostname) == outlet_for_host(page.hostname)
            and candidate.path.rstrip("/") == page.path.rstrip("/"))


def _ld_dates(blocks, page_url=""):
    """Dates on primary structured items, not nested/link-list dates."""
    published, modified = [], []
    index = False
    for block in blocks:
        try:
            data = json.loads(block)
        except (ValueError, RecursionError):
            continue
        nodes = data[:32] if type(data) is list else [data]
        for node in list(nodes):
            if type(node) is dict and type(node.get("@graph")) is list:
                nodes.extend(node["@graph"][:32])
        for node in nodes:
            if type(node) is not dict:
                continue
            kinds = _schema_types(node)
            identity = node.get("mainEntityOfPage") or node.get("url") or node.get("@id")
            if type(identity) is dict:
                identity = identity.get("@id") or identity.get("url")
            if page_url and not _same_item(identity, page_url):
                continue
            if kinds & _INDEX_TYPES:
                index = True
            if not kinds & _ITEM_TYPES:
                continue
            for key, bucket in (("datePublished", published), ("dateModified", modified)):
                value = node.get(key)
                if type(value) is str and len(value) <= 64:
                    bucket.append(value)
    return published, modified, index


def _first_ms(values, now_ms):
    for value in values:
        ms = _date_value_ms(value)
        if _sane(ms, now_ms):
            return ms
    return 0


def _unambiguous_ms(values, now_ms):
    dates = {_date_value_ms(value) for value in values}
    dates.discard(0)
    if len(dates) != 1:
        return 0
    return _first_ms(dates, now_ms)


def extract_metadata_dates(html_text, *, now_ms, last_modified="", page_url=""):
    """(published, modified) metadata. Only publication is used for discovery.

    ``last_modified`` is accepted for API compatibility but deliberately
    ignored: HTTP cache timestamps are not item dates.
    """
    if type(html_text) is not str or not html_text:
        return 0, 0
    parser = _MetadataParser()
    try:
        parser.feed(html_text[:MAX_BYTES])
        parser.close()
    except Exception:
        return 0, 0
    meta = {}
    for key, content in parser.meta:
        meta.setdefault(key, []).append(content)
    ld_published, ld_modified, index = _ld_dates(parser.ld_json, page_url)
    if index or any(value.casefold() in _INDEX_TYPES
                    for value in meta.get("og:type", ())):
        return 0, 0
    if page_url and any(not _same_item(url, page_url) for url in meta.get("og:url", ())):
        return 0, 0

    def from_meta(keys):
        return [value for key in keys for value in meta.get(key, ())]

    # A conflict within the strongest present provenance does not get
    # papered over by a weaker signal. Do not assign dates from bare times.
    published = (from_meta(_PUBLISHED_META) or ld_published or
                 [dt for dt, prop in parser.times if prop == "datepublished"])
    modified = (from_meta(_MODIFIED_META) or ld_modified or
                [dt for dt, prop in parser.times if prop == "datemodified"])
    return _unambiguous_ms(published, now_ms), _unambiguous_ms(modified, now_ms)


# --- bounded fetch -----------------------------------------------------

def _resolve_public(host):
    """Validated public IPs for host, or [] (deny).

    Every answer must be globally routable: one private/reserved
    answer in the set denies the whole fetch, so a rebinding or
    split-horizon answer cannot smuggle an internal address past
    the check. The caller connects to these addresses directly.
    """
    try:
        infos = socket.getaddrinfo(host, 443, proto=socket.IPPROTO_TCP)
    except (OSError, UnicodeError):
        return []
    addresses = []
    for info in infos:
        ip = info[4][0]
        try:
            address = ipaddress.ip_address(ip)
        except ValueError:
            return []
        if not address.is_global:
            return []
        if ip not in addresses:
            addresses.append(ip)
    return addresses[:8]


def _parse_header_dump(raw):
    """(status, headers, body) from curl -D - output, or None.

    Interim 1xx blocks (103 Early Hints) are consumed; the final
    block's headers are returned lower-cased, first value wins,
    count and length capped. Anything unparseable is None.
    """
    while raw[:5] == b"HTTP/":
        end = raw.find(b"\r\n\r\n")
        sep = 4
        if end < 0:
            end = raw.find(b"\n\n")
            sep = 2
        if end < 0 or end > 65536:
            return None
        lines = raw[:end].decode("iso-8859-1", errors="replace") \
            .splitlines()
        raw = raw[end + sep:]
        fields = lines[0].split()
        if len(fields) < 2 or not fields[1].isdigit():
            return None
        status = int(fields[1])
        if 100 <= status < 200:
            continue
        headers = {}
        for line in lines[1:65]:
            name, colon, value = line.partition(":")
            if colon:
                headers.setdefault(name.strip().casefold(),
                                   value.strip()[:2048])
        return status, headers, raw
    return None


def _pinned_get(parts, addresses, deadline, max_bytes):
    """One HTTPS GET pinned to a validated IP, via system curl.

    Same reviewed egress shape as publisher_feeds.fetch: /usr/bin/curl
    with -q (no curlrc), empty environment (no proxy/credential
    leakage), https-only protocol, no cookies, system TLS trust --
    which matters here: Dutch government chains (GlobalSign E46,
    PKIoverheid) verify against the OS trust store but not against
    every Python build's bundled roots. ``--resolve`` pins the
    connection to an address validated by _resolve_public while
    curl still verifies the certificate for the original hostname
    (SNI + hostname check), so DNS is never consulted twice and
    rebinding has no window. Redirects are NOT followed here; the
    caller re-validates each hop. Output is read under a hard cap
    (headers + max_bytes+1) and the process is killed at the cap
    or the deadline, whichever comes first.
    """
    host = (parts.hostname or "").casefold()
    path = parts.path or "/"
    if parts.query:
        path += "?" + parts.query
    url = "https://" + host + path
    # IPv4 first: every allowlisted outlet serves it, and some
    # networks have no IPv6 route (a v6 attempt would only burn
    # the deadline before the working v4 address is tried).
    ordered = sorted(addresses,
                     key=lambda ip: ":" in ip)[:4]
    last_error = None
    for ip in ordered:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        argv = ["/usr/bin/curl", "-q", "--silent", "--globoff",
                "--proto", "=https", "--proto-redir", "=https",
                "--noproxy", "*", "--max-redirs", "0",
                "--connect-timeout", "%.3f" % min(remaining, 4.0),
                "--max-time", "%.3f" % remaining,
                "--resolve", "%s:443:%s" % (host, ip),
                "--user-agent", _USER_AGENT,
                "-H", "Accept: text/html, application/xhtml+xml",
                "-H", "Accept-Encoding: identity",
                "-H", "Connection: close",
                "-D", "-", "--", url]
        try:
            proc = subprocess.Popen(
                argv, stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                env={})
        except Exception as error:
            last_error = error
            continue
        raw = b""
        cap = max_bytes + 1 + 65536
        try:
            fd = proc.stdout.fileno()
            while len(raw) < cap:
                left = deadline - time.monotonic()
                if left <= 0:
                    break
                ready, _, _ = select.select([fd], [], [], left)
                if not ready:
                    break
                chunk = os.read(fd, min(16384, cap - len(raw)))
                if not chunk:
                    break
                raw += chunk
        finally:
            if proc.poll() is None:
                proc.kill()
            proc.wait()
            proc.stdout.close()
        parsed = _parse_header_dump(raw)
        if parsed is None:
            last_error = ValueError("trusted fetch: no response")
            continue
        status, headers, body = parsed
        return status, headers, body[:max_bytes + 1]
    raise last_error or TimeoutError("trusted fetch deadline")

def fetch_publication_date(url, *, now_ms=None, resolver=None,
                           transport=None, max_bytes=MAX_BYTES,
                           deadline_seconds=DEADLINE_SECONDS):
    """Date one allowlisted page, or fail closed with a reason.

    ``resolver(host) -> [ip, ...]`` and ``transport(parts, ips,
    deadline, max_bytes) -> (status, headers, body)`` are test
    seams; production uses DNS validation + the pinned TLS GET.
    Never raises: every failure is a DatingResult with a reason and
    no date, so the candidate simply stays missing_date.
    """
    now = int(now_ms if now_ms is not None else time.time() * 1000)
    deadline = time.monotonic() + max(0.1, min(deadline_seconds, 30.0))
    current = url
    original_outlet = None
    for hop in range(MAX_REDIRECTS + 1):
        parts, outlet = _parse_url(current)
        if outlet is None:
            return DatingResult(reason="not_allowlisted" if hop == 0
                                else "redirect_off_allowlist")
        if original_outlet is None:
            original_outlet = outlet
        elif outlet != original_outlet:
            return DatingResult(reason="redirect_outlet_changed")
        if non_item_page(parts.path):
            return DatingResult(reason="non_item_page")
        host = (parts.hostname or "").casefold()
        addresses = (resolver or _resolve_public)(host)
        if not addresses:
            return DatingResult(reason="dns_denied")
        # Re-validate injected resolver output exactly like real DNS:
        # a seam must not become a way around the SSRF check.
        for ip in addresses:
            try:
                if not ipaddress.ip_address(ip).is_global:
                    return DatingResult(reason="dns_denied")
            except ValueError:
                return DatingResult(reason="dns_denied")
        try:
            status, headers, body = (transport or _pinned_get)(
                parts, addresses, deadline, max_bytes)
        except Exception:
            return DatingResult(reason="fetch_failed")
        if status in (301, 302, 303, 307, 308):
            location = headers.get("location", "")
            if not location or hop == MAX_REDIRECTS:
                return DatingResult(reason="redirect_limit")
            # Relative redirects resolve against the current URL;
            # the next loop re-validates scheme + allowlist, so an
            # off-list or http target is denied before any fetch.
            current = urljoin(current, location)
            continue
        if status != 200:
            return DatingResult(reason="http_%s" % status)
        content_type = headers.get("content-type", "").casefold()
        media = content_type.split(";")[0].strip()
        if media not in ("text/html", "application/xhtml+xml"):
            return DatingResult(reason="not_html")
        body = body[:max_bytes]
        encoding = headers.get("content-encoding", "").casefold()
        if encoding == "gzip":
            # Streaming decompression with an output cap: a truncated
            # stream (read cap hit mid-body) still yields its head,
            # and a zip bomb cannot expand past max_bytes.
            try:
                import zlib
                body = zlib.decompressobj(31).decompress(body, max_bytes)
            except Exception:
                return DatingResult(reason="bad_encoding")
        elif encoding not in ("", "identity"):
            return DatingResult(reason="bad_encoding")
        charset = "utf-8"
        match = re.search(r"charset=([a-z0-9._-]+)", content_type)
        if match and match.group(1) in ("utf-8", "iso-8859-1",
                                        "windows-1252", "us-ascii"):
            charset = match.group(1)
        published, modified = extract_metadata_dates(
            body.decode(charset, errors="replace"), now_ms=now,
            page_url=current)
        if not published:
            return DatingResult(final_url=current, outlet=outlet.label,
                                reason="no_metadata_date")
        return DatingResult(published_ms=published,
                            modified_ms=modified, final_url=current,
                            outlet=outlet.label)
    return DatingResult(reason="redirect_limit")
