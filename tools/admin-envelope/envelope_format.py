"""Admin Envelope 的明文編解碼與加密／解密（docs/ADMIN_ENVELOPE_V1.md 第 4、5 節）。

gen_test_vectors.py 與管理端工具共用這一份實作。所有多位元組整數欄位皆採 big-endian，
與 BinaryProtocol、HealthReportPayload、AdminNoticePayload 一致。
"""

from __future__ import annotations

import secrets
import struct
from dataclasses import dataclass
from typing import Mapping, Sequence

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

FORMAT_VERSION = 0x01
ENVELOPE_SIZE = 369
PLAINTEXT_SIZE = 320
PUBLIC_KEY_SIZE = 32
PRIVATE_KEY_SIZE = 32
HANDLE_SIZE = 6
GCM_TAG_SIZE = 16
KEY_ID_NONE = 0x00

CONTEXT = b"CARES-ADMIN-ENVELOPE-v1"
OKM_SIZE = 44
AES_KEY_SIZE = 32
NONCE_SIZE = 12

PRESENCE_HAS_ACCOUNT = 0x01
PRESENCE_HAS_SURVEY = 0x02
PRESENCE_TRUNCATED = 0x04
PRESENCE_KNOWN_MASK = PRESENCE_HAS_ACCOUNT | PRESENCE_HAS_SURVEY | PRESENCE_TRUNCATED

# 長度上限（UTF-8 bytes，docs/ADMIN_ENVELOPE_V1.md 第 5、6 節）
MAX_UID_BYTES = 36
MAX_NAME_BYTES = 18
MAX_AREA_BYTES = 30
MAX_PHONE_BYTES = 16
MAX_MEDICAL_INFO_BYTES = 60
MAX_EMERGENCY_CONTACT_NAME_BYTES = 18
MAX_EMERGENCY_CONTACT_PHONE_BYTES = 16
MAX_EMERGENCY_CONTACT_RELATION_BYTES = 12
MAX_NOTES_BYTES = 75

# 選項代碼表：順序是線路格式的一部分（見 flutter_ui/lib/models/health_survey.dart、profile_validation.dart）。
# 新選項只能加在尾端，不得刪除或調換順序；要調整必須升 FORMAT_VERSION。
MINOR_INJURY_OPTIONS: tuple[str, ...] = (
    "擦傷",
    "割傷",
    "瘀傷 / 撞傷",
    "扭傷",
    "燙傷（輕度）",
    "頭暈 / 頭痛",
    "手指或腳趾骨折",
    "輕度呼吸不適",
)
SEVERE_INJURY_OPTIONS: tuple[str, ...] = (
    "四肢骨折",
    "大量出血",
    "嚴重燙傷",
    "頭部外傷",
    "胸腹部外傷",
    "脊椎傷害",
    "曾短暫失去意識",
)
MOBILITY_OPTIONS: tuple[str, ...] = (
    "可自行行動",
    "需要協助才能移動",
    "無法移動",
)
LOCATION_OPTIONS: tuple[str, ...] = (
    "家中",
    "避難所 / 收容處",
    "親友住處",
    "戶外或車上",
    "其他",
)
HOUSING_OPTIONS: tuple[str, ...] = (
    "沒有損壞",
    "輕微損壞，仍可居住",
    "嚴重損壞，暫時無法居住",
    "不清楚",
)
NEED_OPTIONS: tuple[str, ...] = (
    "飲用水",
    "食物",
    "藥品",
    "醫療協助",
    "電力 / 充電",
    "保暖衣物",
    "臨時住所",
    "交通接送",
    "心理支持",
)
VULNERABLE_OPTIONS: tuple[str, ...] = (
    "長者",
    "幼童",
    "孕婦",
    "身心障礙者",
    "慢性病患",
    "寵物",
)
SELF_VULNERABLE_OPTIONS: tuple[str, ...] = (
    "長者",
    "孕婦",
    "身心障礙者",
    "慢性病患",
)
BLOOD_TYPES: tuple[str, ...] = (
    "A 型",
    "B 型",
    "O 型",
    "AB 型",
    "不清楚",
)


