import hashlib
import json
from pathlib import Path
import unittest

from .validation import (BatchTooLarge, FrameTooLarge, InvalidBatch, InvalidFrame, MAX_BYTES, MAX_EVENTS,
                         MAX_FRAME_BYTES, MAX_LAYOUT_NODES, parse_batch, parse_frame)


RECORDING = "3356473A-A765-42DE-8294-71BA433C2A5B"
MAX_SAFE_INTEGER = 2**53 - 1


def interaction(**fields):
    return {
        "schema": 1,
        "app": "com.example.New-App",
        "build": "810.3_b",
        "recording": RECORDING,
        "sequence": 1,
        "elapsedMS": 0,
        "section": "new-section_52",
        "kind": "outcome",
        "control": "new.outcome",
        **fields,
    }


def batch(*events):
    return json.dumps({"events": events}).encode("utf-8")


def layout():
    event = interaction(kind="layout", viewport=[640, 480], nodes=[])
    del event["control"]
    return event


class ParseBatchTests(unittest.TestCase):
    def test_accepts_recorder_sample_and_only_normalizes_recordings(self):
        sample = Path(__file__).resolve().parents[2] / "sample-events.ndjson"
        expected = [json.loads(line) for line in sample.read_text(encoding="utf-8").splitlines()]
        result = parse_batch(batch(*expected))
        for event in expected:
            event["recording"] = event["recording"].lower()
        self.assertEqual(result, expected)

    def test_accepts_new_vocabulary_optional_fields_and_boundaries(self):
        entry = interaction(kind="sectionEntered", controls=[], catalog=["new-section_52", "x" * 64])
        del entry["control"]
        unnamed_click = interaction(kind="pointerDown", point=[641, 0], viewport=[640.5, 480], button=2)
        del unnamed_click["control"]
        last_event = interaction(app="a" * 160, build="b" * 160, sequence=MAX_SAFE_INTEGER,
                                 elapsedMS=MAX_SAFE_INTEGER, control="a" * 64)
        self.assertEqual(len(parse_batch(batch(entry, unnamed_click, last_event))), 3)

    def test_enforces_byte_and_event_limits(self):
        minimum = batch(interaction())
        exact_limit = minimum.ljust(MAX_BYTES)
        self.assertEqual(len(parse_batch(exact_limit)), 1)
        with self.assertRaises(BatchTooLarge):
            parse_batch(exact_limit + b" ")
        self.assertEqual(len(parse_batch(batch(*[interaction(sequence=n) for n in range(1, MAX_EVENTS + 1)]))),
                         MAX_EVENTS)
        with self.assertRaises(BatchTooLarge):
            parse_batch(batch(*[interaction(sequence=n) for n in range(1, MAX_EVENTS + 2)]))

    def test_rejects_non_utf8_invalid_json_and_duplicate_keys_at_any_level(self):
        valid = batch(interaction())
        malformed = (
            b"\xff",
            valid.decode().encode("utf-16"),
            b"\xef\xbb\xbf" + valid,
            valid[:-1],
            b' {"events":[],"events":[]}',
            valid.replace(b'"schema": 1', b'"schema": 1, "\\u0073chema": 1'),
            valid.replace(b'"schema": 1', b'"schema": {"duplicate": 1, "duplicate": 1}'),
            b"[" * 10_000 + b"]" * 10_000,
        )
        for body in malformed:
            with self.subTest(body=body[:120]), self.assertRaises(InvalidBatch):
                parse_batch(body)

    def test_rejects_wrong_envelope_or_nonobject_event(self):
        for body in (b"[]", b"null", b"{}", b'{"events":null}', b'{"events":[]}',
                     b'{"events":[null]}', b'{"events":[[]]}', b'{"events":[],"extra":1}'):
            with self.subTest(body=body), self.assertRaises(InvalidBatch):
                parse_batch(body)

    def test_rejects_missing_and_unexpected_fields(self):
        for field in interaction():
            with self.subTest(field=field), self.assertRaises(InvalidBatch):
                event = interaction()
                del event[field]
                parse_batch(batch(event))
        for fields in ({"title": "Personal name"}, {"controls": []}, {"role": "AXButton"}):
            with self.subTest(fields=fields), self.assertRaises(InvalidBatch):
                parse_batch(batch(interaction(**fields)))
        for fields in ({"kind": "movement", "point": [0, 0]},
                       {"kind": "sectionEntered", "catalog": ["new-section_52"]},
                       {"kind": "controlsChanged"}, {"kind": "sectionLeft", "keyWindowMS": 0}):
            with self.subTest(fields=fields), self.assertRaises(InvalidBatch):
                event = interaction(**fields)
                del event["control"]
                parse_batch(batch(event))

    def test_rejects_invalid_common_field_values(self):
        invalid = {
            "schema": [True, 1.0, 2],
            "app": ["", "a" * 161, "com.example\n", "com.example/username"],
            "build": [None, "81+1", "８１"],
            "recording": [RECORDING.replace("-", ""), "{" + RECORDING + "}", "X" * 36],
            "sequence": [True, 0, 1.0, MAX_SAFE_INTEGER + 1],
            "elapsedMS": [False, -1, "0", MAX_SAFE_INTEGER + 1],
            "section": [None, "s" * 65, "user@example.com"],
            "kind": [{}, [], "tap"],
            "control": [None, "c" * 65, "user name", "control\ud800"],
        }
        for field, values in invalid.items():
            for value in values:
                with self.subTest(field=field, value=value), self.assertRaises(InvalidBatch):
                    parse_batch(batch(interaction(**{field: value})))

    def test_validates_inventories(self):
        event = interaction(kind="sectionEntered", controls=[f"control.{n}" for n in range(512)],
                            catalog=[f"section.{n}" for n in range(512)])
        del event["control"]
        self.assertEqual(len(parse_batch(batch(event))[0]["controls"]), 512)
        for field in ("controls", "catalog"):
            for value in (None, "a", [False], ["á"], ["a"] * 513):
                with self.subTest(field=field, value=value), self.assertRaises(InvalidBatch):
                    parse_batch(batch({**event, field: value}))

    def test_validates_button_and_accessibility_role(self):
        click = interaction(kind="pointerDown", point=[0, 0], viewport=[640, 480], button=0, role="AXSlider")
        self.assertEqual(len(parse_batch(batch(click))), 1)
        for field, values in {
            "button": [True, -1, 0.0, MAX_SAFE_INTEGER + 1],
            "role": [None, [], "AXTextField", "axButton", "Unlisted role", "control"],
        }.items():
            for value in values:
                with self.subTest(field=field, value=value), self.assertRaises(InvalidBatch):
                    parse_batch(batch({**click, field: value}))

    def test_validates_viewport_and_point_pairs(self):
        move = interaction(kind="movement", point=[0, 0], viewport=[640, 480])
        del move["control"]
        invalid = {
            "viewport": [[], [0, 480], [640, -1], [100_001, 480], [True, 480], ["640", 480],
                         [float("inf"), 480], [10**1000, 480], {"width": 640, "height": 480}],
            "point": [[0], [-1, 1], [0, 480.5001], [641, 0], [False, 1], ["1", 1],
                      [1, float("nan")], [1, 1, 1]],
        }
        for field, values in invalid.items():
            for value in values:
                with self.subTest(field=field, value=value), self.assertRaises(InvalidBatch):
                    parse_batch(batch({**move, field: value}))
        with self.assertRaises(InvalidBatch):
            parse_batch(batch(move).replace(b"640", b"1e999"))

    def test_layout_preserves_drawing_order_and_accepts_zero_or_maximum_nodes(self):
        entry = layout()
        nodes = [
            {"role": "AXSlider", "id": "slider." + "a" * 57, "rect": [1, 0, 99_999, 1]},
            {"role": "control", "rect": [0, 0, 100_000, 100_000]},
        ] * (MAX_LAYOUT_NODES // 2)
        populated = {**entry, "sequence": 2, "viewport": [100_000, 100_000], "nodes": nodes}
        self.assertEqual(parse_batch(batch(entry, populated)),
                         [{**event, "recording": RECORDING.lower()} for event in (entry, populated)])

    def test_rejects_missing_or_extra_layout_fields(self):
        entry = layout()
        for field in ("nodes", "viewport"):
            with self.subTest(field=field), self.assertRaises(InvalidBatch):
                parse_batch(batch({key: value for key, value in entry.items() if key != field}))
        for fields in ({"label": "User content"}, {"control": "open"}, {"keyWindowMS": 10, "activeMS": 10}):
            with self.subTest(fields=fields), self.assertRaises(InvalidBatch):
                parse_batch(batch({**entry, **fields}))

    def test_rejects_invalid_layout_geometry_and_node_lists(self):
        entry = layout()
        for viewport in (None, [], [640], [640, 480, 1], [True, 480], [640, 480.0],
                         [0, 480], [640, -1], [640, 100_001], ["640", 480]):
            with self.subTest(viewport=viewport), self.assertRaises(InvalidBatch):
                parse_batch(batch({**entry, "viewport": viewport}))
        node = {"role": "AXButton", "rect": [0, 0, 1, 1]}
        for nodes in (None, node, [None], [node] * (MAX_LAYOUT_NODES + 1)):
            with self.subTest(nodes=str(nodes)[:100]), self.assertRaises(InvalidBatch):
                parse_batch(batch({**entry, "nodes": nodes}))
        for rect in ({}, [0, 0, 1], [0, 0, 1, 1, 1], [False, 0, 1, 1], [0, 0, 1.0, 1],
                     [-1, 0, 1, 1], [0, -1, 1, 1], [0, 0, 0, 1], [0, 0, 1, 0],
                     [639, 0, 2, 1], [0, 479, 1, 2]):
            with self.subTest(rect=rect), self.assertRaises(InvalidBatch):
                parse_batch(batch({**entry, "nodes": [{**node, "rect": rect}]}))

    def test_rejects_invalid_layout_node_fields(self):
        entry = layout()
        node = {"role": "AXButton", "rect": [0, 0, 1, 1]}
        invalid = (
            {"role": "AXButton"},
            {"rect": [0, 0, 1, 1]},
            {**node, "role": {}},
            {**node, "role": "AXTextField"},
            {**node, "id": None},
            {**node, "id": "user name"},
            {**node, "id": "a" * 65},
            {**node, "label": "User content"},
            {**node, "value": "User content"},
            {**node, "children": []},
        )
        for bad_node in invalid:
            with self.subTest(node=bad_node), self.assertRaises(InvalidBatch):
                parse_batch(batch({**entry, "nodes": [bad_node]}))

    def test_validates_duration_fields_and_active_relationship(self):
        event = interaction(kind="sectionLeft", keyWindowMS=499, activeMS=499)
        del event["control"]
        self.assertEqual(len(parse_batch(batch(event))), 1)
        for fields in ({"keyWindowMS": -1}, {"keyWindowMS": False}, {"activeMS": 500},
                       {"activeMS": 4.0}, {"activeMS": MAX_SAFE_INTEGER + 1}):
            with self.subTest(fields=fields), self.assertRaises(InvalidBatch):
                parse_batch(batch({**event, **fields}))


def jpeg(width=64, height=48, marker=0xC0, pad=0):
    """A minimal JPEG: SOI, an optional APP0 segment, one SOF segment and EOI."""
    app0 = b"\xff\xe0" + (2 + pad).to_bytes(2, "big") + bytes(pad)
    sof = (bytes([0xFF, marker]) + (17).to_bytes(2, "big") + b"\x08" + height.to_bytes(2, "big")
           + width.to_bytes(2, "big") + b"\x03\x01\x22\x00\x02\x11\x01\x03\x11\x01")
    return b"\xff\xd8" + app0 + sof + b"\xff\xd9"


def digest(body):
    return hashlib.sha256(body).hexdigest()


def frame_event(**fields):
    event = interaction(**{"kind": "frame", "viewport": [32, 24], "pixels": [64, 48], "frame": "ab" * 32,
                           **fields})
    del event["control"]
    return event


class FrameEventTests(unittest.TestCase):
    def test_accepts_a_frame_event_and_only_that_shape(self):
        event = frame_event()
        self.assertEqual(parse_batch(batch(event)), [{**event, "recording": RECORDING.lower()}])
        edge = frame_event(viewport=[1, 100000], pixels=[1, 8192])
        self.assertEqual(len(parse_batch(batch(edge))), 1)

    def test_rejects_missing_extra_and_malformed_frame_fields(self):
        invalid = [
            {k: v for k, v in frame_event().items() if k != name} for name in ("viewport", "pixels", "frame")
        ] + [
            frame_event(extra=1), frame_event(viewport=[32.5, 24]), frame_event(viewport=[0, 24]),
            frame_event(viewport=[100001, 24]), frame_event(viewport=[32]), frame_event(pixels=[0, 48]),
            frame_event(pixels=[8193, 48]), frame_event(pixels=[64.0, 48]), frame_event(pixels=[True, 48]),
            frame_event(frame="AB" * 32), frame_event(frame="ab" * 31), frame_event(frame="ab" * 33),
            frame_event(frame=12), frame_event(frame="../" + "a" * 61),
        ]
        for event in invalid:
            with self.subTest(event=event), self.assertRaises(InvalidBatch):
                parse_batch(batch(event))


class ParseFrameTests(unittest.TestCase):
    def test_returns_dimensions_for_baseline_extended_and_progressive_jpegs(self):
        for marker in (0xC0, 0xC1, 0xC2):
            body = jpeg(3162, 1922, marker=marker, pad=10)
            self.assertEqual(parse_frame(digest(body), body), (3162, 1922))
        body = jpeg(8192, 1)
        self.assertEqual(parse_frame(digest(body), body), (8192, 1))

    def test_rejects_hash_mismatch_and_malformed_paths(self):
        body = jpeg()
        for sha in (digest(body + b"\0"), digest(body).upper(), digest(body)[:-1], "../" + digest(body)[3:]):
            with self.subTest(sha=sha), self.assertRaises(InvalidFrame):
                parse_frame(sha, body)

    def test_rejects_non_jpeg_and_unusable_headers(self):
        cases = {
            "png": b"\x89PNG\r\n\x1a\n" + bytes(40),
            "empty": b"",
            "soi only": b"\xff\xd8\xff",
            "no frame header": b"\xff\xd8\xff\xda\x00\x02\xff\xd9",
            "lossless": jpeg(marker=0xC3),
            "arithmetic": jpeg(marker=0xC9),
            "zero width": jpeg(width=0),
            "zero height": jpeg(height=0),
            "too wide": jpeg(width=8193),
            "too tall": jpeg(height=8193),
            "truncated header": jpeg()[:9],
            "segment past end": b"\xff\xd8\xff\xe0\xff\xff\x00\x00",
            "bad marker": b"\xff\xd8\xff\xe0\x00\x02\x00\x00\x00\x00",
        }
        for name, body in cases.items():
            with self.subTest(name=name), self.assertRaises(InvalidFrame):
                parse_frame(digest(body), body)

    def test_enforces_the_byte_limit_before_anything_else(self):
        base = jpeg()
        exact = base[:-2] + bytes(MAX_FRAME_BYTES - len(base)) + base[-2:]
        self.assertEqual(len(exact), MAX_FRAME_BYTES)
        self.assertEqual(parse_frame(digest(exact), exact), (64, 48))
        over = exact + b"\0"
        with self.assertRaises(FrameTooLarge):
            parse_frame("0" * 64, over)
        self.assertTrue(issubclass(FrameTooLarge, InvalidFrame))
