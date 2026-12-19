"""Validate schema 1 interaction batches before persisting them."""

import hashlib
import json
import re


MAX_BYTES = 128 * 1024
MAX_EVENTS = 100
MAX_INVENTORY = 512
MAX_LAYOUT_NODES = 128
MAX_SAFE_INTEGER = 2**53 - 1
MAX_VIEWPORT = 100_000
MAX_FRAME_BYTES = 1_048_576
MAX_FRAME_PIXELS = 8192

_PRODUCT_NAME = re.compile(r"[A-Za-z0-9._-]{1,160}")
_DECLARED_ID = re.compile(r"[A-Za-z0-9._-]{1,64}")
_RECORDING = re.compile(
    r"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"
)
FRAME_HASH = re.compile(r"[0-9a-f]{64}")
_BASE_FIELDS = {"schema", "app", "build", "recording", "sequence", "elapsedMS", "section", "kind"}
_KIND_FIELDS = {
    "sectionEntered": ({"controls"}, {"catalog"}),
    "sectionTime": ({"keyWindowMS", "activeMS"}, set()),
    "sectionLeft": ({"keyWindowMS", "activeMS"}, set()),
    "controlsChanged": ({"controls"}, set()),
    "pointerDown": ({"point", "viewport", "button"}, {"role", "control"}),
    "movement": ({"point", "viewport"}, set()),
    "outcome": ({"control"}, set()),
    "layout": ({"viewport", "nodes"}, set()),
    "frame": ({"viewport", "pixels", "frame"}, set()),
}
# Roles admitted by InteractionRecorder.control(at:in:).
_ROLES = {
    "AXButton", "AXRadioButton", "AXCheckBox", "AXPopUpButton", "AXMenuButton",
    "AXSlider", "AXLink", "AXTab", "AXSwitch", "AXRow", "AXIncrementor",
}
_LAYOUT_ROLES = _ROLES | {"control"}


class InvalidBatch(ValueError):
    """The request is outside the supported wire schema."""


class BatchTooLarge(InvalidBatch):
    """The request exceeds the byte or event limit."""


class InvalidFrame(ValueError):
    """The uploaded image is not a JPEG matching its hash."""


class FrameTooLarge(InvalidFrame):
    """The uploaded image exceeds the byte limit."""


def parse_frame(sha: str, body: bytes) -> tuple[int, int]:
    """Check an uploaded JPEG against its hash and return its (width, height) in pixels."""
    if len(body) > MAX_FRAME_BYTES:
        raise FrameTooLarge(f"Frame exceeds {MAX_FRAME_BYTES} bytes")
    if not FRAME_HASH.fullmatch(sha) or hashlib.sha256(body).hexdigest() != sha:
        raise InvalidFrame("Frame does not match its hash")
    if body[:3] != b"\xff\xd8\xff":
        raise InvalidFrame("Frame is not a JPEG")
    position = 2
    while position + 4 <= len(body):
        if body[position] != 0xFF:
            raise InvalidFrame("Malformed JPEG marker")
        marker = body[position + 1]
        if marker == 0xFF:  # fill byte
            position += 1
            continue
        if marker in (0x01, 0xD8) or 0xD0 <= marker <= 0xD7:
            position += 2
            continue
        if marker in (0xD9, 0xDA):  # image data begins before any supported frame header
            break
        length = int.from_bytes(body[position + 2:position + 4], "big")
        if length < 2 or position + 2 + length > len(body):
            raise InvalidFrame("Truncated JPEG segment")
        if marker in (0xC0, 0xC1, 0xC2):
            if length < 8:
                raise InvalidFrame("Truncated JPEG frame header")
            height = int.from_bytes(body[position + 5:position + 7], "big")
            width = int.from_bytes(body[position + 7:position + 9], "big")
            if not 1 <= width <= MAX_FRAME_PIXELS or not 1 <= height <= MAX_FRAME_PIXELS:
                raise InvalidFrame("Invalid frame dimensions")
            return width, height
        if marker in (0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF):
            raise InvalidFrame("Unsupported JPEG encoding")
        position += 2 + length
    raise InvalidFrame("Missing JPEG frame header")


def parse_batch(body: bytes) -> list[dict]:
    """Return validated events from a UTF-8 JSON batch."""
    if len(body) > MAX_BYTES:
        raise BatchTooLarge(f"Batch exceeds {MAX_BYTES} bytes")
    try:
        batch = json.loads(
            body.decode("utf-8"),
            object_pairs_hook=_unique_object,
            parse_constant=_reject_nonfinite_constant,
        )
    except InvalidBatch:
        raise
    except (ValueError, RecursionError):
        raise InvalidBatch("Expected a UTF-8 JSON batch") from None
    if not isinstance(batch, dict) or batch.keys() != {"events"}:
        raise InvalidBatch("Batch must be an object containing only events")
    events = batch["events"]
    if not isinstance(events, list) or not events:
        raise InvalidBatch("Events must be a nonempty array")
    if len(events) > MAX_EVENTS:
        raise BatchTooLarge(f"Batch exceeds {MAX_EVENTS} events")
    for event in events:
        _validate_event(event)
    return events


def _unique_object(pairs: list[tuple[str, object]]) -> dict:
    result = {}
    for key, value in pairs:
        if key in result:
            raise InvalidBatch("JSON objects must not contain duplicate keys")
        result[key] = value
    return result


