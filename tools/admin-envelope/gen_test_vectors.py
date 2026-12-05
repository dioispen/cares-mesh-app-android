#!/usr/bin/env python3
"""產生 Kotlin（App）與管理後台（Dart）共用的 Admin Envelope 測試向量（test_vectors.json）。

所有金鑰與一次性金鑰皆由固定種子衍生，輸出可逐位元組重現。
向量涵蓋明文編碼（各欄位上限、UTF-8 字元邊界截斷、presence 各位元、選項代碼與位元圖、
uid 為空與超過 36 bytes）、加密輸出與中間值、以及管理後台必須拒收的反例（keyId 0、
竄改密文／tag／ephemeralPublicKey、搬到別的 Reporter Handle、未知 keyId、長度不符、
不認得的 formatVersion）。

用法：
  python tools/admin-envelope/gen_test_vectors.py          # 印出 JSON
  python tools/admin-envelope/gen_test_vectors.py --write  # 更新 tools/admin-envelope/test_vectors.json
"""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path

from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey

import envelope_format as ef

HERE = Path(__file__).resolve().parent
VECTORS_PATH = HERE / "test_vectors.json"


def seed(label: str) -> bytes:
    return hashlib.sha256(label.encode("utf-8")).digest()


def _x25519(label: str) -> X25519PrivateKey:
    return X25519PrivateKey.from_private_bytes(seed(label))


def _survey_to_dict(survey: ef.SurveyFields | None) -> dict | None:
    if survey is None:
        return None
    return {
        "injuries": list(survey.injuries),
        "mobility": survey.mobility,
        "location": survey.location,
        "companions": survey.companions,
        "housing": survey.housing,
        "needs": list(survey.needs),
        "vulnerable": list(survey.vulnerable),
        "selfVulnerable": list(survey.self_vulnerable),
        "notes": survey.notes,
    }


def _fields_to_dict(fields: ef.PlaintextFields) -> dict:
    return {
        "uid": fields.uid,
        "name": fields.name,
        "area": fields.area,
        "phone": fields.phone,
        "bloodType": fields.blood_type,
        "medicalInfo": fields.medical_info,
        "emergencyContactName": fields.emergency_contact_name,
        "emergencyContactPhone": fields.emergency_contact_phone,
        "emergencyContactRelation": fields.emergency_contact_relation,
        "survey": _survey_to_dict(fields.survey),
    }


def _decoded_to_dict(decoded: ef.DecodedPlaintext) -> dict:
    return {
        "formatVersion": decoded.format_version,
        "presence": decoded.presence,
        "hasAccount": decoded.has_account,
        "hasSurvey": decoded.has_survey,
        "truncated": decoded.truncated,
        **_fields_to_dict(decoded.fields),
    }