class EnvelopeError(ValueError):
    """Admin Envelope 違反 docs/ADMIN_ENVELOPE_V1.md 的格式、參數或解密驗證失敗。"""


@dataclass(frozen=True)
class SurveyFields:
    """狀況調查欄位（Detail Tier + Sensitive Tier 的調查部分）。"""
    injuries: tuple[str, ...] = ()
    mobility: str | None = None
    location: str | None = None
    companions: int = 0
    housing: str | None = None
    needs: tuple[str, ...] = ()
    vulnerable: tuple[str, ...] = ()
    self_vulnerable: tuple[str, ...] = ()
    notes: str = ""


@dataclass(frozen=True)
class PlaintextFields:
    """寫進 Admin Envelope 320 bytes 明文的欄位（docs/ADMIN_ENVELOPE_V1.md 第 5 節）。"""
    uid: str | None = None
    name: str = ""
    area: str = ""
    phone: str = ""
    blood_type: str | None = None
    medical_info: str = ""
    emergency_contact_name: str = ""
    emergency_contact_phone: str = ""
    emergency_contact_relation: str = ""
    survey: SurveyFields | None = None


@dataclass(frozen=True)
class DecodedPlaintext:
    """解開 320 bytes 明文後的結果。"""
    format_version: int
    presence: int
    has_account: bool
    has_survey: bool
    truncated: bool
    fields: PlaintextFields


def truncate_utf8(text: str, max_bytes: int) -> tuple[bytes, bool]:
    """在 UTF-8 字元邊界截斷至不超過 max_bytes。回傳 (utf8_bytes, was_truncated)。"""
    raw = text.encode("utf-8")
    if len(raw) <= max_bytes:
        return raw, False
    end = max_bytes
    while end > 0 and (raw[end] & 0xC0) == 0x80:
        end -= 1
    return raw[:end], True


def _encode_option_code(value: str | None, options: Sequence[str]) -> int:
    if not value:
        return 0
    try:
        return options.index(value) + 1
    except ValueError:
        return 0


def _encode_bitmap(values: Sequence[str], options: Sequence[str], bit_offset: int = 0) -> int:
    mask = 0
    for item in values:
        try:
            idx = options.index(item)
        except ValueError:
            continue
        mask |= 1 << (bit_offset + idx)
    return mask


