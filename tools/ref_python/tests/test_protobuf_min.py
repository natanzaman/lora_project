import unittest

from festy_mesh import protobuf_min as pb
from festy_mesh.protobuf_min import ProtoError, decode_varint, iter_fields

U64_MAX = (1 << 64) - 1


def fields(data: bytes) -> list:
    return list(iter_fields(data))


class VarintRuleTests(unittest.TestCase):
    """Spec 3.2 rule 1."""

    def test_max_u64_ten_bytes(self) -> None:
        data = b"\xff" * 9 + b"\x01"
        self.assertEqual(decode_varint(data, 0), (U64_MAX, 10))
        self.assertEqual(pb.encode_varint(U64_MAX), data)

    def test_tenth_byte_above_one_rejected(self) -> None:
        for last in (0x02, 0x03, 0x7F):
            with self.assertRaises(ProtoError, msg=hex(last)):
                decode_varint(b"\xff" * 9 + bytes([last]), 0)
        # also when the low 63 bits are zero: 2^64 exactly
        with self.assertRaises(ProtoError):
            decode_varint(b"\x80" * 9 + b"\x02", 0)

    def test_unfinished_after_ten_bytes_rejected(self) -> None:
        for data in (b"\x80" * 10 + b"\x00", b"\xff" * 10 + b"\x01", b"\x81" + b"\x80" * 9 + b"\x00"):
            with self.assertRaises(ProtoError):
                decode_varint(data, 0)

    def test_non_minimal_padding_accepted(self) -> None:
        self.assertEqual(decode_varint(b"\x81\x00", 0), (1, 2))
        self.assertEqual(decode_varint(b"\x81" + b"\x80" * 8 + b"\x00", 0), (1, 10))
        self.assertEqual(decode_varint(b"\x80" * 9 + b"\x00", 0), (0, 10))
        self.assertEqual(decode_varint(b"\x80" * 9 + b"\x01", 0), (1 << 63, 10))

    def test_truncated(self) -> None:
        for data in (b"", b"\x80", b"\xff" * 9):
            with self.assertRaises(ProtoError):
                decode_varint(data, 0)


class TagRuleTests(unittest.TestCase):
    """Spec 3.2 rules 2 and 3."""

    def test_field_number_bounds(self) -> None:
        top = (1 << 29) - 1
        self.assertEqual(fields(pb.encode_varint(top << 3) + b"\x00"), [(top, 0, 0)])
        for bad_tag in (0, 1, 2, 5, (1 << 29) << 3, 1 << 32, (1 << 32) | 2, U64_MAX):
            with self.assertRaises(ProtoError, msg=hex(bad_tag)):
                fields(pb.encode_varint(bad_tag) + b"\x00" * 8)

    def test_non_minimal_tag_accepted(self) -> None:
        self.assertEqual(fields(b"\x88\x00\x05"), [(1, 0, 5)])
        self.assertEqual(fields(b"\x88" + b"\x80" * 8 + b"\x00\x05"), [(1, 0, 5)])

    def test_group_and_reserved_wire_types_rejected(self) -> None:
        for wt in (3, 4, 6, 7):
            for field in (1, 5, 99, (1 << 29) - 1):
                with self.assertRaises(ProtoError, msg=(field, wt)):
                    fields(pb.encode_varint(field << 3 | wt) + b"\x00" * 8)

    def test_fields_before_error_are_yielded(self) -> None:
        got = []
        with self.assertRaises(ProtoError):
            for f in iter_fields(b"\x08\x02\x0b"):
                got.append(f)
        self.assertEqual(got, [(1, 0, 2)])


class ValueRuleTests(unittest.TestCase):
    """Spec 3.2 rule 4."""

    def test_fixed_widths(self) -> None:
        self.assertEqual(fields(b"\x0d\x01\x02\x03\x04"), [(1, 5, 0x04030201)])
        self.assertEqual(fields(b"\x09" + bytes(range(1, 9))), [(1, 1, 0x0807060504030201)])
        for data in (b"\x0d\x01\x02\x03", b"\x09" + bytes(7)):
            with self.assertRaises(ProtoError):
                fields(data)

    def test_length_compared_as_full_64_bit(self) -> None:
        self.assertEqual(fields(b"\x0a\x02ab"), [(1, 2, b"ab")])
        for length in (3, 1 << 32, (1 << 32) + 2, 1 << 63, U64_MAX):
            with self.assertRaises(ProtoError, msg=hex(length)):
                fields(b"\x0a" + pb.encode_varint(length) + b"ab")

    def test_non_minimal_length_accepted(self) -> None:
        self.assertEqual(fields(b"\x0a\x82\x80\x00ab"), [(1, 2, b"ab")])

    def test_ends_inside_tag_or_value(self) -> None:
        for data in (b"\x88", b"\x08", b"\x08\x80", b"\x0a", b"\x0a\x01", b"\x0a\x80"):
            with self.assertRaises(ProtoError, msg=data.hex()):
                fields(data)


if __name__ == "__main__":
    unittest.main()
