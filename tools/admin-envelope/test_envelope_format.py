"""envelope_format：Admin Envelope 明文編解碼與加密／解密的單元測試。"""

import hashlib
import struct
import unittest

from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey

import envelope_format as ef


def x25519(label: str) -> X25519PrivateKey:
    return X25519PrivateKey.from_private_bytes(hashlib.sha256(label.encode()).digest())


ADMIN_KEY = x25519("unit-test/admin")
ADMIN_PUB = ef.raw_public(ADMIN_KEY)
HANDLE = bytes.fromhex("a1b2c3d4e5f6")


class OptionOrderLockTest(unittest.TestCase):
    """選項清單的順序是線路格式的一部分（docs/ADMIN_ENVELOPE_V1.md 第 5 節），不得刪除或調換。"""

    def test_minor_injury_options_order(self):
        self.assertEqual(
            (
                "擦傷",
                "割傷",
                "瘀傷 / 撞傷",
                "扭傷",
                "燙傷（輕度）",
                "頭暈 / 頭痛",
                "手指或腳趾骨折",
                "輕度呼吸不適",
            ),
            ef.MINOR_INJURY_OPTIONS,
        )

    def test_severe_injury_options_order(self):
        self.assertEqual(
            (
                "四肢骨折",
                "大量出血",
                "嚴重燙傷",
                "頭部外傷",
                "胸腹部外傷",
                "脊椎傷害",
                "曾短暫失去意識",
            ),
            ef.SEVERE_INJURY_OPTIONS,
        )

    def test_mobility_options_order(self):
        self.assertEqual(
            ("可自行行動", "需要協助才能移動", "無法移動"),
            ef.MOBILITY_OPTIONS,
        )

    def test_location_options_order(self):
        self.assertEqual(
            ("家中", "避難所 / 收容處", "親友住處", "戶外或車上", "其他"),
            ef.LOCATION_OPTIONS,
        )

    def test_housing_options_order(self):
        self.assertEqual(
            ("沒有損壞", "輕微損壞，仍可居住", "嚴重損壞，暫時無法居住", "不清楚"),
            ef.HOUSING_OPTIONS,
        )

    def test_need_options_order(self):
        self.assertEqual(
            (
                "飲用水",
                "食物",
                "藥品",
                "醫療協助",
                "電力 / 充電",
                "保暖衣物",
                "臨時住所",
                "交通接送",
                "心理支持",
            ),
            ef.NEED_OPTIONS,
        )

    def test_vulnerable_options_order(self):
        self.assertEqual(
            ("長者", "幼童", "孕婦", "身心障礙者", "慢性病患", "寵物"),
            ef.VULNERABLE_OPTIONS,
        )

    def test_self_vulnerable_options_order(self):
        self.assertEqual(
            ("長者", "孕婦", "身心障礙者", "慢性病患"),
            ef.SELF_VULNERABLE_OPTIONS,
        )

    def test_blood_types_order(self):
        self.assertEqual(
            ("A 型", "B 型", "O 型", "AB 型", "不清楚"),
            ef.BLOOD_TYPES,
        )


class TruncateUtf8Test(unittest.TestCase):
    def test_within_limit_is_unchanged(self):
        self.assertEqual((b"hello", False), ef.truncate_utf8("hello", 5))
        self.assertEqual(("陳小明".encode("utf-8"), False), ef.truncate_utf8("陳小明", 9))

    def test_truncates_on_3_byte_cjk_boundary(self):
        # 1 ASCII + 6 CJK = 19 bytes > 18 → 保留 1 ASCII + 5 CJK = 16 bytes
        raw, truncated = ef.truncate_utf8("A一二三四五六", 18)
        self.assertTrue(truncated)
        self.assertEqual("A一二三四五", raw.decode("utf-8"))
        self.assertEqual(16, len(raw))

    def test_truncates_on_2_byte_utf8_boundary(self):
        # "aé" = 1 + 2 = 3 bytes; limit = 2 → "a"
        raw, truncated = ef.truncate_utf8("aé", 2)
        self.assertTrue(truncated)
        self.assertEqual("a", raw.decode("utf-8"))

    def test_truncates_on_4_byte_emoji_boundary(self):
        # 2 ASCII + 4-byte emoji = 6 bytes; limit = 5 → "ab"
        raw, truncated = ef.truncate_utf8("ab\U0001F691", 5)
        self.assertTrue(truncated)
        self.assertEqual("ab", raw.decode("utf-8"))
        # 單顆 4-byte emoji、上限 3 → 截為空
        raw2, truncated2 = ef.truncate_utf8("\U0001F691", 3)
        self.assertTrue(truncated2)
        self.assertEqual(b"", raw2)