def encode_plaintext(fields: PlaintextFields) -> bytes:
    """將 Reporter 的欄位編成固定 320 bytes 明文（docs/ADMIN_ENVELOPE_V1.md 第 5 節）。"""
    uid_raw = (fields.uid or "").encode("utf-8")
    if not uid_raw or len(uid_raw) > MAX_UID_BYTES:
        # 規格第 5 節：uid 為空或超過 36 bytes 時留空、bit0 為 0（不是截斷，不設 bit2）。
        uid_bytes = b""
        has_account = False
    else:
        uid_bytes = uid_raw
        has_account = True

    has_survey = fields.survey is not None
    survey = fields.survey or SurveyFields()

    truncated = False

    def fit(text: str, limit: int) -> bytes:
        nonlocal truncated
        encoded, cut = truncate_utf8(text, limit)
        if cut:
            truncated = True
        return encoded

    name_bytes = fit(fields.name, MAX_NAME_BYTES)
    area_bytes = fit(fields.area, MAX_AREA_BYTES)
    phone_bytes = fit(fields.phone, MAX_PHONE_BYTES)
    medical_bytes = fit(fields.medical_info, MAX_MEDICAL_INFO_BYTES)
    ec_name_bytes = fit(fields.emergency_contact_name, MAX_EMERGENCY_CONTACT_NAME_BYTES)
    ec_phone_bytes = fit(fields.emergency_contact_phone, MAX_EMERGENCY_CONTACT_PHONE_BYTES)
    ec_rel_bytes = fit(fields.emergency_contact_relation, MAX_EMERGENCY_CONTACT_RELATION_BYTES)
    notes_bytes = fit(survey.notes, MAX_NOTES_BYTES) if has_survey else b""

    presence = 0
    if has_account:
        presence |= PRESENCE_HAS_ACCOUNT
    if has_survey:
        presence |= PRESENCE_HAS_SURVEY
    if truncated:
        presence |= PRESENCE_TRUNCATED

    if has_survey:
        injuries_mask = (
            _encode_bitmap(survey.injuries, MINOR_INJURY_OPTIONS, bit_offset=0)
            | _encode_bitmap(survey.injuries, SEVERE_INJURY_OPTIONS, bit_offset=8)
        )
        mobility_code = _encode_option_code(survey.mobility, MOBILITY_OPTIONS)
        location_code = _encode_option_code(survey.location, LOCATION_OPTIONS)
        companions = max(0, min(255, survey.companions))
        housing_code = _encode_option_code(survey.housing, HOUSING_OPTIONS)
        needs_mask = _encode_bitmap(survey.needs, NEED_OPTIONS)
        vulnerable_mask = _encode_bitmap(survey.vulnerable, VULNERABLE_OPTIONS)
        self_vulnerable_mask = _encode_bitmap(survey.self_vulnerable, SELF_VULNERABLE_OPTIONS)
    else:
        injuries_mask = 0
        mobility_code = 0
        location_code = 0
        companions = 0
        housing_code = 0
        needs_mask = 0
        vulnerable_mask = 0
        self_vulnerable_mask = 0

    blood_type_code = _encode_option_code(fields.blood_type, BLOOD_TYPES)

    out = bytearray()
    out.append(FORMAT_VERSION)
    out.append(presence)
    for b in (uid_bytes, name_bytes, area_bytes):
        out.append(len(b))
        out.extend(b)
    out.extend(struct.pack(">HBBBBHBB",
                           injuries_mask,
                           mobility_code,
                           location_code,
                           companions,
                           housing_code,
                           needs_mask,
                           vulnerable_mask,
                           self_vulnerable_mask))
    out.append(len(phone_bytes))
    out.extend(phone_bytes)
    out.append(blood_type_code)
    for b in (medical_bytes, ec_name_bytes, ec_phone_bytes, ec_rel_bytes, notes_bytes):
        out.append(len(b))
        out.extend(b)

    assert len(out) <= PLAINTEXT_SIZE
    out.extend(bytes(PLAINTEXT_SIZE - len(out)))
    return bytes(out)


def _read_text(buf: bytes, offset: int, max_bytes: int, name: str) -> tuple[str, int]:
    if offset >= len(buf):
        raise EnvelopeError(f"明文提前結束，讀不到 {name}")
    length = buf[offset]
    offset += 1
    if length > max_bytes:
        raise EnvelopeError(f"{name} 長度 {length} 超過上限 {max_bytes}")
    end = offset + length
    if end > len(buf):
        raise EnvelopeError(f"{name} 內容超出 320 bytes 明文範圍")
    try:
        text = buf[offset:end].decode("utf-8")
    except UnicodeDecodeError as e:
        raise EnvelopeError(f"{name} 不是合法的 UTF-8：{e}") from None
    return text, end


def _decode_option_code(code: int, options: Sequence[str], name: str) -> str | None:
    if code == 0:
        return None
    if 1 <= code <= len(options):
        return options[code - 1]
    raise EnvelopeError(f"{name} 代碼 {code} 超出合法範圍 0..{len(options)}")


def _decode_bitmap(mask: int, options: Sequence[str], name: str, bit_offset: int = 0) -> tuple[str, ...]:
    return tuple(opt for i, opt in enumerate(options) if mask & (1 << (bit_offset + i)))


