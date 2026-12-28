"""Bounded home/health/web-discovery source contracts (fictional data)."""
import json
import sys
import unittest
from datetime import datetime, timedelta, timezone
from types import ModuleType

from host.personalization import collector_adapters as adapters
from host.personalization import connector_cli, device_health, web_discovery
from personalization import mcp_collectors as mc

NOW = datetime(2027, 1, 15, 8, tzinfo=timezone.utc)

HOME_TEXT = """Live context for the home:
- names: Weather Home
  domain: weather
  state: rainy
  areas: Garden
  attributes:
    temperature: '7.5'
- names: Living Room Temperature
  domain: sensor
  state: '21.5'
  areas: Living Room
  attributes:
    device_class: temperature
    unit_of_measurement: °C
- names: Hallway Motion
  domain: binary_sensor
  state: 'off'
  areas: Hallway
  attributes:
    device_class: motion
- names: Router Uptime
  domain: sensor
  state: '12345'
  attributes:
    device_class: duration
- names: Bedroom Humidity
  domain: sensor
  state: unavailable
  attributes:
    device_class: humidity
    unit_of_measurement: '%'
- names: Someone Phone
  domain: person
  state: home
"""


class HomeCollectorTests(unittest.TestCase):
    def collect(self, text=HOME_TEXT, limit=20, permit=lambda *_: True):
        calls = []

        def call(server, tool, args):
            calls.append((server, tool, args))
            return {"result": text}

        page = adapters.collect_home(
            "home-assistant-mcp", "home_get_states", {"limit": limit},
            call=call, authorize=permit, now=NOW)
        return page, calls

    def test_fixed_domain_allowlist_and_bounded_rows(self):
        page, calls = self.collect()
        self.assertEqual(calls, [("homeassistant",
                                  "homeassistant__GetLiveContext",
                                  {"domain": ["weather", "climate",
                                              "binary_sensor", "sensor"]})])
        names = [row["name"] for row in page.rows]
        # weather first, then binary_sensor, then sensor; person,
        # non-allowlisted device_class and unavailable are dropped.
        self.assertEqual(names, ["Weather Home", "Hallway Motion",
                                 "Living Room Temperature"])
        self.assertEqual(page.fetched, 6)
        self.assertEqual(page.rejected, 3)
        self.assertFalse(page.partial)
        temp = page.rows[2]
        self.assertEqual(temp["state"], "21.5 °C")
        self.assertEqual(temp["area"], "Living Room")

    def test_freshness_is_collection_time_with_short_expiry(self):
        page, _ = self.collect()
        for row in page.rows:
            self.assertEqual(row["source_time"], "2027-01-15T08:00:00Z")
            self.assertEqual(row["expires_at"], "2027-01-15T14:00:00Z")
        records, _, _ = mc.extract_records(
            "home", "home-assistant-mcp", page, limit=20)
        self.assertEqual(len(records), 3)
        self.assertTrue(all(r.category == "home" for r in records))
        self.assertTrue(all(r.expires_at for r in records))

    def test_limit_caps_rows_and_marks_partial(self):
        page, _ = self.collect(limit=2)
        self.assertEqual(len(page.rows), 2)
        self.assertTrue(page.partial)

    def test_grant_and_payload_fail_closed(self):
        with self.assertRaises(PermissionError):
            self.collect(permit=lambda *_: False)
        with self.assertRaises(ValueError):
            adapters.collect_home(
                "home-assistant-mcp", "home_get_states", {"limit": 20},
                call=lambda *_: {"result": "x" * (65 * 1024)},
                authorize=lambda *_: True, now=NOW)
        with self.assertRaises(ValueError):
            adapters.collect_home(
                "other", "home_get_states", {"limit": 20},
                call=lambda *_: {"result": ""},
                authorize=lambda *_: True, now=NOW)

    def test_native_payload_accepts_text_result_envelope(self):
        # Live HA shape: {"result": "{\"result\": \"<text>\"}"}.
        raw = json.dumps({"result": json.dumps({"result": HOME_TEXT})})
        self.assertEqual(adapters._native_payload(raw),
                         {"result": HOME_TEXT})

    def test_connector_manifest_membership(self):
        self.assertIn(("home", "home-assistant-mcp"), connector_cli.NATIVE)
        self.assertIn(("health", "iphone-device"), connector_cli.DEVICE)
        self.assertNotIn(("health", "iphone-device"), connector_cli.NATIVE)
        self.assertEqual(mc.resolve_binding("iphone-device", "health"),
                         "health_get_summary")
        self.assertEqual(
            mc.resolve_binding("home-assistant-mcp", "home"),
            "home_get_states")


def health_payload(**overrides):
    payload = dict(
        version=1,
        collected_at="2027-01-15T08:00:00Z",
        window_start="2027-01-15T00:00:00+01:00",
        window_end="2027-01-15T08:00:00Z",
        metrics=[dict(metric="steps", value=8123, unit="count",
                      period="today")])
    payload.update(overrides)
    return payload