def build_vectors() -> dict:
    """建構所有正例與反例測試向量，並以私鑰自我驗證每一組。"""
    admin1 = _x25519("cares-admin-envelope-test/admin-01")
    admin2 = _x25519("cares-admin-envelope-test/admin-02")
    private_keys = {0x01: admin1, 0x02: admin2}
    public_keys = {k: ef.raw_public(v) for k, v in private_keys.items()}

    cases: list[tuple[str, str, int, bytes, str, ef.PlaintextFields]] = [
        (
            "V1_full_survey",
            "已登入、完整狀況調查（含輕傷與重傷、needs 跨 2 bytes 位元圖）",
            0x01,
            bytes.fromhex("a1b2c3d4e5f6"),
            "cares-admin-envelope-test/eph-v1",
            ef.PlaintextFields(
                uid="u1a2b3c4d5e6f7g8h9i0j1k2l3m4",
                name="陳小明",
                area="台北市大安區仁愛里",
                phone="0912-345-678",
                blood_type="O 型",
                medical_info="高血壓、對盤尼西林過敏",
                emergency_contact_name="陳大明",
                emergency_contact_phone="0987-654-321",
                emergency_contact_relation="兄長",
                survey=ef.SurveyFields(
                    injuries=("擦傷", "頭暈 / 頭痛", "大量出血", "曾短暫失去意識"),
                    mobility="需要協助才能移動",
                    location="家中",
                    companions=3,
                    housing="輕微損壞，仍可居住",
                    needs=("飲用水", "醫療協助", "心理支持"),
                    vulnerable=("長者", "寵物"),
                    self_vulnerable=("慢性病患",),
                    notes="三樓樓梯受損，請由後門進入",
                ),
            ),
        ),
        (
            "V2_sos_no_survey",
            "已登入、只舉 SOS 沒有狀況調查（presence = 0x01）",
            0x01,
            bytes.fromhex("112233445566"),
            "cares-admin-envelope-test/eph-v2",
            ef.PlaintextFields(
                uid="sosUserUid1234567890abcdefgh",
                name="林美華",
                area="新北市板橋區",
                phone="0922333444",
                blood_type="AB 型",
                medical_info="氣喘",
                emergency_contact_name="林爸爸",
                emergency_contact_phone="0911222333",
                emergency_contact_relation="父親",
                survey=None,
            ),
        ),
        (
            "V3_unauthenticated",
            "未登入（uid 為空）但有狀況調查（presence = 0x02）",
            0x01,
            bytes.fromhex("010203040506"),
            "cares-admin-envelope-test/eph-v3",
            ef.PlaintextFields(
                uid=None,
                name="王訪客",
                area="花蓮市",
                phone="",
                blood_type=None,
                medical_info="",
                emergency_contact_name="",
                emergency_contact_phone="",
                emergency_contact_relation="",
                survey=ef.SurveyFields(
                    injuries=("割傷",),
                    mobility="可自行行動",
                    location="避難所 / 收容處",
                    companions=0,
                    housing="不清楚",
                    needs=("食物", "電力 / 充電"),
                    vulnerable=(),
                    self_vulnerable=(),
                    notes="目前安全",
                ),
            ),
        ),
        (
            "V4_minimal_empty",
            "未登入、無狀況調查、全欄位留空（presence = 0x00）",
            0x01,
            bytes.fromhex("000000000001"),
            "cares-admin-envelope-test/eph-v4",
            ef.PlaintextFields(),
        ),
        (
            "V5_exact_limits",
            "所有欄位都在上限邊界（合計 303 bytes + 17 bytes 補 0，不截斷，presence = 0x03）",
            0x01,
            bytes.fromhex("abcdef012345"),
            "cares-admin-envelope-test/eph-v5",
            ef.PlaintextFields(
                uid="u" * ef.MAX_UID_BYTES,
                name="甲乙丙丁戊己",  # 6 × 3 = 18 bytes
                area="台北市信義區松壽路十段",  # 10 × 3 = 30 bytes
                phone="0912-3456-789012",  # 16 ASCII bytes
                blood_type="不清楚",  # 最後一個選項 (code 5)
                medical_info="一二三四五六七八九十一二三四五六七八九十",  # 20 × 3 = 60 bytes
                emergency_contact_name="子丑寅卯辰巳",  # 6 × 3 = 18 bytes
                emergency_contact_phone="0987-6543-210987",  # 16 ASCII bytes
                emergency_contact_relation="外曾祖母",  # 4 × 3 = 12 bytes
                survey=ef.SurveyFields(
                    injuries=ef.MINOR_INJURY_OPTIONS + ef.SEVERE_INJURY_OPTIONS,  # 0x7FFF
                    mobility=ef.MOBILITY_OPTIONS[-1],  # code 3
                    location=ef.LOCATION_OPTIONS[-1],  # code 5
                    companions=255,
                    housing=ef.HOUSING_OPTIONS[-1],  # code 4
                    needs=ef.NEED_OPTIONS,  # 0x01FF
                    vulnerable=ef.VULNERABLE_OPTIONS,  # 0x3F
                    self_vulnerable=ef.SELF_VULNERABLE_OPTIONS,  # 0x0F
                    notes="一二三四五六七八九十一二三四五六七八九十一二三四五",  # 25 × 3 = 75 bytes
                ),
            ),
        ),
        (
            "V6_truncation_utf8_boundaries",
            "多欄位超過上限且跨 UTF-8 多位元組字元邊界（含 3-byte 中文與 4-byte emoji），presence = 0x07",
            0x01,
            bytes.fromhex("5566778899aa"),
            "cares-admin-envelope-test/eph-v6",
            ef.PlaintextFields(
                uid="truncUser0123456789abcdef012",
                name="A一二三四五六",  # 1 + 18 = 19 bytes > 18 → 截成 "A一二三四五" (16 bytes)
                area="區" * 11,  # 33 bytes > 30 → 截成 10 個字 (30 bytes)
                phone="09123456789012345678",  # 20 > 16 → 截成 16 bytes
                blood_type="B 型",
                medical_info="AB" + "病" * 20,  # 2 + 60 = 62 > 60 → "AB" + 19 個「病」(59 bytes)
                emergency_contact_name="聯絡人一二三四",  # 21 > 18 → 6 個字 (18 bytes)
                emergency_contact_phone="09876543210987654",  # 17 > 16 → 16 bytes
                emergency_contact_relation="親戚關係一",  # 15 > 12 → 4 個字 (12 bytes)
                survey=ef.SurveyFields(
                    injuries=("扭傷", "脊椎傷害"),
                    mobility="無法移動",
                    location="戶外或車上",
                    companions=300,  # 超過 255 記為 255
                    housing="嚴重損壞，暫時無法居住",
                    needs=("藥品", "臨時住所"),
                    vulnerable=("幼童", "孕婦"),
                    self_vulnerable=("長者", "孕婦"),
                    # 72 ASCII + 4-byte emoji = 76 bytes > 75 → emoji 跨過 75-byte 邊界，整顆捨棄，留 72 bytes
                    notes=("x" * 72) + "\U0001F691",
                ),
            ),
        ),
        (
            "V7_uid_too_long",
            "uid 超過 36 bytes（37 bytes）時 uid 留空、presence bit0 = 0、且不設截斷旗標 bit2",
            0x01,
            bytes.fromhex("deadbeefcafe"),
            "cares-admin-envelope-test/eph-v7",
            ef.PlaintextFields(
                uid="x" * (ef.MAX_UID_BYTES + 1),
                name="張三",
                area="台中市",
                phone="0900111222",
                blood_type="A 型",
                survey=None,
            ),
        ),
        (
            "V8_key_id_02",
            "以 keyId 0x02 加密（驗證換 key 與 info／aad 的 keyId 綁定）",
            0x02,
            bytes.fromhex("123456789abc"),
            "cares-admin-envelope-test/eph-v8",
            ef.PlaintextFields(
                uid="key2UserUid00000000000000001",
                name="李四",
                area="高雄市前鎮區",
                phone="0933444555",
                blood_type="A 型",
                survey=ef.SurveyFields(
                    injuries=("四肢骨折",),
                    mobility="無法移動",
                    location="親友住處",
                    companions=1,
                    housing="沒有損壞",
                    needs=("交通接送",),
                    vulnerable=("身心障礙者",),
                    self_vulnerable=("身心障礙者",),
                    notes="需要輪椅",
                ),
            ),
        ),
    ]

    positive_vectors = []
    v1_envelope: bytes | None = None
    v1_handle: bytes | None = None

    for vec_id, description, key_id, handle, eph_label, fields in cases:
        plaintext = ef.encode_plaintext(fields)
        eph = _x25519(eph_label)
        envelope, trace = ef.seal(
            plaintext,
            reporter_handle=handle,
            key_id=key_id,
            admin_public=public_keys[key_id],
            ephemeral_private=eph,
        )
        # 自我驗證：以管理端私鑰解開，確認明文與欄位一致
        opened_key_id, opened_plaintext, decoded = ef.open_envelope(
            envelope,
            reporter_handle=handle,
            private_keys=private_keys,
        )
        assert opened_key_id == key_id
        assert opened_plaintext == plaintext
        assert ef.encode_plaintext(decoded.fields)[:1] == plaintext[:1]

        if vec_id == "V1_full_survey":
            v1_envelope = envelope
            v1_handle = handle

        positive_vectors.append({
            "id": vec_id,
            "description": description,
            "keyId": key_id,
            "reporterHandleHex": handle.hex(),
            "ephemeralPrivateHex": ef.raw_private(eph).hex(),
            "ephemeralPublicHex": ef.raw_public(eph).hex(),
            "input": _fields_to_dict(fields),
            "expectedDecoded": _decoded_to_dict(decoded),
            "plaintextHex": plaintext.hex(),
            "trace": {
                "sharedHex": trace["shared"].hex(),
                "keyHex": trace["key"].hex(),
                "nonceHex": trace["nonce"].hex(),
                "aadHex": trace["aad"].hex(),
            },
            "envelopeHex": envelope.hex(),
        })

    assert v1_envelope is not None and v1_handle is not None

    # 反例（每一組都必須解不開）
    def flip_byte(data: bytes, idx: int) -> bytes:
        mut = bytearray(data)
        mut[idx] ^= 0x01
        return bytes(mut)

    # N1: keyId = 0x00（無金鑰／實驗填充）
    n1_body = b"".join(seed(f"cares-admin-envelope-test/filler-{i}") for i in range(12))[:ef.ENVELOPE_SIZE - 1]
    n1_envelope = ef.filler(lambda n: n1_body[:n])

    # N8: 合法加密但明文 formatVersion = 2
    bad_ver_pt = bytearray(ef.PLAINTEXT_SIZE)
    bad_ver_pt[0] = 0x02
    n8_handle = bytes.fromhex("a1b2c3d4e5f6")
    n8_envelope, _ = ef.seal(
        bytes(bad_ver_pt),
        reporter_handle=n8_handle,
        key_id=0x01,
        admin_public=public_keys[0x01],
        ephemeral_private=_x25519("cares-admin-envelope-test/eph-n8"),
    )

    negative_cases = [
        ("N1_key_id_zero", "keyId 為 0x00（無金鑰／實驗發送器），管理後台不解密", v1_handle, n1_envelope, "no_key"),
        ("N2_tampered_ciphertext", "V1 的密文被竄改 1 bit，GCM 驗證必須失敗", v1_handle, flip_byte(v1_envelope, 40), "bad_envelope"),
        ("N3_tampered_tag", "V1 的 GCM tag 被竄改 1 bit，GCM 驗證必須失敗", v1_handle, flip_byte(v1_envelope, ef.ENVELOPE_SIZE - 1), "bad_envelope"),
        ("N4_tampered_ephemeral_public", "V1 的 ephemeralPublicKey 被竄改 1 bit，解密必須失敗", v1_handle, flip_byte(v1_envelope, 1), "bad_envelope"),
        ("N5_wrong_handle", "V1 的密文搬到另一個 Reporter Handle 底下，salt／aad 不符，必須解不開", bytes.fromhex("fedcba987654"), v1_envelope, "bad_envelope"),
        ("N6_unknown_key_id", "V1 的 keyId 改成不存在的 0x09，必須解不開", v1_handle, bytes([0x09]) + v1_envelope[1:], "bad_envelope"),
        ("N7_wrong_length", "長度少 1 byte（368 bytes），必須拒收", v1_handle, v1_envelope[:-1], "bad_envelope"),
        ("N8_bad_format_version", "GCM 合法但明文 formatVersion = 2（不認得的版本），必須拒收", n8_handle, n8_envelope, "bad_envelope"),
    ]

    negative_vectors = []
    for vec_id, description, handle, env_bytes, expected_outcome in negative_cases:
        try:
            ef.open_envelope(env_bytes, reporter_handle=handle, private_keys=private_keys)
        except ef.EnvelopeError:
            pass
        else:
            raise AssertionError(f"反例 {vec_id} 竟然解開了")
        negative_vectors.append({
            "id": vec_id,
            "description": description,
            "reporterHandleHex": handle.hex(),
            "envelopeHex": env_bytes.hex(),
            "expectedOutcome": expected_outcome,
        })

    return {
        "formatVersion": ef.FORMAT_VERSION,
        "envelopeSize": ef.ENVELOPE_SIZE,
        "plaintextSize": ef.PLAINTEXT_SIZE,
        "context": ef.CONTEXT.decode("ascii"),
        "byteOrder": "big-endian",
        "options": {
            "minorInjuryOptions": list(ef.MINOR_INJURY_OPTIONS),
            "severeInjuryOptions": list(ef.SEVERE_INJURY_OPTIONS),
            "mobilityOptions": list(ef.MOBILITY_OPTIONS),
            "locationOptions": list(ef.LOCATION_OPTIONS),
            "housingOptions": list(ef.HOUSING_OPTIONS),
            "needOptions": list(ef.NEED_OPTIONS),
            "vulnerableOptions": list(ef.VULNERABLE_OPTIONS),
            "selfVulnerableOptions": list(ef.SELF_VULNERABLE_OPTIONS),
            "bloodTypes": list(ef.BLOOD_TYPES),
        },
        "keys": {
            "0x01": {
                "keyId": 0x01,
                "privateHex": ef.raw_private(admin1).hex(),
                "publicHex": public_keys[0x01].hex(),
            },
            "0x02": {
                "keyId": 0x02,
                "privateHex": ef.raw_private(admin2).hex(),
                "publicHex": public_keys[0x02].hex(),
            },
        },
        "vectors": positive_vectors,
        "negativeVectors": negative_vectors,
    }


def render_vectors_json() -> str:
    return json.dumps(build_vectors(), ensure_ascii=False, indent=2) + "\n"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="產生 Admin Envelope 跨語言測試向量 JSON")
    parser.add_argument("--write", action="store_true", help=f"寫入 {VECTORS_PATH}")
    args = parser.parse_args(argv)
    rendered = render_vectors_json()
    if args.write:
        VECTORS_PATH.write_text(rendered, encoding="utf-8")
    else:
        print(rendered, end="")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
