# Admin Envelope v1

> 狀態：已實作（#160–#166、#176），待管理後台依第 10 節實作回填與實機驗收（第 15 節）。原本的「Gateway 已代傳就不補送」（#167）已取消，改為本人連回網路照常上傳（第 7.3 節）。
> 決策紀錄：[ADR-0015](adr/0015-health-report-carries-admin-envelope.md)（Health Report 帶 Admin Envelope、管理後台回填、本人照常上傳並以文件 ID 覆蓋）。修改 [ADR-0005](adr/0005-detail-tier-for-all-sensitive-tier-for-helping-verified-rescuers.md)（Administrator 讀得到 Detail Tier 與 Sensitive Tier）。
> 前提：ADR-0004（SOS 是 Health Report 上的標記）、ADR-0006（驗簽 key 快取）、ADR-0007（狀況調查的分級）、ADR-0008（精確座標）、ADR-0009 與 [MESH_GATEWAY.md](MESH_GATEWAY.md)（Gateway、`mesh_reports`、`reporter_handles`）、ADR-0010（互助任務合併）、ADR-0011 與 [ADMIN_NOTICE_V1.md](ADMIN_NOTICE_V1.md)（管理後台的金鑰處理）、ADR-0012（成立中的回報重發）。
> 領域語彙見 [GLOSSARY.md](../GLOSSARY.md)；本文新增 **Admin Envelope**。

## 1. 目標與範圍

**目標**：整段期間都沒有網路的 Reporter，他的 Health Report 經 Gateway 上傳之後：

1. 管理後台知道他是哪個帳號；
2. 管理後台替他把 Detail Tier 與 Sensitive Tier 寫回 `health_reports`、`health_report_sensitive`，有網路的 Rescuer 與 Verified Rescuer 就照常讀到；
3. 他連回網路時照常上傳，和回填寫的是同一份文件，不會多出重複資料。

