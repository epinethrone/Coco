# Coco Feed writer

Adds **Coco Feed writer** to Hermes model settings: the dashboard, `hermes model`,
and Settings, Auxiliary models in the Coco app. Left on auto it uses your main
Hermes model. Pick any other model there to use it for Feed posts only.

Only published article text is sent to that model. Your interests are worked out
on your Mac. If the chosen model cannot answer, that Feed run publishes nothing;
it never switches to a different model.

Install: copy this folder to `~/.hermes/plugins/coco-feed-writer`, run
`hermes plugins enable coco-feed-writer`, then restart Hermes.