def decode_plaintext(plaintext: bytes) -> DecodedPlaintext:
    """從固定 320 bytes 明文解回欄位；格式或版本不認得時丟 EnvelopeError。"""
    if len(plaintext) != PLAINTEXT_SIZE:
        raise EnvelopeError(f"明文必須是 {PLAINTEXT_SIZE} bytes，收到 {len(plaintext)} bytes")

    format_version = plaintext[0]
    if format_version != FORMAT_VERSION:
        raise EnvelopeError(f"不認得的明文版本 {format_version}（只支援 {FORMAT_VERSION}）")

    presence = plaintext[1]
    if presence & ~PRESENCE_KNOWN_MASK:
        raise EnvelopeError(f"presence 包含未定義位元：0x{presence:02x}")
    has_account = bool(presence & PRESENCE_HAS_ACCOUNT)
    has_survey = bool(presence & PRESENCE_HAS_SURVEY)
    truncated = bool(presence & PRESENCE_TRUNCATED)

    offset = 2
    uid_str, offset = _read_text(plaintext, offset, MAX_UID_BYTES, "uid")
    if has_account and not uid_str:
        raise EnvelopeError("presence 標示有帳號，但 uid 為空")
    if not has_account and uid_str:
        raise EnvelopeError("presence 標示無帳號，但 uid 非空")

    name, offset = _read_text(plaintext, offset, MAX_NAME_BYTES, "name")
    area, offset = _read_text(plaintext, offset, MAX_AREA_BYTES, "area")

    if offset + 10 > PLAINTEXT_SIZE:
        raise EnvelopeError("明文提前結束，讀不到狀況調查代碼欄位")
    (injuries_mask, mobility_code, location_code, companions,
     housing_code, needs_mask, vulnerable_mask, self_vulnerable_mask) = struct.unpack_from(">HBBBBHBB", plaintext, offset)
    offset += 10

    if injuries_mask & 0x8000:
        raise EnvelopeError(f"injuries 的保留位元 bit15 不為 0：0x{injuries_mask:04x}")
    if needs_mask & ~((1 << len(NEED_OPTIONS)) - 1):
        raise EnvelopeError(f"needs 包含未定義位元：0x{needs_mask:04x}")
    if vulnerable_mask & ~((1 << len(VULNERABLE_OPTIONS)) - 1):
        raise EnvelopeError(f"vulnerable 包含未定義位元：0x{vulnerable_mask:02x}")
    if self_vulnerable_mask & ~((1 << len(SELF_VULNERABLE_OPTIONS)) - 1):
        raise EnvelopeError(f"selfVulnerable 包含未定義位元：0x{self_vulnerable_mask:02x}")

    injuries = (
        _decode_bitmap(injuries_mask, MINOR_INJURY_OPTIONS, "injuries", bit_offset=0)
        + _decode_bitmap(injuries_mask, SEVERE_INJURY_OPTIONS, "injuries", bit_offset=8)
    )
    mobility = _decode_option_code(mobility_code, MOBILITY_OPTIONS, "mobility")
    location = _decode_option_code(location_code, LOCATION_OPTIONS, "location")
    housing = _decode_option_code(housing_code, HOUSING_OPTIONS, "housing")
    needs = _decode_bitmap(needs_mask, NEED_OPTIONS, "needs")
    vulnerable = _decode_bitmap(vulnerable_mask, VULNERABLE_OPTIONS, "vulnerable")
    self_vulnerable = _decode_bitmap(self_vulnerable_mask, SELF_VULNERABLE_OPTIONS, "selfVulnerable")

    phone, offset = _read_text(plaintext, offset, MAX_PHONE_BYTES, "phone")
    if offset >= PLAINTEXT_SIZE:
        raise EnvelopeError("明文提前結束，讀不到 bloodType")
    blood_type = _decode_option_code(plaintext[offset], BLOOD_TYPES, "bloodType")
    offset += 1

    medical_info, offset = _read_text(plaintext, offset, MAX_MEDICAL_INFO_BYTES, "medicalInfo")
    ec_name, offset = _read_text(plaintext, offset, MAX_EMERGENCY_CONTACT_NAME_BYTES, "emergencyContactName")
    ec_phone, offset = _read_text(plaintext, offset, MAX_EMERGENCY_CONTACT_PHONE_BYTES, "emergencyContactPhone")
    ec_rel, offset = _read_text(plaintext, offset, MAX_EMERGENCY_CONTACT_RELATION_BYTES, "emergencyContactRelation")
    notes, offset = _read_text(plaintext, offset, MAX_NOTES_BYTES, "notes")

    survey = SurveyFields(
        injuries=injuries,
        mobility=mobility,
        location=location,
        companions=companions,
        housing=housing,
        needs=needs,
        vulnerable=vulnerable,
        self_vulnerable=self_vulnerable,
        notes=notes,
    ) if has_survey else None

    return DecodedPlaintext(
        format_version=format_version,
        presence=presence,
        has_account=has_account,
        has_survey=has_survey,
        truncated=truncated,
        fields=PlaintextFields(
            uid=uid_str if has_account else None,
            name=name,
            area=area,
            phone=phone,
            blood_type=blood_type,
            medical_info=medical_info,
            emergency_contact_name=ec_name,
            emergency_contact_phone=ec_phone,
            emergency_contact_relation=ec_rel,
            survey=survey,
        ),
    )


