# Admin Envelope v1

> 狀態：規格，未實作。
> 決策紀錄：[ADR-0015](adr/0015-health-report-carries-admin-envelope.md)（Health Report 帶 Admin Envelope、管理後台回填、Gateway 已代傳就不補送）。修改 [ADR-0005](adr/0005-detail-tier-for-all-sensitive-tier-for-helping-verified-rescuers.md)（Administrator 讀得到 Detail Tier 與 Sensitive Tier）。
> 前提：ADR-0004（SOS 是 Health Report 上的標記）、ADR-0006（驗簽 key 快取）、ADR-0007（狀況調查的分級）、ADR-0008（精確座標）、ADR-0009 與 [MESH_GATEWAY.md](MESH_GATEWAY.md)（Gateway、`mesh_reports`、`reporter_handles`）、ADR-0010（互助任務合併）、ADR-0011 與 [ADMIN_NOTICE_V1.md](ADMIN_NOTICE_V1.md)（管理後台的金鑰處理）、ADR-0012（成立中的回報重發）。
> 領域語彙見 [GLOSSARY.md](../GLOSSARY.md)；本文新增 **Admin Envelope**。

## 1. 目標與範圍

**目標**：整段期間都沒有網路的 Reporter，他的 Health Report 經 Gateway 上傳之後：

1. 管理後台知道他是哪個帳號；
2. 管理後台替他把 Detail Tier 與 Sensitive Tier 寫回 `health_reports`、`health_report_sensitive`，有網路的 Rescuer 與 Verified Rescuer 就照常讀到；
3. 他連回網路時，不必再上傳同一份回報。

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
  │  └─ Flutter：沒網路 → 不寫 Firestore，保留為「待上傳」（第 7.3 節）
  ▼
mesh：flood、gossip sync、每 30 分鐘重發（payload 原封不動，ADR-0012）
  ▼
Gateway G（已登入、有網路）
  └─ batch：set mesh_reports/{handle}（含 adminEnvelope）＋ set mesh_report_receipts/{handle}

Rescuer（只在 mesh 上看到 R）
  └─ 接下任務 ──► set mesh_reports/{handle}/task/current（第 11 節）

管理後台（Administrator）
  └─ 驗簽 → 解開 Admin Envelope → 核對 reporter_handles
       → transaction：health_reports/{uid}、health_report_sensitive/{uid}（只在後端較舊時）
       → set mesh_backfills/{handle}

Reporter R 連回網路
  └─ 讀 reporter_handles/{uid}/installations/{handle} 與 mesh_report_receipts/{handle}
       ├─ 兩者都確認 → 丟掉「待上傳」，不補送
       └─ 其他情況 → 照常上傳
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

### 7.3 沒網路時：待上傳

- 「有網路」的定義與 Gateway 相同（MESH_GATEWAY.md 7.4：預設網路具備 `NET_CAPABILITY_INTERNET` 與 `NET_CAPABILITY_VALIDATED`），由 Kotlin 透過 bridge 提供目前狀態與變動事件。
- 送出時沒網路：**不呼叫 Firestore 寫入**（寫進 SDK 的離線佇列就取消不了），改把這次要寫的兩份內容連同 `uid`、`reportTime` 存成「待上傳」。每個帳號只留最新一份；存在加密的本機儲存。
- 判斷有網路、但寫入在等伺服器確認時斷線，那一筆已進離線佇列，照舊由 SDK 送出，不算待上傳。

### 7.4 連回網路時

App 啟動時，以及網路從沒有變成有的時候，若有待上傳：

1. 目前登入的帳號不是待上傳的 `uid`：丟掉待上傳。
2. 從伺服器讀（不用快取）`reporter_handles/{uid}/installations/{handle}`，確認存在且 `signingPublicKey` 是本機這一把。
3. 從伺服器讀 `mesh_report_receipts/{handle}`，確認存在且 `reportTime` ≥ 待上傳的 `reportTime`（比到秒）。
4. 2、3 都成立：Gateway 已代傳，管理後台能回填，**丟掉待上傳，不補送**。健康回報頁顯示「已由附近的手機代傳」。
5. 其他情況（不成立、讀取失敗、權限被拒）：照 7.2 上傳，再丟掉待上傳。讀不到時一律上傳，寧可重複也不要漏。