另外，Rescuer 接下只在 mesh 上看到的 Mutual-aid Task 時，進度也寫給 Administrator（[第 11 節](#11-救援進度)）。

**不在範圍內**：

- 伺服器端驗簽、Cloud Functions（不開 Blaze 方案）。驗證在管理後台做。
- 讓現場的 Rescuer 從 mesh 讀到 Detail Tier 或 Sensitive Tier（ADR-0003 的 A2，仍未實作）。
- 在 App 裡解開或顯示 Admin Envelope。
- 與 iOS bitchat 互通。
- 改動 Relay Decision、TTL 或 gossip sync。

## 2. 資料流

```
Reporter R（無網路，已登入過）
  │  送出表單或 SOS
  │  ├─ Kotlin：組明文 → 加密給 Administrator（內容沒變就沿用上一份密文）
  │  ├─ HEALTH_REPORT v4：Broadcast Tier ‖ Admin Envelope，簽章
  │  └─ Flutter：沒網路 → 寫入交給 Firestore 的離線佇列（第 7.3 節）
  ▼
mesh：flood、gossip sync、每 30 分鐘重發（payload 原封不動，ADR-0012）
  ▼
Gateway G（已登入、有網路）
  └─ set mesh_reports/{handle}（含 adminEnvelope）

Rescuer（只在 mesh 上看到 R）
  └─ 接下任務 ──► set mesh_reports/{handle}/task/current（第 11 節）

管理後台（Administrator）
  └─ 驗簽 → 解開 Admin Envelope → 核對 reporter_handles
       → transaction：health_reports/{uid}、health_report_sensitive/{uid}（只在後端較舊時）
       → set mesh_backfills/{handle}

Reporter R 連回網路
  └─ 離線佇列送出 health_reports/{uid}、health_report_sensitive/{uid}
       （文件 ID 是 uid：回填已寫過時以相同內容覆蓋；先於回填送到時，回填記為 backend_newer）
```

## 3. 線路格式

HEALTH_REPORT 的 payload 升到**版本 4**。版本 3 的欄位不變，尾端多一份固定長度的 Admin Envelope：

```
  [0]        version         1 byte   4；其他版本一律拒收
  [1..6]     reporterHandle  6 bytes
  [7]        status          1 byte
  [8]        flags           1 byte   bit0 = SOS，bit1 = 有位置
  [9..16]    lat, lng        2 × int32（只在 bit1 = 1 時出現）
  [..+4]     reportTime      4 bytes  Unix 秒
  [末 369]   adminEnvelope   369 bytes（第 4 節）
```

- 長度只有兩種：有位置 390 bytes，沒有位置 382 bytes。其他長度一律拒收。
- Admin Envelope 在簽章範圍內：轉送者改不了它，也搬不到別人的回報上。
- 解碼端（Kotlin `HealthReportPayload`、Dart `ble_packet_decoder`）照舊解出 Broadcast Tier，另外把 Admin Envelope 原樣帶出，**不解密**。
- 兩端的權威向量（`DisasterReportTest`、`health_report_payload_test.dart`）同步更新。版本 3 與版本 4 互相拒收，所有裝置一起更新（ADR-0015）。

**封包大小**（以 BinaryProtocol 現行編碼計算）：

| 部分 | bytes |
|---|---|
| 標頭（版本 1）＋ senderID | 14 + 8 |
| Severity（目前未帶，預留） | 1 |
| content tag ＋ payload（有位置） | 1 + 390 |
| 簽章 | 64 |
| **未補齊前合計** | **478**（標頭版本 2 時 480） |

- 補齊：478 + 16 ≤ 512，補到 512 bytes 的區塊，補 34 bytes（PKCS#7，≤ 255）。
- 切段：`FragmentManager` 以**未補齊**的長度與 512 比較，478 不切段。
- 壓縮：payload 超過門檻會試著壓縮，但 `CompressionUtil.compress` 只在變小時才用；密文壓不小，實際上不壓縮。即使偶爾變小，加上 2 bytes 的原始長度欄位也不會超過上面的合計。
- 往後任何讓 payload 變長的改動，都要重算這張表，確保未補齊前不超過 496 bytes。

## 4. Admin Envelope 與加密

```
  [0]        keyId               1 byte
  [1..32]    ephemeralPublicKey  32 bytes（X25519）
  [33..352]  ciphertext          320 bytes（明文固定 320 bytes，第 5 節）
  [353..368] GCM tag             16 bytes
```

**金鑰**

- Administrator 另有一組 **X25519** 加密金鑰，與 Admin Notice 的 Ed25519 簽章金鑰分開。
- App 內建 `keyId → 32 bytes 公鑰` 的對照表，來源是 `tools/admin-envelope/admin_envelope_public_keys.json`，比照 Admin Notice 的 `admin_public_keys.json`。加密時用表上最大的 keyId。
- `keyId` 0x00 保留給「沒有金鑰」：對照表是空的（開發版）或在實驗發送器，Admin Envelope 是 0x00 後接 368 bytes 亂數，長度照舊。管理後台遇到 0x00 不解密。
- 私鑰的保管比照 Admin Notice 的簽章私鑰（ADMIN_NOTICE_V1.md「金鑰」）：一個由操作者自己保管的檔案（32 bytes 的 X25519 私鑰，64 個小寫十六進位字元），每次在管理後台選檔載入，只放在該分頁的記憶體裡。
- 換金鑰：發一版加了新 keyId 的 App。舊的私鑰保留到用它加密的 `mesh_reports` 都清空為止。私鑰外洩時，所有用它加密、仍在任何地方的 Admin Envelope 都解得開（ADR-0015）。

**加密**（Kotlin，用 `EncryptionService` 已有的 BouncyCastle）

```text
A          = 對照表中 keyId 對應的公鑰
e          = 每次加密新產生的 X25519 金鑰
shared     = X25519(e.private, A)                       # 全為 0 時中止
okm        = HKDF-SHA256(ikm  = shared,
                         salt = reporterHandle（6 bytes）,
                         info = "CARES-ADMIN-ENVELOPE-v1" || keyId || e.public || A,
                         length = 44)
key        = okm[0:32]
nonce      = okm[32:44]
aad        = "CARES-ADMIN-ENVELOPE-v1" || keyId || reporterHandle
ciphertext ‖ tag = AES-256-GCM(key, nonce, plaintext（320 bytes）, aad)
```

- `e` 每次都是新的，`key` 與 `nonce` 因此不會重複，nonce 不必另外帶。
- `reporterHandle` 同時在 `salt` 與 `aad` 裡：同一份密文放到別的 Handle 底下就解不開。
- **只在內容變更時重新加密。** Kotlin 記住上一份明文、keyId、Handle 與對應的 Admin Envelope；三者都沒變就沿用同一份密文。重發（ADR-0012）本來就原封不動送出保存的 payload，Admin Envelope 也跟著不變。

**解密**（管理後台，純 Dart，例如 `package:cryptography`）：以私鑰與 `ephemeralPublicKey` 算出 `shared`，照上式算出 `key`、`nonce`、`aad` 後解密。GCM 驗證失敗即視為無效。

測試向量由 `tools/admin-envelope/` 的 Python 工具產生，Kotlin 與管理後台共用，比照 `tools/admin-notice/gen_test_vectors.py`。

## 5. 明文格式

固定 320 bytes。文字欄位是「1 byte 長度 ＋ UTF-8 內容」；選項以代碼表示；用不到的尾端補 0。

| 欄位 | bytes | 內容 |
|---|---|---|
| `formatVersion` | 1 | 1 |
| `presence` | 1 | bit0：有帳號（`uid` 不為空）；bit1：有狀況調查；bit2：有欄位因超過上限被截斷；其餘為 0 |
| `uid` | 1 + ≤ 36 | Firebase uid（ASCII）；未登入時為空 |
| `name` | 1 + ≤ 18 | 姓名 |
| `area` | 1 + ≤ 30 | 居住區域 |
| `injuries` | 2 | 傷勢位元圖，見下 |
| `mobility` | 1 | 0 = 未填；1 起依 `mobilityOptions` 的順序 |
| `location` | 1 | 0 = 未填；1 起依 `locationOptions` |
| `companions` | 1 | 同住或同行人數，超過 255 記為 255 |
| `housing` | 1 | 0 = 未填；1 起依 `housingOptions` |
| `needs` | 2 | 位元圖，bit *i* = `needOptions[i]` |
| `vulnerable` | 1 | 位元圖，bit *i* = `vulnerableOptions[i]` |
| `selfVulnerable` | 1 | 位元圖，bit *i* = `selfVulnerableOptions[i]` |
| `phone` | 1 + ≤ 16 | 電話（ASCII） |
| `bloodType` | 1 | 0 = 未填；1 起依 `ProfileValidation.bloodTypes`（A 型、B 型、O 型、AB 型、不清楚） |
| `medicalInfo` | 1 + ≤ 60 | 病史 |
| `emergencyContactName` | 1 + ≤ 18 | 緊急聯絡人姓名 |
| `emergencyContactPhone` | 1 + ≤ 16 | 緊急聯絡人電話（ASCII） |
| `emergencyContactRelation` | 1 + ≤ 12 | 與緊急聯絡人的關係 |
| `notes` | 1 + ≤ 75 | 狀況調查的補充說明 |
| **最大合計** | **303** | 其餘 17 bytes 補 0，保留 |

- `injuries`：bit 0–7 依序是 `HealthSurvey.minorInjuryOptions`，bit 8–14 依序是 `severeInjuryOptions`，bit 15 保留。
- **選項清單的順序從此是線路格式的一部分。** 新選項只能加在清單尾端，不能刪除或調換；要調整就升 `formatVersion`。Kotlin 與 Dart 各有一份代碼表，由測試向量鎖住。
- 內容就是**這份回報送出後，後端應該持有的 Detail Tier 與 Sensitive Tier**：表單送出時用表單內容；舉起或撤回 SOS 時沿用上一次的狀況調查（SOS 本身不帶調查）；姓名、電話、血型、病史、緊急聯絡人取自本機的個人檔案。
- 未登入時 `uid` 為空，其他欄位照本機有的填，沒有就留空；Admin Envelope 照樣帶，長度不變。
- uid 超過 36 bytes（Firebase 的 email 帳號是 28）時 `uid` 留空、bit0 為 0，這份回報無法回填。

## 6. 長度上限

上限以 UTF-8 bytes 計，中文每字 3 bytes：

| 欄位 | 上限 | 約等於 |
|---|---|---|
| 姓名 | 18 | 6 個中文字 |
| 居住區域 | 30 | 10 個中文字 |
| 電話、緊急聯絡人電話 | 16 | 16 碼 |
| 病史 | 60 | 20 個中文字 |
| 緊急聯絡人姓名 | 18 | 6 個中文字 |
| 與緊急聯絡人的關係 | 12 | 4 個中文字 |
| 補充說明 | 75 | 25 個中文字 |

- **App 輸入**：註冊、個人檔案與狀況調查表依上限檢查，畫面上顯示剩餘字數（`profile_validation.dart`、`health_survey_form.dart`；補充說明原本是 300 字）。
- **後端規則**：`health_reports` 與 `health_report_sensitive` 以 `toUtf8().size()` 檢查同樣的上限（第 9 節），mesh 與後端的內容才會一致。
- **既有的長資料**：個人檔案裡已經超過上限的值，送出時在 UTF-8 字元邊界截斷，mesh 與後端都用截斷後的值，`presence` bit2 設為 1。不擋下送出，尤其不擋 SOS。使用者下次編輯個人檔案時才要求縮短。

## 7. Reporter 端

### 7.1 組 Admin Envelope

- Flutter 呼叫 `sendHealthReport` 時，多傳一份明文欄位（第 5 節的內容，選項以字串傳遞）。
- Kotlin 轉成代碼、編成 320 bytes 明文、加密（第 4 節），接在 Broadcast Tier 後面，交給 `HealthReportBroadcast`。
- `OwnHealthReportKeeper` 保存的是含 Admin Envelope 的整份 payload，重發照舊原封不動送出。
- 實驗發送器（`ExperimentHandles`）送 keyId 0 的 Admin Envelope，封包大小與真實回報相同。

### 7.2 有網路時

與現在相同：寫 `health_reports/{uid}` 與 `health_report_sensitive/{uid}`。寫入內容套用第 6 節的上限與截斷。

### 7.3 沒網路時

與現在相同：寫入交給 Firestore 的離線佇列，連回網路時由 SDK 送出。不檢查 Gateway 是否已代傳，Gateway 也不留收據（理由見 ADR-0015）。

- 兩份文件都以 uid 為文件 ID，本人上傳與管理後台回填寫的是同一份文件，不會多出重複資料：
  - 本人的寫入先送到：回填時後端的 `reportTime` 已經相同或較新，記為 `backend_newer`，不寫（第 10 節）。
  - 回填先發生：本人的寫入之後送到，以相同的內容覆蓋。
- 本人的寫入在送出當下就依 `reportResetsTask` 決定要不要把任務重置為 `waiting`，之後才在佇列裡等網路。後端已經是同一份或更新的回報時（回填先發生），這筆要改任務進度的寫入會被規則整筆擋下（第 9.4 節），回填之後 Rescuer 在後端那筆接下或完成的進度不會被蓋回 `waiting`。App 遇到這種拒絕時讀一次後端，已有同一份或更新的回報就當作已送達，不提示上傳失敗（`HealthReportPublisher`）。
- 本人的寫入先到時，回填記為 `backend_newer`，Rescuer 在 mesh 上的進度不會帶入，見第 13 節。

## 8. Gateway 端

- `GatewayReport` 多帶 Admin Envelope（來自解碼後的 payload）。
- 上傳照舊是一次 `set mesh_reports/{handle}`，`schemaVersion` 改為 3，多一個 `adminEnvelope` 欄位。`PERMISSION_DENIED` 照舊視同已有人寫過（MESH_GATEWAY.md 7.5）。
- 其他行為（上傳條件、暫存、去重）不變。Gateway 不解讀 Admin Envelope。

## 9. Firestore 資料模型與規則

### 9.1 `mesh_reports/{reporterHandle}`

`schemaVersion` 改為 **3**，多一個欄位：

| 欄位 | 型別 | 說明 |
|---|---|---|
| `adminEnvelope` | bytes | payload 尾端的 369 bytes，原樣 |

規則：鍵恰好 13 個；`schemaVersion == 3`；`adminEnvelope` 是 bytes 且長度等於 369。其餘條件不變（MESH_GATEWAY.md 第 6 節）。`rawPacket` 補齊後是 512 bytes，現有的 1 KB 上限不變。文件約 1.1 KB。

### 9.2 `mesh_reports/{reporterHandle}/task/current`（新增）

見[第 11 節](#11-救援進度)。

### 9.3 `mesh_backfills/{reporterHandle}`（新增）

管理後台處理過哪些 `mesh_reports`，以及結果。只有 Administrator 能讀寫，而且要在回填閘門內（第 9.4 節）；這是稽核紀錄，客戶端沒有人能刪，Administrator 也不行。

| 欄位 | 型別 | 說明 |
|---|---|---|
| `reportTime` | timestamp | 處理的是哪一份回報 |
| `outcome` | string | `backfilled`／`backend_newer`／`no_key`／`no_account`／`unregistered`／`bad_signature`／`bad_envelope` |
| `uid` | string 或 null | 解出的 uid |
| `processedAt` | timestamp | 伺服器時間 |
| `processedBy` | string | 處理的 Administrator uid |

### 9.4 `health_reports` 與 `health_report_sensitive`

- **長度上限**：本人寫入與 Administrator 寫入都檢查第 6 節的上限（`name`、`area`；`phone`、`medicalInfo`、`emergencyContactName`、`emergencyContactPhone`、`emergencyContactRelation`、`surveySensitive.notes`）。
- **本人寫入不能蓋掉同一份回報的任務進度**：本人的 `update` 改到 `taskStatus`、`helperId`、`acceptedAt`、`doneAt` 任何一個時，寫入的 `reportTime` 要比後端那份新（ISO-8601 字串的前 19 個字元，比到秒；App 寫的帶毫秒，回填寫的到秒）。同一份或較舊的回報（離線時排進佇列、晚到的寫入）整筆擋下，`health_report_sensitive` 同一個 batch 一起不寫。不改任務欄位的寫入不受限。
- **Administrator 寫入**（回填）：
  - `health_reports/{docId}`：`allow create, update: if isAdmin() && envelopeTriplet(docId, …) && request.resource.data.reporterId == docId && 欄位與 survey 的檢查同本人寫入`。
  - `health_report_sensitive/{uid}`：同上，`reporterId == uid`，欄位與 surveySensitive 的檢查同本人寫入。
  - `health_reports` 的任務欄位另有 `envelopeTaskSync`：已回填的那份回報，可把 `taskStatus`／`helperId`／`acceptedAt`／`doneAt` 改成等於 `task/current`。
  - 不開放 Administrator 讀 `health_report_sensitive`：回填用不到，Administrator 要看的內容已在 Admin Envelope 裡。
- **回填閘門**（管理端加上、已部署的規則）：上面的寫入與 `mesh_backfills` 都要在 `admin_deployment_policies/production-envelope` 開出的範圍內，這份文件由專案管理者在 console 建立，客戶端不能寫：
  - 一位 Administrator（`adminUid`）、一位 Reporter（`reporterUid`，不能是 Administrator 自己）與他的 Handle（`reporterHandle`），`keyId` 1；`issuedAt` 到 `expiresAt` 最長 60 分鐘；`mesh_reports/{handle}` 的 `reportTime` 不早於 `minimumReportTime`。
  - `health_reports`、`health_report_sensitive`、`mesh_backfills`（`outcome` 為 `backfilled`）三份同一個 batch 寫入：`id` 是新的 UUID v4、`mesh_backfills.reportTime` 等於 `mesh_reports` 的、`processedAt` 是伺服器時間；同一份回報不能回填兩次。
  - 沒有回填的處理結果（`backend_newer` 等）只寫 `mesh_backfills`，`uid` 是 null 或閘門的 Reporter。
- 規則檔開頭「Administrator 讀不到 Sensitive Tier」的說明要改寫：規則仍不給 Administrator 讀這份文件，但他經由 Admin Envelope 讀得到同樣的內容（ADR-0005）。

## 10. 管理後台：驗證、解密、回填

Administrator 開著管理後台時，監聽 `schemaVersion == 3` 的 `mesh_reports`。對每一份：

1. **已處理過就跳過**：`mesh_backfills/{handle}.reportTime` ≥ 這份的 `reportTime`。
2. **解密**：`keyId` 為 0 → `no_key`；解不開或 `formatVersion` 不認得 → `bad_envelope`；`uid` 為空 → `no_account`。
3. **核對登記**：讀 `reporter_handles/{uid}/installations/{handle}`。不存在 → `unregistered`。
4. **驗簽**：以那份登記的 `signingPublicKey` 驗 `rawPacket` 的 Ed25519 簽章（簽章範圍與 `BinaryProtocol` 相同：TTL 以 0 代入、不含簽章）。不通過 → `bad_signature`。
   - 第 3、4 步缺一不可：Reporter 可以在自己的 Admin Envelope 填任何 uid，只有那個 uid 自己登記過、同一把 key 簽的回報才能寫進他的文件。
5. **回填**（transaction）：
   - 讀 `health_reports/{uid}`。存在且它的 `reportTime` ≥ 這份的 → `backend_newer`，不寫。Reporter 連回網路後自己上傳的回報，就是走這一條。
   - 寫 `health_reports/{uid}`（整份）：`id` 新的 UUID v4；`reporterId` = uid；`name`、`area`、`status`、`sos`、`lat`、`lng`；`description` = 勾選的傷勢依表單順序（重傷選項在前）以「、」連接，沒有就 null；`survey` = Detail Tier 的五項；`reportTime` = ISO-8601 UTC 字串，精度到秒（與 App 寫的同一種格式，ADR-0010 才比得起來）。
   - `taskStatus`／`helperId`／`acceptedAt`／`doneAt`：依 App 的 `reportResetsTask` 判斷（Status 變了、傷勢變了、或帶 SOS 而任務已完成）。要重置或原本沒有文件時，若 `mesh_reports/{handle}/task/current` 的 `reportTime` 等於這份，就帶入它的這四個欄位（舊 App 寫的沒有時間，寫 null），否則設為 `waiting` 與三個 null；不重置時保留原值。之後才送到的進度由 Rescuer 的 App 補寫（第 11.1 節），不必重新回填。
   - 寫 `health_report_sensitive/{uid}`（整份）：`reporterId`、`phone`、`bloodType`（選項文字）、`medicalInfo`、三個緊急聯絡人欄位、`surveySensitive`。
6. 寫 `mesh_backfills/{handle}`。

沒有 Administrator 開著後台時不會回填：整段期間都沒有網路的 Reporter，網路上的 Rescuer 要等到有人處理（ADR-0015）。Reporter 連回網路後會自己上傳，不必等回填。

[MESH_GATEWAY.md 第 8 節](MESH_GATEWAY.md#8-給管理後台的介面契約)「與 `health_reports` 去重」改為：有 Admin Envelope 的文件以解出的 uid 為準；`reporter_handles` 的 collection group 查詢只用在 `schemaVersion` 2 的舊文件。

## 11. 救援進度

Rescuer 接下只在 mesh 上看到的 Mutual-aid Task（App 裡的 BLE 任務）時，除了本機進度，也寫進 `mesh_reports/{handle}/task/current`，讓 Administrator 知道有人去了。其他 Rescuer 仍然看不到這份進度。

| 欄位 | 型別 | 說明 |
|---|---|---|
| `taskStatus` | string | `waiting`／`accepted`／`done` |
| `helperId` | string 或 null | 接下任務的 Rescuer uid |
| `reportTime` | timestamp | 這份進度對應的回報 |
| `updatedAt` | timestamp | 伺服器時間 |
| `acceptedAt` | timestamp 或 null | 按下「接受」的時間（#176）；放棄時為 null |
| `doneAt` | timestamp 或 null | 按下「完成」的時間（#176）；接受與放棄時為 null |

- Flutter：`MutualAidTaskBoard.updateStatus` 的 BLE 分支多寫這份文件，需要已登入。沒網路時交給 Firestore 的離線佇列（這是 Rescuer 自己的動作）。
- `acceptedAt`、`doneAt` 是 Rescuer 手機的時鐘（到毫秒），離線時按下的會比 `updatedAt` 早。完成沿用接受時記下的 `acceptedAt`；手機時鐘倒退時 `doneAt` 取 `acceptedAt`。
- 規則：
  - 只有 Administrator 能讀、能刪。
  - `create`：鍵恰好六個；`taskStatus == 'accepted'`；`helperId == request.auth.uid`；`updatedAt == request.time`；`reportTime <= request.time + 10 分鐘`；`acceptedAt` 是 timestamp 且 `<= request.time + 10 分鐘`；`doneAt` 為 null。
  - `update`，同一個 `reportTime`：狀態機與 `health_reports` 相同（等待中 → 已接受只能填自己，時間同 `create`；已接受 → 完成，限原本的 Helper，`acceptedAt` 不變，`doneAt` 是 timestamp、`<= request.time + 10 分鐘` 且不早於 `acceptedAt`；已接受 → 放棄，限原本的 Helper，`helperId`、`acceptedAt`、`doneAt` 清為 null）。
  - `update`，較新的 `reportTime`：只能是自己接下新的回報（`accepted`、`helperId` 是自己、時間同 `create`），而且原本不是別人 `accepted` 中。
- 兩位 Rescuer 都在離線時接下同一筆：先到伺服器的生效，後到的被規則擋下，App 在寫入失敗時提示。

`health_reports` 也記這兩個欄位（Detail Tier，任何登入帳號都讀得到，與 `helperId` 相同）。Helper 接下時寫 `acceptedAt`、清掉 `doneAt`；完成時寫 `doneAt`，`acceptedAt` 不能改；放棄時兩者都清為 null。時間的限制與 `task/current` 相同。Reporter 本人的寫入重置任務時（`reportResetsTask`）也一併清掉兩者；本人與 Administrator 寫整份文件時，規則只檢查型別（不存在、null 或 timestamp）。

**所有裝置一起更新**：規則要求接下與完成時帶時間，沒有這兩個欄位的舊版 App 接不了任務。

### 11.1 合併時補寫（#176）

回填只在當下讀一次 `task/current`：回填之後才送到的進度，以及本人的寫入先到、回填記為 `backend_newer` 時的進度，都不會帶入（第 13 節）。所以由 Rescuer 自己的 App 補寫，不靠管理後台：

- **本機進度**：Rescuer 在 BLE 任務上按下的進度，連同那份回報（Reporter Handle、Status、SOS、座標、`reportTime`）與按下的時間，存在 App 的私有儲存空間（SharedPreferences），App 重開後仍在。收到的其他 BLE 回報仍只放記憶體。最多 200 位 Reporter；回報時間超過 7 天的，App 讀回時丟掉；登出與緊急清除時清掉。
- **跟著同一份回報**：同一位 Reporter 較新、但沒讓任務重置的回報（`reportResetsTask`）進來時，本機進度跟著換過去；重置時丟掉，不帶到新的回報。
- **合併時比較**：互助任務清單開著、已登入，且後端那筆與本機進度的回報是同一份 Health Report（ADR-0010）時，比較後端與本機（`planProgressSync`）：

  | 後端 | 本機（自己） | 做法 |
  |---|---|---|
  | `waiting` | `accepted`／`done` | 以自己的身分依序補寫缺少的步驟（`accepted`，或 `accepted` 再 `done`），帶本機記下的時間；寫完仍留著本機進度 |
  | 自己 `accepted` | `done` | 補寫 `done` |
  | 自己 `accepted` | `waiting`（自己放棄了） | 補寫放棄 |
  | 自己 `accepted`／`done`，與本機相同 | 相同 | 不寫，本機進度留著：後端之後又回到 `waiting` 時再補寫。規則已不讓 Reporter 晚到的寫入把同一份回報蓋回 `waiting`（第 9.4 節），這是保險 |
  | 別人接下或完成 | `accepted`／`done` | 不覆蓋，丟掉本機進度，提示「可能已被其他夥伴先接走」 |
  | 其他（後端已經更前面、兩邊都是 `waiting`） | — | 丟掉本機進度 |

- 補寫依序發出、不等前一步的伺服器確認：Firestore 依呼叫的順序送出同一支手機的寫入，規則看到的是前一步寫完的文件。補寫期間被規則擋下，就是別人先接走了，同樣提示並丟掉本機進度；其他錯誤留著下次再補寫。
- 補寫完成前，合併的那筆先以本機進度顯示，剛接下或完成的任務不會跑回「待救援」。
- 合併後 Rescuer 直接在後端那筆接下、完成或放棄時，以後端為準，丟掉本機進度（否則放棄之後又被補寫回已接受）。
- 按下時沒登入的進度，以之後登入的帳號補寫；按下時登入的是別的帳號，就丟掉。

## 12. 隱私政策與 App 內說明

隨第 14 節的 PR 2（開始送出 Admin Envelope）一起修改 `PRIVACY_POLICY.md`：

- 摘要表：健康回報的廣播版多一份「只有管理員解得開的加密副本（姓名、居住區域、傷勢與狀況調查、電話、血型、病史、緊急聯絡人、帳號 ID）」；聯絡與醫療資訊的讀取者多了管理員。
- 第 2 節：廣播版不再寫「不含姓名、電話」，改為說明加密副本、誰解得開、會被轉傳與暫存在哪裡、金鑰外洩的風險。
- 第 4 節：代傳多上傳加密副本；管理員會替沒有網路的人把回報寫回後端。
- 第 11 節：加密副本隨 `mesh_reports` 保存到災後清空。
- 長度上限與截斷。

App 內：個人檔案與健康回報頁說明「你的聯絡與醫療資訊會加密附在藍牙回報裡，只有管理員能讀」。不加會擋住 SOS 的同意步驟。

[MESH_GATEWAY.md](MESH_GATEWAY.md) 第 1、2、3、5、6、7.5、8、9、10 節，以及 `AGENTS.md` 的 Mesh Gateway 說明、`firestore.rules` 的註解，在對應的 PR 合併時改寫。

## 13. 已知限制

| 限制 | 影響 | 日後處理方式 |
|---|---|---|
| 回填要有 Administrator 開著後台 | 整段期間都沒有網路的 Reporter，網路上的 Rescuer 要等回填才看得到；本人連回網路就自己上傳 | 伺服器端處理（需 Blaze 方案） |
| 私鑰外洩 | 所有仍在手機暫存或 `mesh_reports` 裡、用它加密的 Admin Envelope 都解得開，沒有前向保密 | 換 keyId、災後清空 `mesh_reports` |
| Administrator 在回填閘門內能寫那位 Reporter 的 `health_reports` | 規則無法確認寫入內容來自 Admin Envelope；閘門把範圍限制在專案管理者開出的一位 Reporter、一個 Handle、最長 60 分鐘（第 9.4 節），`mesh_backfills` 不能刪 | 伺服器端回填 |
| 回填一次只開給一位 Reporter | 第 10 節「監聽所有 `mesh_reports`」在閘門下做不到：每位 Reporter 都要專案管理者在 console 開一次 `production-envelope` | 伺服器端回填 |
| 未登記 Handle 的 Reporter 無法回填 | `unregistered`；本人連回網路時會自己上傳（第 7.3 節） | — |
| 頻寬約加倍 | 每份 Health Report 補齊後 512 bytes | 由實驗量測（ADR-0015） |
| 既有的長資料被截斷 | 截斷後的值寫進 mesh 與後端 | 使用者編輯個人檔案時縮短 |
| 離線時接下同一筆 mesh 任務 | 後到的那位寫入失敗 | — |
| mesh 任務進度靠 Rescuer 的 App 補寫 | 回填只在當下讀一次 `task/current`；回填之後才送到的進度，以及本人的寫入先到、回填記為 `backend_newer` 時的進度，都由 Rescuer 的 App 補寫（第 11.1 節，#176），但要等他登入並打開互助任務清單、收到後端那筆；回報時間超過 7 天，或他登出、緊急清除、重裝 App 時，本機進度就沒了，進度只留在 `task/current` | 伺服器端處理（需 Blaze 方案） |
| 本人晚到的寫入整筆被擋 | 同一份回報已經回填、而這筆寫入要重置任務時，連同 `health_report_sensitive` 一起不寫；內容與回填相同，所以沒有差別。App 讀不到後端（例如又斷線）時，仍提示「暫存的回報沒有上傳到雲端」 | — |
| SOS 重新舉起時可能停在已完成 | 本人送出時手機上的資料還不知道任務已完成，`reportResetsTask` 不重置，後端變成 `sos` 但 `done`（本修正之前就有） | — |
| 任務時間是手機的時鐘 | `acceptedAt`／`doneAt` 只限制不晚於伺服器時間加 10 分鐘、`doneAt` 不早於 `acceptedAt`；時鐘不準的手機寫進來的時間可能早很多 | — |

## 14. 實作順序

1. **長度上限**：App 輸入、截斷、`health_reports`／`health_report_sensitive` 的規則與測試。可以先單獨合併。
2. **線路格式版本 4**：金鑰對照表與 Python 測試向量工具、Kotlin 的明文編碼與加密、`sendHealthReport` 多傳的欄位、Kotlin 與 Dart 的解碼、實驗發送器、`PRIVACY_POLICY.md`。所有裝置必須一起更新。
3. **Gateway**：`schemaVersion` 3、`adminEnvelope`，`mesh_reports` 的規則與測試。
4. **救援進度**：`task/current` 的寫入與規則。
5. **回填的規則**：Administrator 寫 `health_reports`／`health_report_sensitive`、`mesh_backfills`。合併後通知管理後台那組依第 10 節開工。
6. **合併時寫回 Rescuer 的進度**（第 11.1 節，#176，已實作）：Rescuer 的 App 把自己在 BLE 任務上的進度存到本機，合併到後端那筆時，若後端落後就以自己的身分寫回 `health_reports`；`health_reports` 與 `task/current` 記下每一步按下的時間（`acceptedAt`／`doneAt`）。規則要求接下與完成時帶時間，所有裝置一起更新；回填契約（MESH_GATEWAY.md 第 8.5 節）多帶這兩個欄位，合併後通知管理後台那組。

原本的第 6 項「本人不補送」（#167）已取消，改為本人連回網路照常上傳（第 7.3 節、ADR-0015）。

## 15. 測試與驗收

**Kotlin**

- 版本 4 的編解碼向量（有位置、沒有位置、keyId 0）；版本 3、長度不符都被拒收。
- 明文編碼：每個欄位的上限、截斷落在字元邊界、`presence` 各位元、選項代碼與位元圖。
- 加密：與 Python 產生的向量一致；內容不變時沿用同一份密文，任一項改變就重新加密。
- 封包：最長的 payload 編碼後未補齊前 ≤ 496 bytes，`FragmentManager` 不切段。
- Gateway：只寫 `mesh_reports`；`adminEnvelope` 原樣上傳。

**Dart**

- `ble_packet_decoder` 的版本 4 向量，與 Kotlin 共用。
- 輸入上限與截斷。
- BLE 任務的進度寫入，帶按下的時間。
- 合併時補寫（#176）：回填先於 Rescuer 連網、本人的寫入後到、本人的寫入先到三種順序，`health_reports` 都寫成 Rescuer 的進度與按下的時間；合併後不跑回「待救援」；後端已由別人接下時不覆蓋並提示；App 重開後本機進度仍在並照樣補寫；`planProgressSync` 的每一種組合。
- 本人的寫入被規則擋下（`HealthReportWriteDenied`）：後端已是同一份（比到秒）或更新的回報時當作已送達，較舊、別人的文件、讀不到時才算失敗；有網路、立即被擋時也一樣。

**規則**（`firestore-tests/rules.test.mjs`）

- `mesh_reports`：`schemaVersion` 3、`adminEnvelope` 長度不是 369 被擋。
- `task/current`：狀態機、冒名、搶別人進行中的任務都被擋；只有 Administrator 讀得到。
- `acceptedAt`／`doneAt`（`task/current` 與 `health_reports`）：晚於伺服器時間加 10 分鐘、`doneAt` 早於 `acceptedAt`、完成時改動 `acceptedAt`、放棄時沒清掉、接下時沒帶時間都被擋；離線時按下、幾小時後才送到的時間允許；補寫的步驟（接下再完成、放棄）依序允許。
- `health_reports`／`health_report_sensitive`：超過上限被擋；Administrator 寫入時 `reporterId` 不等於文件 ID 被擋；Administrator 仍讀不到 `health_report_sensitive`。
- `health_reports` 本人的寫入：同一份（回填到秒、App 帶毫秒）或較舊的回報要重置任務進度時被擋，連同 `health_report_sensitive` 一起；較新的回報可以重置；不改任務欄位時照常寫入。
- 回填閘門：沒有閘門、閘門關閉或過期、範圍超過 60 分鐘、Administrator 或 Reporter 或 Handle 不符、`reportTime` 早於 `minimumReportTime` 都被擋；Administrator 不能回填自己；三份文件缺一被擋；同一份回報不能回填兩次，`id` 要是新的 UUID v4；任務欄位只能同步成 `task/current`。
- `mesh_backfills`：只有 Administrator 能讀寫，沒有人能刪；沒有回填的結果 `uid` 只能是 null 或閘門的 Reporter。

**實機驗收**（A 無網路的 Reporter、B 無網路的 relay、C 有網路的 Gateway、D 有網路但不在 mesh 範圍內的 Rescuer、管理後台）

1. A 填表送出 → `mesh_reports/{A 的 Handle}` 有 `adminEnvelope`。
2. 管理後台處理後 → `health_reports/{A 的 uid}` 與 `health_report_sensitive/{A 的 uid}` 出現，內容與 A 填的相同；D 的互助任務清單看得到 A。
3. A 連回網路 → 照常上傳，覆蓋的是同一份 `health_reports/{A 的 uid}`，內容不變（要重置任務的寫入被規則擋下，內容同樣不變，A 的 App 不提示上傳失敗）；D 的清單上 A 仍只有一筆。
4. A 在沒有任何 Gateway 時送出、之後連回網路 → 照常上傳。
5. 舉著 SOS 的 A 每 30 分鐘重發 → 封包內的 Admin Envelope 與前一次完全相同。
6. B 在 mesh 上接下 A 的任務 → `task/current` 出現，帶 `acceptedAt`；回填後 `health_reports` 的 `taskStatus` 是 `accepted`、`helperId` 是 B、`acceptedAt` 是 B 按下的時間。
7. B 離線時接下並完成 A 的任務，回填在 B 連回網路前發生 → `health_reports` 停在 `waiting`；B 連回網路、打開互助任務清單後，變成 B 完成，帶 `acceptedAt`／`doneAt`（#176）。
8. 回填帶入 B 的進度後，A 才連回網路、送出離線時的寫入 → `health_reports` 維持 B 的進度，A 的 App 不提示上傳失敗。
9. 回填之後，D 在後端那筆接下並完成 A 的任務，A 才連回網路、送出離線時的寫入 → `health_reports` 維持 D 完成，A 的 App 不提示上傳失敗。
10. 抓封包確認每份 HEALTH_REPORT 都是單一封包、沒有切段。
