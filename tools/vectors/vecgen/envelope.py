"""Produces envelope.json (spec 6): core cases plus the review/Draft 2/chat UI/Draft 9 additions.
"""
from .common import *  # noqa: F401,F403
from .envelope_base import *  # noqa: F401,F403
from .envelope_extra import *  # noqa: F401,F403


def gen_envelope():
    doc = {
        "format": 1,
        "seal_open": gen_seal_open(),
        "open_ok": gen_open_ok(),
        "open_errors": gen_open_errors(),
        "seal_errors": gen_seal_errors(),
    }
    add_review_envelope(doc)
    add_draft2_envelope(doc)
    add_chat_ui_envelope(doc)
    add_draft9_envelope(doc)
    assert_unique_names("envelope", [doc[k] for k in ("seal_open", "open_ok", "open_errors", "seal_errors")])
    verify_envelope(doc)
    return doc