第 2 步的理由：回填只認登記在 uid 名下的 Handle（第 10 節）。登記還沒到伺服器時，Gateway 雖然代傳了，後台也無法回填，本人必須自己上傳。

## 8. Gateway 端

- `GatewayReport` 多帶 Admin Envelope（來自解碼後的 payload）。
- 上傳改為一個 batch：`set mesh_reports/{handle}`（`schemaVersion` 3，多一個 `adminEnvelope` 欄位）與 `set mesh_report_receipts/{handle}`（`reporterHandle`、`reportTime`）。兩筆一起成功或一起失敗；`PERMISSION_DENIED` 照舊視同已有人寫過（MESH_GATEWAY.md 7.5）。
- 其他行為（上傳條件、暫存、去重）不變。Gateway 不解讀 Admin Envelope。

## 9. Firestore 資料模型與規則

### 9.1 `mesh_reports/{reporterHandle}`

`schemaVersion` 改為 **3**，多一個欄位：

| 欄位 | 型別 | 說明 |
|---|---|---|
| `adminEnvelope` | bytes | payload 尾端的 369 bytes，原樣 |

規則：鍵恰好 13 個；`schemaVersion == 3`；`adminEnvelope` 是 bytes 且長度等於 369。其餘條件不變（MESH_GATEWAY.md 第 6 節）。`rawPacket` 補齊後是 512 bytes，現有的 1 KB 上限不變。文件約 1.1 KB。

### 9.2 `mesh_report_receipts/{reporterHandle}`（新增）

Gateway 已上傳的最新 `reportTime`，給 Reporter 本人判斷要不要補送。不放 `gatewayUid`：讀得到這份文件的人，只要冒領了 Handle 就能讀，不能讓他因此知道哪些帳號曾在那位 Reporter 附近。

| 欄位 | 型別 | 說明 |
|---|---|---|
| `reporterHandle` | string | 與文件 ID 相同 |
| `reportTime` | timestamp | 與同一個 batch 寫入的 `mesh_reports/{handle}.reportTime` 相同 |

```
match /mesh_report_receipts/{handle} {
  allow read: if isAdmin()
              || (request.auth != null
                  && exists(/databases/$(database)/documents/reporter_handles/$(request.auth.uid)/installations/$(handle)));
  allow create, update: if request.auth != null
              && request.resource.data.keys().hasAll(['reporterHandle', 'reportTime'])
              && request.resource.data.keys().hasOnly(['reporterHandle', 'reportTime'])
              && handle.matches('^[0-9a-f]{12}$')
              && handle == request.resource.data.reporterHandle
              && request.resource.data.reportTime
                   == getAfter(/databases/$(database)/documents/mesh_reports/$(handle)).data.reportTime;
  allow delete: if isAdmin();
}
```

`getAfter` 讓收據只能等於 `mesh_reports` 寫入後的 `reportTime`，而 `mesh_reports` 只能往新的方向更新，收據也就只會往前走。

### 9.3 `mesh_reports/{reporterHandle}/task/current`（新增）

