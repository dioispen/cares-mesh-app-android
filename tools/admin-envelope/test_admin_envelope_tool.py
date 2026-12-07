"""admin_envelope_tool 的 keygen 與公鑰對照表單元測試。"""

import io
import json
import os
import shutil
import stat
import tempfile
import unittest
from pathlib import Path

import admin_envelope_tool as tool
import envelope_format as ef
import gen_test_vectors


class KeygenTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(lambda: shutil.rmtree(self.tmp))
        self.stdout, self.stderr = io.StringIO(), io.StringIO()
        self.public_keys_path = self.tmp / "admin_envelope_public_keys.json"

    def run_tool(self, *argv) -> int:
        deps = tool.Deps(
            stdout=self.stdout,
            stderr=self.stderr,
            public_keys_path=self.public_keys_path,
        )
        return tool.main(list(argv), deps)

    def test_writes_private_key_hex_updates_public_keys_json_and_prints_only_public_key(self):
        key_path = self.tmp / "config" / "admin-envelope" / "admin-x25519-01.key"

        self.assertEqual(0, self.run_tool("keygen", "--out", str(key_path)))

        public_hex = self.stdout.getvalue()
        self.assertRegex(public_hex, r"^[0-9a-f]{64}\n$")

        private_text = key_path.read_text(encoding="ascii")
        self.assertRegex(private_text, r"^[0-9a-f]{64}\n$")

        key = tool.load_private_key(key_path)
        self.assertEqual(public_hex.strip(), ef.raw_public(key).hex())
        # 私鑰絕不出現在標準輸出或標準錯誤
        self.assertNotIn(private_text.strip(), self.stdout.getvalue() + self.stderr.getvalue())

        # 公鑰對照表已更新為 0x01 → 公鑰
        table = json.loads(self.public_keys_path.read_text(encoding="utf-8"))
        self.assertEqual({"0x01": public_hex.strip()}, table)

    @unittest.skipIf(os.name == "nt", "Windows 不支援 POSIX 0600/0700 檔案權限")
    def test_private_key_and_created_directories_are_owner_only(self):
        key_dir = self.tmp / "config" / "admin-envelope"
        key_path = key_dir / "admin-x25519-01.key"

        self.assertEqual(0, self.run_tool("keygen", "--out", str(key_path)))

        self.assertEqual(0o600, stat.S_IMODE(key_path.stat().st_mode))
        self.assertEqual(0o700, stat.S_IMODE(key_dir.stat().st_mode))
        self.assertEqual(0o700, stat.S_IMODE(key_dir.parent.stat().st_mode))

    def test_preserves_existing_other_key_ids_when_adding_new_key_id(self):
        key1 = self.tmp / "admin-x25519-01.key"
        key2 = self.tmp / "admin-x25519-02.key"

        self.assertEqual(0, self.run_tool("keygen", "--key-id", "0x01", "--out", str(key1)))
        pub1 = self.stdout.getvalue().strip()
        self.stdout = io.StringIO()

        self.assertEqual(0, self.run_tool("keygen", "--key-id", "0x02", "--out", str(key2)))
        pub2 = self.stdout.getvalue().strip()

        table = json.loads(self.public_keys_path.read_text(encoding="utf-8"))
        self.assertEqual({"0x01": pub1, "0x02": pub2}, table)

    def test_refuses_to_overwrite_existing_private_key_and_leaves_json_untouched(self):
        key_path = self.tmp / "admin-x25519-01.key"
        key_path.write_text("existing\n", encoding="ascii")
        self.public_keys_path.write_text('{"0x01": "' + "a" * 64 + '"}\n', encoding="utf-8")

        self.assertNotEqual(0, self.run_tool("keygen", "--out", str(key_path)))

        self.assertEqual("existing\n", key_path.read_text(encoding="ascii"))
        self.assertEqual("", self.stdout.getvalue())
        self.assertEqual({"0x01": "a" * 64}, json.loads(self.public_keys_path.read_text(encoding="utf-8")))

    def test_rejects_reserved_key_id_zero(self):
        key_path = self.tmp / "admin-x25519-00.key"
        with self.assertRaises(SystemExit) as ctx:
            self.run_tool("keygen", "--key-id", "0x00", "--out", str(key_path))
        self.assertNotEqual(0, ctx.exception.code)
        self.assertFalse(key_path.exists())


class PublishedPublicKeysTest(unittest.TestCase):
    """admin_envelope_public_keys.json 是 App 內建公鑰表的來源。"""

    def test_has_a_32_byte_key_for_key_id_0x01_and_forbids_key_id_0x00(self):
        keys = tool.load_public_keys(tool.PUBLIC_KEYS_PATH)
        self.assertEqual(32, len(keys[0x01]))
        self.assertNotIn(0x00, keys)

    def test_never_publishes_any_test_vector_key(self):
        # 測試向量的私鑰是公開的，絕不能登記在 App 內建公鑰表裡。
        published = tool.load_public_keys(tool.PUBLIC_KEYS_PATH)
        vector_keys = gen_test_vectors.build_vectors()["keys"]
        for entry in vector_keys.values():
            self.assertNotIn(bytes.fromhex(entry["publicHex"]), published.values())


if __name__ == "__main__":
    unittest.main()