def raw_public(key: X25519PrivateKey) -> bytes:
    return key.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)


def raw_private(key: X25519PrivateKey) -> bytes:
    return key.private_bytes(serialization.Encoding.Raw, serialization.PrivateFormat.Raw, serialization.NoEncryption())


def hkdf_sha256(ikm: bytes, salt: bytes, info: bytes, length: int) -> bytes:
    return HKDF(algorithm=hashes.SHA256(), length=length, salt=salt, info=info).derive(ikm)


def derive_key_and_nonce(
    shared: bytes,
    *,
    reporter_handle: bytes,
    key_id: int,
    ephemeral_public: bytes,
    admin_public: bytes,
) -> tuple[bytes, bytes, bytes]:
    """HKDF-SHA256 導出 AES-256-GCM 的 key (32B)、nonce (12B) 與 aad（docs/ADMIN_ENVELOPE_V1.md 第 4 節）。"""
    key_id_byte = bytes([key_id])
    info = CONTEXT + key_id_byte + ephemeral_public + admin_public
    okm = hkdf_sha256(ikm=shared, salt=reporter_handle, info=info, length=OKM_SIZE)
    aad = CONTEXT + key_id_byte + reporter_handle
    return okm[:AES_KEY_SIZE], okm[AES_KEY_SIZE:], aad


def _check_crypto_inputs(*, key_id: int, reporter_handle: bytes, admin_public: bytes | None = None):
    if not 0x01 <= key_id <= 0xFF:
        raise EnvelopeError(f"keyId 0x{key_id:02x} 無效：0x00 保留不用，必須在 0x01..0xFF")
    if len(reporter_handle) != HANDLE_SIZE:
        raise EnvelopeError(f"reporterHandle 必須是 {HANDLE_SIZE} bytes，收到 {len(reporter_handle)} bytes")
    if admin_public is not None and len(admin_public) != PUBLIC_KEY_SIZE:
        raise EnvelopeError(f"管理端公鑰必須是 {PUBLIC_KEY_SIZE} bytes，收到 {len(admin_public)} bytes")