class DeviceHealthTests(unittest.TestCase):
    def test_valid_payload_becomes_seed_row(self):
        page = device_health.parse_payload(health_payload(), now=NOW)
        self.assertEqual(len(page.rows), 1)
        row = page.rows[0]
        self.assertEqual((row["metric"], row["value"]), ("steps", 8123))
        self.assertEqual(row["source_time"], "2027-01-15T08:00:00Z")
        self.assertEqual(row["expires_at"], "2027-01-15T20:00:00Z")
        records, fetched, rejected = mc.extract_records(
            "health", "iphone-device", page, limit=20)
        self.assertEqual((len(records), fetched, rejected), (1, 1, 0))
        self.assertEqual(records[0].category, "health")
        self.assertIn("steps is 8123 count for today", records[0].text)

    def test_json_string_payload_accepted(self):
        page = device_health.parse_payload(
            json.dumps(health_payload()), now=NOW)
        self.assertEqual(len(page.rows), 1)

    def test_stale_future_and_broken_window_rejected(self):
        with self.assertRaises(ValueError):
            device_health.parse_payload(
                health_payload(), now=NOW + timedelta(minutes=16))
        with self.assertRaises(ValueError):
            device_health.parse_payload(
                health_payload(collected_at="2027-01-15T08:05:00Z"),
                now=NOW)
        with self.assertRaises(ValueError):
            device_health.parse_payload(
                health_payload(window_start="2027-01-12T00:00:00Z"),
                now=NOW)
        with self.assertRaises(ValueError):
            device_health.parse_payload(
                health_payload(collected_at="2027-01-15 08:00"), now=NOW)

    def test_metric_allowlist_and_value_bounds(self):
        for metrics in (
                [dict(metric="heart_rate", value=60, unit="bpm",
                      period="today")],
                [dict(metric="steps", value=-1, unit="count",
                      period="today")],
                [dict(metric="steps", value=10 ** 9, unit="count",
                      period="today")],
                [dict(metric="steps", value=True, unit="count",
                      period="today")],
                [dict(metric="steps", value=10, unit="km",
                      period="today")],
                [dict(metric="steps", value=10, unit="count",
                      period="today", samples=[1, 2, 3])],
                []):
            with self.assertRaises(ValueError):
                device_health.parse_payload(
                    health_payload(metrics=metrics), now=NOW)

    def test_extra_fields_and_wrong_version_rejected(self):
        with self.assertRaises(ValueError):
            device_health.parse_payload(
                health_payload(device_name="phone"), now=NOW)
        with self.assertRaises(ValueError):
            device_health.parse_payload(
                health_payload(version=2), now=NOW)


class WebDiscoveryTests(unittest.TestCase):
    def test_guarded_search_blocks_private_subjects_en_and_nl(self):
        sent = []
        search = web_discovery.guarded_search(
            lambda q, limit: sent.append(q) or [{"title": "x"}])
        for query in (
                "latest developments: bijstand uitkering gemeente",
                "latest news and developments: huurachterstand woning",
                "latest developments: my partner medication",
                "latest developments: Jan Jansen",
                "latest developments: case 90417265 appeal"):
            self.assertEqual(search(query, 4), [])
        self.assertEqual(sent, [])
        self.assertEqual(
            search("latest local developments in Utrecht", 4),
            [{"title": "x"}])
        self.assertEqual(
            search("latest release or update: Home Assistant", 4),
            [{"title": "x"}])
        self.assertEqual(len(sent), 2)

    def test_hermes_search_parses_backend_shape_and_fails_closed(self):
        fake = ModuleType("tools.web_tools")
        fake.web_search_tool = lambda query, limit=5: json.dumps(
            {"success": True, "data": {"web": [
                {"title": "A headline here", "url": "https://example.nl/a",
                 "description": "snippet", "position": 1},
                "junk"]}})
        tools = ModuleType("tools")
        tools.web_tools = fake
        saved = {name: sys.modules.get(name)
                 for name in ("tools", "tools.web_tools")}
        sys.modules["tools"], sys.modules["tools.web_tools"] = tools, fake
        try:
            rows = web_discovery._hermes_search("Utrecht news", 4)
            self.assertEqual(len(rows), 1)
            self.assertEqual(rows[0]["title"], "A headline here")
            fake.web_search_tool = lambda query, limit=5: json.dumps(
                {"success": False, "error": "nope"})
            with self.assertRaises(ValueError):
                web_discovery._hermes_search("Utrecht news", 4)
        finally:
            for name, module in saved.items():
                if module is None:
                    sys.modules.pop(name, None)
                else:
                    sys.modules[name] = module


if __name__ == "__main__":
    unittest.main()