class PlaintextEncodingTest(unittest.TestCase):
    def test_empty_fields_produce_320_bytes_with_zero_presence_and_zero_padding(self):
        pt = ef.encode_plaintext(ef.PlaintextFields())
        self.assertEqual(ef.PLAINTEXT_SIZE, len(pt))
        self.assertEqual(ef.FORMAT_VERSION, pt[0])
        self.assertEqual(0x00, pt[1])
        self.assertEqual(bytes(ef.PLAINTEXT_SIZE - 2), pt[2:])

        decoded = ef.decode_plaintext(pt)
        self.assertFalse(decoded.has_account)
        self.assertFalse(decoded.has_survey)
        self.assertFalse(decoded.truncated)
        self.assertIsNone(decoded.fields.uid)
        self.assertIsNone(decoded.fields.survey)

    def test_presence_flags_combinations(self):
        # 只有帳號
        pt_acc = ef.encode_plaintext(ef.PlaintextFields(uid="abc"))
        self.assertEqual(ef.PRESENCE_HAS_ACCOUNT, pt_acc[1])
        # 只有狀況調查
        pt_survey = ef.encode_plaintext(ef.PlaintextFields(survey=ef.SurveyFields()))
        self.assertEqual(ef.PRESENCE_HAS_SURVEY, pt_survey[1])
        # 帳號 + 狀況調查 + 截斷
        pt_all = ef.encode_plaintext(ef.PlaintextFields(
            uid="abc",
            name="名" * 7,  # 21 > 18
            survey=ef.SurveyFields(),
        ))
        self.assertEqual(
            ef.PRESENCE_HAS_ACCOUNT | ef.PRESENCE_HAS_SURVEY | ef.PRESENCE_TRUNCATED,
            pt_all[1],
        )

    def test_uid_at_36_bytes_kept_and_over_36_bytes_dropped_without_truncated_flag(self):
        pt36 = ef.encode_plaintext(ef.PlaintextFields(uid="a" * 36))
        d36 = ef.decode_plaintext(pt36)
        self.assertTrue(d36.has_account)
        self.assertFalse(d36.truncated)
        self.assertEqual("a" * 36, d36.fields.uid)

        pt37 = ef.encode_plaintext(ef.PlaintextFields(uid="a" * 37))
        d37 = ef.decode_plaintext(pt37)
        self.assertFalse(d37.has_account)
        self.assertFalse(d37.truncated)
        self.assertIsNone(d37.fields.uid)

    def test_injuries_and_needs_big_endian_bitmaps(self):
        # 輕傷 bit 0 ("擦傷") + 重傷 bit 8 ("四肢骨折") + 重傷 bit 14 ("曾短暫失去意識") = 0x4101
        # needs bit 0 ("飲用水") + bit 8 ("心理支持") = 0x0101
        pt = ef.encode_plaintext(ef.PlaintextFields(
            survey=ef.SurveyFields(
                injuries=("曾短暫失去意識", "擦傷", "四肢骨折"),
                needs=("心理支持", "飲用水"),
            ),
        ))
        # offset: version(1) + presence(1) + uid(1) + name(1) + area(1) = 5
        injuries_mask = struct.unpack_from(">H", pt, 5)[0]
        self.assertEqual(0x4101, injuries_mask)
        # needs offset: 5 + injuries(2) + mobility(1) + location(1) + companions(1) + housing(1) = 11
        needs_mask = struct.unpack_from(">H", pt, 11)[0]
        self.assertEqual(0x0101, needs_mask)

        decoded = ef.decode_plaintext(pt)
        self.assertEqual(("擦傷", "四肢骨折", "曾短暫失去意識"), decoded.fields.survey.injuries)
        self.assertEqual(("飲用水", "心理支持"), decoded.fields.survey.needs)

    def test_companions_clamped_to_0_255(self):
        pt_neg = ef.encode_plaintext(ef.PlaintextFields(survey=ef.SurveyFields(companions=-5)))
        self.assertEqual(0, ef.decode_plaintext(pt_neg).fields.survey.companions)

        pt_big = ef.encode_plaintext(ef.PlaintextFields(survey=ef.SurveyFields(companions=999)))
        decoded = ef.decode_plaintext(pt_big)
        self.assertEqual(255, decoded.fields.survey.companions)
        self.assertFalse(decoded.truncated)

    def test_max_length_payload_uses_303_bytes_and_17_zero_padding_bytes(self):
        fields = ef.PlaintextFields(
            uid="u" * ef.MAX_UID_BYTES,
            name="a" * ef.MAX_NAME_BYTES,
            area="b" * ef.MAX_AREA_BYTES,
            phone="1" * ef.MAX_PHONE_BYTES,
            blood_type=ef.BLOOD_TYPES[-1],
            medical_info="c" * ef.MAX_MEDICAL_INFO_BYTES,
            emergency_contact_name="d" * ef.MAX_EMERGENCY_CONTACT_NAME_BYTES,
            emergency_contact_phone="2" * ef.MAX_EMERGENCY_CONTACT_PHONE_BYTES,
            emergency_contact_relation="e" * ef.MAX_EMERGENCY_CONTACT_RELATION_BYTES,
            survey=ef.SurveyFields(
                injuries=ef.MINOR_INJURY_OPTIONS + ef.SEVERE_INJURY_OPTIONS,
                mobility=ef.MOBILITY_OPTIONS[-1],
                location=ef.LOCATION_OPTIONS[-1],
                companions=255,
                housing=ef.HOUSING_OPTIONS[-1],
                needs=ef.NEED_OPTIONS,
                vulnerable=ef.VULNERABLE_OPTIONS,
                self_vulnerable=ef.SELF_VULNERABLE_OPTIONS,
                notes="f" * ef.MAX_NOTES_BYTES,
            ),
        )
        pt = ef.encode_plaintext(fields)
        self.assertEqual(320, len(pt))
        # 第 302 byte 是 notes 的最後一個 'f'，最後 17 bytes 必須全為 0
        self.assertEqual(ord("f"), pt[302])
        self.assertEqual(bytes(17), pt[303:])
        decoded = ef.decode_plaintext(pt)
        self.assertFalse(decoded.truncated)
        self.assertEqual(fields, decoded.fields)

    def test_decode_rejects_unknown_format_version_and_wrong_length(self):
        with self.assertRaises(ef.EnvelopeError):
            ef.decode_plaintext(bytes(319))
        bad_ver = bytearray(ef.encode_plaintext(ef.PlaintextFields()))
        bad_ver[0] = 0x02
        with self.assertRaises(ef.EnvelopeError):
            ef.decode_plaintext(bytes(bad_ver))


