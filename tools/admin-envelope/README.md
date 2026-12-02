# Admin Envelope 管理端金鑰與測試向量工具

給 Administrator 操作者與開發者看的手冊：管理端 X25519 解密金鑰怎麼產生與保管、公鑰對照表放在哪裡，以及跨語言測試向量如何產生與驗證。格式與規則以 [docs/ADMIN_ENVELOPE_V1.md](../../docs/ADMIN_ENVELOPE_V1.md) 為準；名詞見 [GLOSSARY.md](../../GLOSSARY.md)。

## 管理端 X25519 金鑰

### 是什麼

- 一把 **X25519** 加密金鑰對，專門用來解密 Health Report 裡的 Admin Envelope，與 Admin Notice 的 Ed25519 簽章金鑰完全分開。
- App 內建 `keyId → 32 bytes 公鑰` 的對照表，來源是 [`admin_envelope_public_keys.json`](admin_envelope_public_keys.json)（對應 Kotlin 的 `AdminEnvelopeKeyTable.PRODUCTION`）。加密時 App 一律使用表上最大的 `keyId`。
- 私鑰檔是一行 64 個小寫十六進位字元（32 bytes X25519 私鑰），每次在管理後台選檔載入，只放在該分頁的記憶體裡，不得存進瀏覽器儲存空間或 Firestore。
- 目前 `admin_envelope_public_keys.json` 裡的 `0x01` 是開發階段用的測試公鑰。正式上線前由 Administrator 以 `keygen` 產生正式金鑰後替換（比照 Admin Notice 換 `0x01` 公鑰的做法）；**測試向量的私鑰是公開的，絕不能放進公鑰對照表**。

### 產生金鑰（`keygen`）

需要 Python 3.9 以上與 `cryptography`（`pip install cryptography`）。

```bash
python3 tools/admin-envelope/admin_envelope_tool.py keygen --key-id 0x01
```

工具會做兩件事：

1. 把私鑰寫進 `~/.config/cares-mesh/admin-envelope/admin-x25519-01.key`（目錄權限 0700、檔案權限 0600）。檔案已存在時會拒絕執行，絕不覆寫既有的私鑰。
2. 把對應的公鑰寫進 [`admin_envelope_public_keys.json`](admin_envelope_public_keys.json) 並印在標準輸出。私鑰不會印出。

完成後，把 `admin_envelope_public_keys.json` 的公鑰同步更新到 Kotlin 的 `AdminEnvelopeKeyTable.PRODUCTION`（`AdminEnvelopeKeyTableTest` 會檢查兩者完全一致）。

### 存放與換金鑰

- **不進版控**：`.gitignore` 已擋下 `admin-x25519-*.key`，絕不要把私鑰複製進 repo 或雲端同步資料夾。
- Windows 上 0600 權限不生效：把私鑰放在只有自己能登入的帳號底下並啟用磁碟加密。
- **換金鑰**：以新的 `--key-id`（例如 `0x02`）執行 `keygen`，發新版 App。舊私鑰要保留到用它加密的 `mesh_reports` 都清空為止。
- 私鑰一旦外洩，所有用它加密、仍在手機暫存或 `mesh_reports` 裡的 Admin Envelope 都解得開（沒有前向保密，ADR-0015）：立刻換新 keyId 並發新版 App。

## 跨語言測試向量

[`test_vectors.json`](test_vectors.json) 由 `gen_test_vectors.py` 產生，供 Kotlin（App）與管理後台（Dart）共用：

```bash
# 重新產生 test_vectors.json
python3 tools/admin-envelope/gen_test_vectors.py --write

# 執行所有 Python 單元測試（含金鑰產生、編解碼、向量自我測試）
python3 -m unittest discover -s tools/admin-envelope -v
```