def _reject_nonfinite_constant(_: str) -> None:
    raise InvalidBatch("JSON numbers must be finite")


def _validate_event(event: object) -> None:
    if not isinstance(event, dict):
        raise InvalidBatch("Events must be objects")
    kind = event.get("kind")
    if type(kind) is not str or kind not in _KIND_FIELDS:
        raise InvalidBatch("Unsupported event kind")
    required_for_kind, optional = _KIND_FIELDS[kind]
    required = _BASE_FIELDS | required_for_kind
    if not required <= event.keys() <= required | optional:
        raise InvalidBatch("Missing or unexpected event fields")
    if type(event["schema"]) is not int or event["schema"] != 1:
        raise InvalidBatch("Unsupported event schema")

    _require_name(event["app"], _PRODUCT_NAME, "app")
    _require_name(event["build"], _PRODUCT_NAME, "build")
    _require_name(event["recording"], _RECORDING, "recording")
    _require_name(event["section"], _DECLARED_ID, "section")
    _require_integer(event, "sequence", minimum=1)
    _require_integer(event, "elapsedMS")

    for field in ("catalog", "controls"):
        if field in event:
            _validate_inventory(event[field], field)
    if "control" in event:
        _require_name(event["control"], _DECLARED_ID, "control")
    if "role" in event:
        _validate_role(event["role"], _ROLES)

    if kind in {"movement", "pointerDown"}:
        _validate_geometry(event["point"], event["viewport"])
    if kind == "layout":
        _validate_layout(event["viewport"], event["nodes"])
    if kind == "frame":
        _validate_viewport(event["viewport"], "frame viewport")
        pixels = event["pixels"]
        if not isinstance(pixels, list) or len(pixels) != 2 or any(
            type(value) is not int or not 1 <= value <= MAX_FRAME_PIXELS for value in pixels
        ):
            raise InvalidBatch("Invalid frame pixels")
        _require_name(event["frame"], FRAME_HASH, "frame")
    if kind == "pointerDown":
        _require_integer(event, "button")
    if kind in ("sectionLeft", "sectionTime"):
        key_window = _require_integer(event, "keyWindowMS")
        active = _require_integer(event, "activeMS")
        if active > key_window:
            raise InvalidBatch("activeMS exceeds keyWindowMS")

    event["recording"] = event["recording"].lower()


def _require_name(value: object, pattern: re.Pattern, field: str) -> None:
    if type(value) is not str or not pattern.fullmatch(value):
        raise InvalidBatch(f"Invalid {field}")


def _validate_role(role: object, roles: set[str]) -> None:
    if type(role) is not str or role not in roles:
        raise InvalidBatch("Unsupported accessibility role")


def _require_integer(event: dict, field: str, minimum: int = 0) -> int:
    value = event[field]
    if type(value) is not int or not minimum <= value <= MAX_SAFE_INTEGER:
        raise InvalidBatch(f"Invalid {field}")
    return value


def _validate_inventory(inventory: object, field: str) -> None:
    if not isinstance(inventory, list) or len(inventory) > MAX_INVENTORY:
        raise InvalidBatch(f"Invalid {field} inventory")
    for name in inventory:
        _require_name(name, _DECLARED_ID, field)


def _validate_geometry(point: object, viewport: object) -> None:
    if not isinstance(viewport, list) or len(viewport) != 2:
        raise InvalidBatch("Viewport must have two dimensions")
    if not isinstance(point, list) or len(point) != 2:
        raise InvalidBatch("Point must have two coordinates")
    for coordinate, dimension in zip(point, viewport):
        if type(dimension) not in (int, float) or not 0 < dimension <= MAX_VIEWPORT:
            raise InvalidBatch("Invalid viewport dimension")
        # The recorder rounds pointer coordinates to the nearest whole point.
        if type(coordinate) not in (int, float) or not 0 <= coordinate <= dimension + 0.5:
            raise InvalidBatch("Point must be within the viewport")


def _validate_viewport(viewport: object, label: str) -> None:
    if not isinstance(viewport, list) or len(viewport) != 2 or any(
        type(dimension) is not int or not 0 < dimension <= MAX_VIEWPORT for dimension in viewport
    ):
        raise InvalidBatch(f"Invalid {label}")


def _validate_layout(viewport: object, nodes: object) -> None:
    _validate_viewport(viewport, "layout viewport")
    if not isinstance(nodes, list) or len(nodes) > MAX_LAYOUT_NODES:
        raise InvalidBatch("Invalid layout nodes")
    viewport_width, viewport_height = viewport
    for node in nodes:
        if not isinstance(node, dict) or not {"role", "rect"} <= node.keys() <= {"role", "rect", "id"}:
            raise InvalidBatch("Missing or unexpected layout node fields")
        _validate_role(node["role"], _LAYOUT_ROLES)
        if "id" in node:
            _require_name(node["id"], _DECLARED_ID, "layout node id")
        rect = node["rect"]
        if not isinstance(rect, list) or len(rect) != 4 or any(type(value) is not int for value in rect):
            raise InvalidBatch("Invalid layout rectangle")
        x, y, width, height = rect
        if (x < 0 or y < 0 or width <= 0 or height <= 0
                or x + width > viewport_width or y + height > viewport_height):
            raise InvalidBatch("Layout rectangle must be within the viewport")