見[第 11 節](#11-救援進度)。

### 9.4 `mesh_backfills/{reporterHandle}`（新增）

管理後台處理過哪些 `mesh_reports`，以及結果。只有 Administrator 能讀寫。

| 欄位 | 型別 | 說明 |
|---|---|---|
| `reportTime` | timestamp | 處理的是哪一份回報 |
| `outcome` | string | `backfilled`／`backend_newer`／`no_key`／`no_account`／`unregistered`／`bad_signature`／`bad_envelope` |
| `uid` | string 或 null | 解出的 uid |
| `processedAt` | timestamp | 伺服器時間 |
| `processedBy` | string | 處理的 Administrator uid |

### 9.5 `health_reports` 與 `health_report_sensitive`

- **長度上限**：本人寫入與 Administrator 寫入都檢查第 6 節的上限（`name`、`area`；`phone`、`medicalInfo`、`emergencyContactName`、`emergencyContactPhone`、`emergencyContactRelation`、`surveySensitive.notes`）。
- **Administrator 寫入**（回填）：
  - `health_reports/{docId}`：`allow create, update: if isAdmin() && request.resource.data.reporterId == docId && 欄位與 survey 的檢查同本人寫入`。
  - `health_report_sensitive/{uid}`：`allow create, update: if isAdmin() && request.resource.data.reporterId == uid && 欄位與 surveySensitive 的檢查同本人寫入`。
  - 不開放 Administrator 讀 `health_report_sensitive`：回填用不到，Administrator 要看的內容已在 Admin Envelope 裡。
- 規則檔開頭「Administrator 讀不到 Sensitive Tier」的說明要改寫：規則仍不給 Administrator 讀這份文件，但他經由 Admin Envelope 讀得到同樣的內容（ADR-0005）。

## 10. 管理後台：驗證、解密、回填

Administrator 開著管理後台時，監聽 `schemaVersion == 3` 的 `mesh_reports`。對每一份：

1. **已處理過就跳過**：`mesh_backfills/{handle}.reportTime` ≥ 這份的 `reportTime`。
2. **解密**：`keyId` 為 0 → `no_key`；解不開或 `formatVersion` 不認得 → `bad_envelope`；`uid` 為空 → `no_account`。
3. **核對登記**：讀 `reporter_handles/{uid}/installations/{handle}`。不存在 → `unregistered`。
4. **驗簽**：以那份登記的 `signingPublicKey` 驗 `rawPacket` 的 Ed25519 簽章（簽章範圍與 `BinaryProtocol` 相同：TTL 以 0 代入、不含簽章）。不通過 → `bad_signature`。
   - 第 3、4 步缺一不可：Reporter 可以在自己的 Admin Envelope 填任何 uid，只有那個 uid 自己登記過、同一把 key 簽的回報才能寫進他的文件。
5. **回填**（transaction）：
   - 讀 `health_reports/{uid}`。存在且它的 `reportTime` ≥ 這份的 → `backend_newer`，不寫。
   - 寫 `health_reports/{uid}`（整份）：`id` 新的 UUID v4；`reporterId` = uid；`name`、`area`、`status`、`sos`、`lat`、`lng`；`description` = 勾選的傷勢依表單順序（重傷選項在前）以「、」連接，沒有就 null；`survey` = Detail Tier 的五項；`reportTime` = ISO-8601 UTC 字串，精度到秒（與 App 寫的同一種格式，ADR-0010 才比得起來）。
   - `taskStatus`／`helperId`：依 App 的 `reportResetsTask` 判斷（Status 變了、傷勢變了、或帶 SOS 而任務已完成）。要重置或原本沒有文件時，若 `mesh_reports/{handle}/task/current` 的 `reportTime` 等於這份，就帶入它的 `taskStatus`、`helperId`，否則設為 `waiting`、null；不重置時保留原值。
   - 寫 `health_report_sensitive/{uid}`（整份）：`reporterId`、`phone`、`bloodType`（選項文字）、`medicalInfo`、三個緊急聯絡人欄位、`surveySensitive`。
6. 寫 `mesh_backfills/{handle}`。

沒有 Administrator 開著後台時不會回填，網路上的 Rescuer 要等到有人處理（ADR-0015）。

[MESH_GATEWAY.md 第 8 節](MESH_GATEWAY.md#8-給管理後台的介面契約)「與 `health_reports` 去重」改為：有 Admin Envelope 的文件以解出的 uid 為準；`reporter_handles` 的 collection group 查詢只用在 `schemaVersion` 2 的舊文件。

## 11. 救援進度

Rescuer 接下只在 mesh 上看到的 Mutual-aid Task（App 裡的 BLE 任務）時，除了本機進度，也寫進 `mesh_reports/{handle}/task/current`，讓 Administrator 知道有人去了。其他 Rescuer 仍然看不到這份進度。

| 欄位 | 型別 | 說明 |
|---|---|---|
| `taskStatus` | string | `waiting`／`accepted`／`done` |
| `helperId` | string 或 null | 接下任務的 Rescuer uid |
| `reportTime` | timestamp | 這份進度對應的回報 |
| `updatedAt` | timestamp | 伺服器時間 |

- Flutter：`MutualAidTaskBoard.updateStatus` 的 BLE 分支多寫這份文件，需要已登入。沒網路時交給 Firestore 的離線佇列（這是 Rescuer 自己的動作）。
- 規則：
  - 只有 Administrator 能讀、能刪。
  - `create`：鍵恰好四個；`taskStatus == 'accepted'`；`helperId == request.auth.uid`；`updatedAt == request.time`；`reportTime <= request.time + 10 分鐘`。
  - `update`，同一個 `reportTime`：狀態機與 `health_reports` 相同（等待中 → 已接受只能填自己；已接受 → 完成或放棄，限原本的 Helper，放棄時 `helperId` 清為 null）。
  - `update`，較新的 `reportTime`：只能是自己接下新的回報（`accepted`、`helperId` 是自己），而且原本不是別人 `accepted` 中。
- 兩位 Rescuer 都在離線時接下同一筆：先到伺服器的生效，後到的被規則擋下，App 在寫入失敗時提示。

## 12. 隱私政策與 App 內說明

隨第 14 節的 PR 2（開始送出 Admin Envelope）一起修改 `PRIVACY_POLICY.md`：

- 摘要表：健康回報的廣播版多一份「只有管理員解得開的加密副本（姓名、居住區域、傷勢與狀況調查、電話、血型、病史、緊急聯絡人、帳號 ID）」；聯絡與醫療資訊的讀取者多了管理員。
- 第 2 節：廣播版不再寫「不含姓名、電話」，改為說明加密副本、誰解得開、會被轉傳與暫存在哪裡、金鑰外洩的風險。
- 第 4 節：代傳多上傳加密副本與收據；管理員會替沒有網路的人把回報寫回後端；Gateway 已代傳時，本人連回網路不再上傳。
- 第 11 節：加密副本隨 `mesh_reports` 保存到災後清空。
- 長度上限與截斷。

App 內：個人檔案與健康回報頁說明「你的聯絡與醫療資訊會加密附在藍牙回報裡，只有管理員能讀」。不加會擋住 SOS 的同意步驟。

[MESH_GATEWAY.md](MESH_GATEWAY.md) 第 1、2、3、5、6、7.5、8、9、10 節，以及 `AGENTS.md` 的 Mesh Gateway 說明、`firestore.rules` 的註解，在對應的 PR 合併時改寫。

## 13. 已知限制

| 限制 | 影響 | 日後處理方式 |
|---|---|---|
| 回填要有 Administrator 開著後台 | Gateway 代傳、本人不補送時，網路上的 Rescuer 要等回填才看得到 | 伺服器端處理（需 Blaze 方案） |
| 偽造的收據 | 有人用真實的 Handle 與 `reportTime` 寫假的 `mesh_reports` 與收據，本人就不補送，假的 Admin Envelope 又過不了驗證；這份回報到不了後端，直到 Reporter 再送一份 | 伺服器端驗簽（ADR-0009） |
| 私鑰外洩 | 所有仍在手機暫存或 `mesh_reports` 裡、用它加密的 Admin Envelope 都解得開，沒有前向保密 | 換 keyId、災後清空 `mesh_reports` |
| Administrator 能寫任何人的 `health_reports` | 規則無法確認寫入內容來自 Admin Envelope；`mesh_backfills` 的稽核紀錄靠後台自律 | 伺服器端回填 |
| 未登記 Handle 的 Reporter 無法回填 | `unregistered`；本人連回網路時會自己上傳（7.4 第 2 步） | — |
| 頻寬約加倍 | 每份 Health Report 補齊後 512 bytes | 由實驗量測（ADR-0015） |
| 既有的長資料被截斷 | 截斷後的值寫進 mesh 與後端 | 使用者編輯個人檔案時縮短 |
| 離線時接下同一筆 mesh 任務 | 後到的那位寫入失敗 | — |

## 14. 實作順序

1. **長度上限**：App 輸入、截斷、`health_reports`／`health_report_sensitive` 的規則與測試。可以先單獨合併。
2. **線路格式版本 4**：金鑰對照表與 Python 測試向量工具、Kotlin 的明文編碼與加密、`sendHealthReport` 多傳的欄位、Kotlin 與 Dart 的解碼、實驗發送器、`PRIVACY_POLICY.md`。所有裝置必須一起更新。
3. **Gateway**：`schemaVersion` 3、`adminEnvelope`、收據的 batch，`mesh_reports` 與 `mesh_report_receipts` 的規則與測試。
4. **救援進度**：`task/current` 的寫入與規則。
5. **回填的規則**：Administrator 寫 `health_reports`／`health_report_sensitive`、`mesh_backfills`。合併後通知管理後台那組依第 10 節開工。
6. **本人不補送**（第 7.3、7.4 節）：**必須等管理後台的回填上線後才合併**，否則 Gateway 代傳的回報不會出現在後端。

## 15. 測試與驗收

**Kotlin**

- 版本 4 的編解碼向量（有位置、沒有位置、keyId 0）；版本 3、長度不符都被拒收。
- 明文編碼：每個欄位的上限、截斷落在字元邊界、`presence` 各位元、選項代碼與位元圖。
- 加密：與 Python 產生的向量一致；內容不變時沿用同一份密文，任一項改變就重新加密。
- 封包：最長的 payload 編碼後未補齊前 ≤ 496 bytes，`FragmentManager` 不切段。
- Gateway：batch 寫入兩份文件；`adminEnvelope` 原樣上傳。

**Dart**

- `ble_packet_decoder` 的版本 4 向量，與 Kotlin 共用。
- 輸入上限與截斷。
- 待上傳：沒網路時不寫 Firestore；7.4 的每一條分支（帳號不同、登記不在、收據較舊、讀取失敗、兩者都成立）。
- BLE 任務的進度寫入。

**規則**（`firestore-tests/rules.test.mjs`）

- `mesh_reports`：`schemaVersion` 3、`adminEnvelope` 長度不是 369 被擋。
- `mesh_report_receipts`：與同一個 batch 的 `mesh_reports` 不一致被擋；單獨寫入舊的 `reportTime` 被擋；登記了 Handle 的本人與 Administrator 讀得到，其他人讀不到。
- `task/current`：狀態機、冒名、搶別人進行中的任務都被擋；只有 Administrator 讀得到。
- `health_reports`／`health_report_sensitive`：超過上限被擋；Administrator 寫入時 `reporterId` 不等於文件 ID 被擋；Administrator 仍讀不到 `health_report_sensitive`。
- `mesh_backfills`：只有 Administrator 能讀寫。

**實機驗收**（A 無網路的 Reporter、B 無網路的 relay、C 有網路的 Gateway、D 有網路但不在 mesh 範圍內的 Rescuer、管理後台）

1. A 填表送出 → `mesh_reports/{A 的 Handle}` 有 `adminEnvelope`，`mesh_report_receipts` 同時出現。
2. 管理後台處理後 → `health_reports/{A 的 uid}` 與 `health_report_sensitive/{A 的 uid}` 出現，內容與 A 填的相同；D 的互助任務清單看得到 A。
3. A 連回網路 → 不再上傳，健康回報頁顯示已由附近的手機代傳。
4. A 在沒有任何 Gateway 時送出、之後連回網路 → 照常上傳。
5. 舉著 SOS 的 A 每 30 分鐘重發 → 封包內的 Admin Envelope 與前一次完全相同。
6. B 在 mesh 上接下 A 的任務 → `task/current` 出現；回填後 `health_reports` 的 `taskStatus` 是 `accepted`、`helperId` 是 B。
7. 抓封包確認每份 HEALTH_REPORT 都是單一封包、沒有切段。
