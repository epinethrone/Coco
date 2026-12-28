# Set up Feed and Ideas

Feed shows new articles that fit your interests. Ideas offers work Hermes could do for you. Private
interest inference runs on your Mac; Feed and Ideas copy is written by the model selected in Hermes
and read by your paired iPhone. The writing step can incur charges from your selected provider.
For Feed, only published source material is sent to the writer, not private records. For Ideas, the
writer receives subject and tool names, not the private records behind them.

You need a Mac with Apple Intelligence turned on, Xcode, `qrencode` (`brew install qrencode`), a
Hermes dashboard protected with a username and password, and an HTTPS address for it (for example
from Tailscale Serve).

## 1. A dashboard with the Coco addition

The addition is a patch. Keep it in its own Hermes checkout, so normal Hermes updates never touch it.
The patch is checked against Hermes v1.1.1.

```sh
git clone --branch v1.1.1 https://github.com/NousResearch/hermes-agent.git ~/coco-host
cd ~/coco-host
git apply --check /path/to/coco/host-extension/coco-host.patch
git apply /path/to/coco/host-extension/coco-host.patch
source ./activate
```

It adds the signed read routes and pairing route for Coco, and nothing changes until step 2.

## 2. Install the Coco code

From this repository:

```sh
host-extension/install_feed.sh --user <dashboard username>
```

It copies the code to `~/.hermes/coco-personalization`, builds the on-device writer, and prints a
`coco_personalization:` block. Add that block to `~/.hermes/config.yaml`, and set
`dashboard.public_url` to your HTTPS address. Then start the dashboard from `~/coco-host`:

```sh
hermes dashboard --host 127.0.0.1 --no-open
```

## 3. Allow sources and pair

In the same `~/coco-host` shell:

```sh
export PYTHONPATH=~/.hermes/coco-personalization/code:$PWD
python -m hermes_cli.coco_admin settings --enabled --feed-enabled --ideas-enabled
python -m hermes_cli.coco_admin register-runtime --program ~/.hermes/coco-personalization/bin/coco-foundation-model
python -m hermes_cli.coco_admin grant-publisher        # published news feeds
python -m hermes_cli.coco_admin invite-iphone          # scan in Settings, Devices, Pair this iPhone
```

Your own mail, calendar, reminders, messages, contacts and notes are optional. They are read through
a read-only MCP server in your Hermes config named `personal_ro` (or the name in
`COCO_PERSONAL_SERVER`). Its tools must carry the names listed at the top of
`host/personalization/collector_adapters.py`. List what you want in
`~/.hermes/coco-personalization/collectors.json`:

```json
{"collectors": [{"kind": "calendar", "provider": "personal-ro", "limit": 20}]}
```

Having a server configured allows nothing by itself. This command does:

```sh
python -m host.personalization.connector_cli --config ~/.hermes/coco-personalization/collectors.json grant
```

## 4. Make editions

```sh
COCO_HOST=~/coco-host host-extension/run_feed.sh
```

Run it on a schedule, for example every six hours with `hermes cron` or launchd.

## Language and region

Posts are written in the iPhone's language when you pair with `invite-iphone --feed-language`.
News outlets follow the Mac's time zone. Set `COCO_FEED_REGION` to a country code to choose another,
or to `none` for international outlets only. Countries without a reviewed list use the international
ones; `personalization/regions.py` is where to add yours.
