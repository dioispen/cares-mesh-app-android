#!/usr/bin/env python3
"""Admin Envelope 的管理端金鑰工具（docs/ADMIN_ENVELOPE_V1.md 第 4 節，操作手冊見同目錄 README.md）。

  keygen  產生管理端 X25519 金鑰對：私鑰寫進權限 0600 的檔案（64 個小寫十六進位字元），
          公鑰寫進 App 內建的 keyId → 公鑰對照表（admin_envelope_public_keys.json）並印出。

需要 `pip install cryptography`。其他只用標準函式庫。
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import TextIO

from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey

import envelope_format as ef

HERE = Path(__file__).resolve().parent
DEFAULT_KEY_DIR = Path.home() / ".config" / "cares-mesh" / "admin-envelope"
PUBLIC_KEYS_PATH = HERE / "admin_envelope_public_keys.json"

KEY_HEX = re.compile(r"^[0-9a-f]{64}$")


def default_key_path(key_id: int) -> Path:
    return DEFAULT_KEY_DIR / f"admin-x25519-{key_id:02x}.key"


@dataclass
class Deps:
    """命令列以外的輸入與輸出。測試換成假的，正式執行用預設值。"""
    stdout: TextIO = field(default_factory=lambda: sys.stdout)
    stderr: TextIO = field(default_factory=lambda: sys.stderr)
    public_keys_path: Path = PUBLIC_KEYS_PATH


class ToolError(Exception):
    """要告訴操作者、並以非 0 結束的錯誤。"""


def parse_key_id(value: str) -> int:
    try:
        key_id = int(value, 0)
    except ValueError:
        raise argparse.ArgumentTypeError(f"無效的 keyId：{value}") from None
    if not 0x01 <= key_id <= 0xFF:
        raise argparse.ArgumentTypeError(f"keyId 0x{key_id:02x} 無效：0x00 保留不用，必須在 0x01..0xFF")
    return key_id


def load_private_key(path: Path) -> X25519PrivateKey:
    try:
        text = Path(path).read_text(encoding="ascii").strip()
    except FileNotFoundError:
        raise ToolError(f"找不到私鑰檔 {path}") from None
    if not KEY_HEX.match(text):
        raise ToolError(f"{path} 不是私鑰檔：應該是一行 64 個小寫十六進位字元")
    return X25519PrivateKey.from_private_bytes(bytes.fromhex(text))


def write_new_private_key(path: Path, key: X25519PrivateKey):
    """只建立新檔，已經存在就丟 FileExistsError；不會覆寫任何既有的私鑰。

    途中新建的每一層目錄都是 0700（os.makedirs 只把 mode 套在最後一層）。
    """
    missing = [d for d in [path.parent, *path.parent.parents] if not d.exists()]
    for d in reversed(missing):
        os.mkdir(d, 0o700)
        os.chmod(d, 0o700)  # 不受 umask 影響
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        if hasattr(os, "fchmod"):
            os.fchmod(fd, 0o600)
        os.write(fd, (ef.raw_private(key).hex() + "\n").encode("ascii"))
    finally:
        os.close(fd)


def load_public_keys(path: Path) -> dict[int, bytes]:
    """讀取 App 內建的 keyId → X25519 公鑰對照表（admin_envelope_public_keys.json）。"""
    table = json.loads(Path(path).read_text(encoding="utf-8"))
    result: dict[int, bytes] = {}
    for key_id_str, public_hex in table.items():
        key_id = int(key_id_str, 16)
        if not 0x01 <= key_id <= 0xFF:
            raise ToolError(f"對照表包含無效的 keyId：{key_id_str}")
        if not isinstance(public_hex, str) or not KEY_HEX.match(public_hex):
            raise ToolError(f"keyId {key_id_str} 的公鑰必須是 64 個小寫十六進位字元")
        result[key_id] = bytes.fromhex(public_hex)
    return result


def save_public_keys(path: Path, keys: dict[int, bytes]):
    """寫入 keyId → 公鑰 JSON 對照表，依 keyId 遞增排列。"""
    ordered = {f"0x{key_id:02x}": pub.hex() for key_id, pub in sorted(keys.items())}
    Path(path).parent.mkdir(parents=True, exist_ok=True)
    Path(path).write_text(json.dumps(ordered, indent=2) + "\n", encoding="utf-8")


def cmd_keygen(args, deps: Deps) -> int:
    path = Path(args.out) if args.out else default_key_path(args.key_id)
    public_keys_path = Path(args.public_keys) if args.public_keys else deps.public_keys_path

    key = X25519PrivateKey.generate()
    try:
        write_new_private_key(path, key)
    except FileExistsError:
        raise ToolError(f"{path} 已經存在，不會覆寫。換 key 時請用新的 keyId（--key-id）") from None

    existing = load_public_keys(public_keys_path) if public_keys_path.exists() else {}
    existing[args.key_id] = ef.raw_public(key)
    save_public_keys(public_keys_path, existing)

    public_hex = ef.raw_public(key).hex()
    deps.stderr.write(
        f"私鑰已寫入 {path}（權限 0600），公鑰（keyId 0x{args.key_id:02x}）已寫入 {public_keys_path}：\n"
    )
    deps.stdout.write(public_hex + "\n")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Admin Envelope 管理端 X25519 金鑰工具")
    sub = parser.add_subparsers(dest="command", required=True)

    keygen = sub.add_parser("keygen", help="產生管理端 X25519 金鑰對，並更新公鑰對照表")
    keygen.add_argument("--key-id", type=parse_key_id, default=0x01, help="keyId（預設 0x01，0x00 保留不用）")
    keygen.add_argument("--out", help="私鑰檔輸出路徑（預設 ~/.config/cares-mesh/admin-envelope/admin-x25519-<keyId>.key）")
    keygen.add_argument("--public-keys", help="公鑰對照表 JSON 路徑（預設 tools/admin-envelope/admin_envelope_public_keys.json）")
    keygen.set_defaults(func=cmd_keygen)

    return parser


def main(argv: list[str] | None = None, deps: Deps | None = None) -> int:
    deps = deps or Deps()
    parser = build_parser()
    try:
        args = parser.parse_args(argv)
        return args.func(args, deps)
    except ToolError as e:
        deps.stderr.write(f"錯誤：{e}\n")
        return 1


if __name__ == "__main__":
    sys.exit(main())
