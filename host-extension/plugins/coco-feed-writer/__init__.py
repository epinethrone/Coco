"""Lists the Coco Feed writer in every Hermes model picker.

No provider or model default: an unset task follows the owner's main model.
The key must match ``host/personalization/public_writer.py`` TASK.
"""


def register(ctx):
    ctx.register_auxiliary_task(
        "coco_feed_writer", display_name="Coco Feed writer",
        description="writes Coco Feed posts and Ideas")