class SealAndOpenTest(unittest.TestCase):
    def test_seal_and_open_round_trip(self):
        fields = ef.PlaintextFields(
            uid="uid-round-trip",
            name="林測試",
            area="台南市東區",
            phone="0912345678",
            blood_type="O 型",
            survey=ef.SurveyFields(injuries=("割傷",), mobility="可自行行動", companions=2),
        )
        pt = ef.encode_plaintext(fields)
        env, _ = ef.seal(pt, reporter_handle=HANDLE, key_id=0x01, admin_public=ADMIN_PUB)
        self.assertEqual(ef.ENVELOPE_SIZE, len(env))
        self.assertEqual(0x01, env[0])

        key_id, opened_pt, decoded = ef.open_envelope(env, reporter_handle=HANDLE, private_keys={0x01: ADMIN_KEY})
        self.assertEqual(0x01, key_id)
        self.assertEqual(pt, opened_pt)
        self.assertEqual(fields, decoded.fields)

    def test_same_ciphertext_under_different_handle_cannot_be_opened(self):
        pt = ef.encode_plaintext(ef.PlaintextFields(uid="u1", name="王五"))
        env, _ = ef.seal(pt, reporter_handle=HANDLE, key_id=0x01, admin_public=ADMIN_PUB)
        with self.assertRaises(ef.EnvelopeError):
            ef.open_envelope(env, reporter_handle=bytes.fromhex("000000000000"), private_keys={0x01: ADMIN_KEY})

    def test_tampered_ciphertext_or_tag_or_key_id_fails(self):
        pt = ef.encode_plaintext(ef.PlaintextFields(uid="u1"))
        env, _ = ef.seal(pt, reporter_handle=HANDLE, key_id=0x01, admin_public=ADMIN_PUB)
        for pos in (1, 33, 200, 368):
            tampered = bytearray(env)
            tampered[pos] ^= 0x80
            with self.assertRaises(ef.EnvelopeError, msg=f"byte {pos}"):
                ef.open_envelope(bytes(tampered), reporter_handle=HANDLE, private_keys={0x01: ADMIN_KEY})

    def test_filler_starts_with_key_id_zero_and_cannot_be_opened(self):
        env = ef.filler(lambda n: bytes([0xAA]) * n)
        self.assertEqual(ef.ENVELOPE_SIZE, len(env))
        self.assertEqual(0x00, env[0])
        self.assertEqual(bytes([0xAA]) * 368, env[1:])
        with self.assertRaises(ef.EnvelopeError):
            ef.open_envelope(env, reporter_handle=HANDLE, private_keys={0x01: ADMIN_KEY})

    def test_seal_rejects_key_id_zero_and_small_order_public_key(self):
        pt = ef.encode_plaintext(ef.PlaintextFields())
        with self.assertRaises(ef.EnvelopeError):
            ef.seal(pt, reporter_handle=HANDLE, key_id=0x00, admin_public=ADMIN_PUB)
        with self.assertRaises(ef.EnvelopeError):
            ef.seal(pt, reporter_handle=HANDLE, key_id=0x01, admin_public=bytes(32))


if __name__ == "__main__":
    unittest.main()
