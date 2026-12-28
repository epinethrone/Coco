# Hermes additions

Nothing here is needed for chat, activity or settings.

| Item | What it adds |
|---|---|
| `plugins/coco-work-intent` | Clear titles, live phases and results for the Activity page |
| `plugins/coco-feed-writer` | A separate model choice for writing Feed posts |
| `coco-host.patch` | Signed read routes, pairing and the `coco_admin` command for Feed and Ideas |
| `install_feed.sh`, `run_feed.sh` | Install the Feed code and make one edition |

## Plugins

```sh
cp -R host-extension/plugins/coco-work-intent ~/.hermes/plugins/
hermes plugins enable coco-work-intent
```

Restart Hermes afterwards. Each plugin has its own README.

## Patch

Follow [docs/feed-and-ideas.md](../docs/feed-and-ideas.md). The patch is written against Hermes
v1.1.1. The routes stay closed until the owner adds the `coco_personalization` section to their
config, and the dashboard process can never approve a grant.