def seal(
    plaintext: bytes,
    *,
    reporter_handle: bytes,
    key_id: int,
    admin_public: bytes,
    ephemeral_private: X25519PrivateKey | None = None,
) -> tuple[bytes, dict[str, bytes]]:
    """將 320 bytes 明文加密成 369 bytes 的 Admin Envelope。

    回傳 (envelope, trace)，其中 trace 包含 ephemeral_public、shared、key、nonce、aad，
    方便測試向量與管理後台比對中間值。
    """
    if len(plaintext) != PLAINTEXT_SIZE:
        raise EnvelopeError(f"明文必須是 {PLAINTEXT_SIZE} bytes，收到 {len(plaintext)} bytes")
    _check_crypto_inputs(key_id=key_id, reporter_handle=reporter_handle, admin_public=admin_public)

    eph = ephemeral_private if ephemeral_private is not None else X25519PrivateKey.generate()
    eph_pub = raw_public(eph)
    try:
        shared = eph.exchange(X25519PublicKey.from_public_bytes(admin_public))
    except ValueError:
        raise EnvelopeError("X25519 共享金鑰無效（全為 0 / small-order point），中止加密") from None
    if shared == bytes(PUBLIC_KEY_SIZE):
        raise EnvelopeError("X25519 共享金鑰全為 0，中止加密")

    key, nonce, aad = derive_key_and_nonce(
        shared,
        reporter_handle=reporter_handle,
        key_id=key_id,
        ephemeral_public=eph_pub,
        admin_public=admin_public,
    )
    ciphertext_and_tag = AESGCM(key).encrypt(nonce, plaintext, aad)
    envelope = bytes([key_id]) + eph_pub + ciphertext_and_tag
    assert len(envelope) == ENVELOPE_SIZE
    trace = {
        "ephemeral_public": eph_pub,
        "shared": shared,
        "key": key,
        "nonce": nonce,
        "aad": aad,
    }
    return envelope, trace


def filler(random_bytes=secrets.token_bytes) -> bytes:
    """無金鑰（開發版／實驗發送器）時的 Admin Envelope：0x00 後接 368 bytes 亂數，共 369 bytes。"""
    body = random_bytes(ENVELOPE_SIZE - 1)
    if len(body) != ENVELOPE_SIZE - 1:
        raise EnvelopeError(f"亂數長度必須是 {ENVELOPE_SIZE - 1} bytes，收到 {len(body)} bytes")
    return bytes([KEY_ID_NONE]) + body


def open_envelope(
    envelope: bytes,
    *,
    reporter_handle: bytes,
    private_keys: Mapping[int, X25519PrivateKey],
) -> tuple[int, bytes, DecodedPlaintext]:
    """管理後台解密與明文解析流程（docs/ADMIN_ENVELOPE_V1.md 第 4、5、10 節）。

    回傳 (key_id, plaintext_bytes, decoded_plaintext)；任何驗證失敗都丟 EnvelopeError。
    """
    if len(envelope) != ENVELOPE_SIZE:
        raise EnvelopeError(f"Admin Envelope 必須是 {ENVELOPE_SIZE} bytes，收到 {len(envelope)} bytes")
    if len(reporter_handle) != HANDLE_SIZE:
        raise EnvelopeError(f"reporterHandle 必須是 {HANDLE_SIZE} bytes，收到 {len(reporter_handle)} bytes")

    key_id = envelope[0]
    if key_id == KEY_ID_NONE:
        raise EnvelopeError("keyId 為 0x00（無金鑰／實驗填充），不解密")
    admin_priv = private_keys.get(key_id)
    if admin_priv is None:
        raise EnvelopeError(f"找不到 keyId 0x{key_id:02x} 對應的私鑰")

    eph_pub = envelope[1:1 + PUBLIC_KEY_SIZE]
    ciphertext_and_tag = envelope[1 + PUBLIC_KEY_SIZE:]
    admin_pub = raw_public(admin_priv)

    try:
        shared = admin_priv.exchange(X25519PublicKey.from_public_bytes(eph_pub))
    except ValueError:
        raise EnvelopeError("X25519 共享金鑰無效（全為 0 / small-order point）") from None
    if shared == bytes(PUBLIC_KEY_SIZE):
        raise EnvelopeError("X25519 共享金鑰全為 0")

    key, nonce, aad = derive_key_and_nonce(
        shared,
        reporter_handle=reporter_handle,
        key_id=key_id,
        ephemeral_public=eph_pub,
        admin_public=admin_pub,
    )
    try:
        plaintext = AESGCM(key).decrypt(nonce, ciphertext_and_tag, aad)
    except InvalidTag:
        raise EnvelopeError("AES-256-GCM 驗證失敗（密文、tag、keyId 或 reporterHandle 不符）") from None

    decoded = decode_plaintext(plaintext)
    return key_id, plaintext, decoded
