# Mesh Gateway 規格

> 狀態：已實作（#108–#113、#160–#163、#165–#166），待實機驗收（第 10 節）與管理後台實作回填。實作與草案不同之處已併入本文。
> 決策紀錄：[ADR-0008](adr/0008-broadcast-tier-carries-precise-location.md)（Broadcast Tier 帶精確座標，取代 geohash-6）、[ADR-0009](adr/0009-gateway-uploads-broadcast-tier-from-kotlin.md)（Gateway 由 Kotlin 寫 Firestore）、[ADR-0015](adr/0015-health-report-carries-admin-envelope.md)（Health Report 帶 Admin Envelope、`schemaVersion` 3、mesh 任務進度、管理後台回填，以及 Reporter 連回網路照常上傳）。
> 前提：ADR-0003（分層揭露）、ADR-0004（SOS 是 Health Report 上的標記）、ADR-0005（Detail／Sensitive Tier）、ADR-0006（驗簽 key 快取）、ADR-0007（狀況調查分層）、ADR-0010（互助任務合併）、ADR-0011（管理後台金鑰處理）、ADR-0012（成立中的回報重發）。
> 領域語彙見 [GLOSSARY.md](../GLOSSARY.md)；本文用到 **Gateway**、**Administrator** 與 **Admin Envelope**。

## 1. 目標與範圍

**目標**：整段期間都沒有網路的 Reporter，其 Health Report（Broadcast Tier 與原樣的 Admin Envelope）經 mesh 到達任何一支已登入、有網路的手機後，由 Gateway 寫進 Firestore 的 `mesh_reports`，讓管理後台能以**村里、收容避難所的層級**統計各區有多少人需要協助、解開 Admin Envelope 辨識 Reporter，並派人前往個別的 Reporter（ADR-0008、ADR-0015）。

**消費端**：另一組開發的 Flutter Web 管理後台，以 Administrator 帳號讀 Firestore。介面契約見[第 8 節](#8-給管理後台的介面契約)。

**不在範圍內**：

- Gateway 解密或解讀 Admin Envelope（Detail Tier 與 Sensitive Tier 只封在 Admin Envelope 內原樣代傳，只有 Administrator 解得開，ADR-0015）。
- 伺服器端驗簽、Cloud Functions（不開 Blaze 方案）。
- 自動刪除 `mesh_reports`。
- App 內顯示 gateway 上傳的資料；互助任務維持原樣。
- 改動 Relay Decision、TTL 或 gossip sync。
- 管理後台本身的畫面與統計邏輯（另一組負責）。

## 2. 資料流

```
Reporter A（無網路）
  │  HEALTH_REPORT v4（簽章，Broadcast Tier ‖ Admin Envelope，精確座標）
  ▼
mesh：flood（TTL 7，ADR-0014）或 gossip sync 補送（TTL 0，2 小時內）
      成立中的回報另由 A 的裝置每 30 分鐘重發，reportTime 不變（ADR-0012）
  │
  ▼
Gateway G（已登入、gateway 開啟）
  MessageHandler.handleHealthReport ── 驗證通過、可解碼、非實驗 Handle
  │
  ├─ 有網路 ──► set mesh_reports/{reporterHandle}（含 adminEnvelope）
  └─ 沒網路 ──► 記憶體暫存（每個 Handle 最新一份，≤ 2 小時）── 網路恢復 ──► set

Reporter（曾經有網路、已登入）
  └─ App 啟動 ──► set reporter_handles/{uid}/installations/{reporterHandle}

Reporter A 連回網路
  └─ 離線佇列照常送出 health_reports/{uid}、health_report_sensitive/{uid}
     （與回填寫的是同一份文件，ADMIN_ENVELOPE_V1.md 第 7.3 節）

Rescuer（只在 mesh 上看到 A，已登入）
  └─ 接下／放棄／完成任務 ──► set mesh_reports/{reporterHandle}/task/current

管理後台（Administrator）
  └─ 監聽 mesh_reports（schemaVersion 3）→ 解開 Admin Envelope → 核對 reporter_handles 與驗簽
       → transaction：回填 health_reports/{uid}（帶入 task/current）與 health_report_sensitive/{uid}
       → set mesh_backfills/{reporterHandle}；統計與去重
```

## 3. 線路格式（ADR-0008、ADR-0015）

Gateway 最初上線時，Broadcast Tier 帶的是 geohash-6（payload 版本 2）；ADR-0008 改為精確座標（版本 3）；ADR-0015 在尾端加上固定 369 bytes 的 Admin Envelope（版本 4，細節見 [ADMIN_ENVELOPE_V1.md](ADMIN_ENVELOPE_V1.md) 第 3、4 節）：

| 項目 | 版本 2 | 版本 3 | 版本 4（目前） |
|---|---|---|---|
| 位置 | `geohashLen`（0 或 6）＋ ASCII geohash | flags bit1 表示有位置；有的話是兩個 big-endian int32（緯度、經度，單位 1e-7 度） | 同版本 3 |
| Admin Envelope | 無 | 無 | 尾端固定 369 bytes，原樣代傳 |
| 解碼端接受的版本 | 1、2 | 只有 3 | **只有 4** |
| `MAX_ENCODED_SIZE` | 20 | 21（沒有位置時 13） | **390**（沒有位置時 382） |
| `mesh_reports.schemaVersion` | 1（`geohash`） | 2（`lat`／`lng`） | **3**（新增 `adminEnvelope`） |

- 兩端的權威向量（`DisasterReportTest`、`health_report_payload_test.dart`）同步更新。
- 舊版裝置與新版互相拒收；所有裝置一起更新，實機實驗期間不混用。舊版 Gateway 寫的 `schemaVersion` 1、2 文件都會被新規則擋下。

## 4. 名詞

- **Gateway**：已登入、有網路且開啟代傳的裝置，把經 mesh 收到的別人的 Health Report（Broadcast Tier）寫進 Firestore。與 Relay 不同：Relay 把封包送往 mesh，Gateway 把它送往後端。這是 Gateway 送出 mesh 的方向，也是本文唯一談的方向；Gateway 另外會把 Admin Notice 從 Firestore 注入 mesh，見 [ADMIN_NOTICE_V1.md](ADMIN_NOTICE_V1.md)，那個方向不受代傳開關控制。
- **Administrator**：`admins/{uid}` 文件存在的帳號，只能由 Firebase console 或 Admin SDK 授予。讀得到 `mesh_reports`、`reporter_handles`、`task/current` 與 `mesh_backfills`，可解開 Admin Envelope 並於回填時寫入 `health_reports` 與 `health_report_sensitive`（但規則仍不開放讀取 `health_report_sensitive`）。與 Verified Rescuer 是兩個獨立的角色。

## 5. Firestore 資料模型

### 5.1 `admins/{uid}`

文件存在即為 Administrator，內容不限。比照 `rescuers/{uid}`：本人可讀自己那份，客戶端一律不可寫。

### 5.2 `mesh_reports/{reporterHandle}`

每個 Reporter Handle 一份文件，只保留 `reportTime` 最新的回報。文件 ID 是小寫的 12 個十六進位字元。

| 欄位 | 型別 | 說明 |
|---|---|---|
| `schemaVersion` | int | 固定為 `3`（`2` 不含 `adminEnvelope`；`1` 是 geohash-6 的舊格式） |
| `reporterHandle` | string | 與文件 ID 相同 |
| `status` | string | `安全`／`輕傷`／`重傷`／`未宣告`，與 `health_reports.status` 同一組值 |
| `sos` | bool | Reporter 正舉著 SOS |
| `lat` | number 或 null | Reporter 的精確緯度（payload 的 1e-7 度換成度）；沒有位置時為 null |
| `lng` | number 或 null | 精確經度；與 `lat` 同時為 null 或同時有值 |
| `reportTime` | timestamp | payload 的回報時間（Reporter 手機的時鐘，精度到秒） |
| `uploadedAt` | timestamp | 伺服器時間（寫入時的 `request.time`） |
| `gatewayUid` | string | 寫入者的 uid |
| `senderPeerId` | string | 封包標頭的 `senderID`（16 個十六進位字元） |
| `rawPacket` | bytes | 收到的 HEALTH_REPORT 封包原樣編碼，含 content tag 與簽章 |
| `announcement` | bytes 或 null | 發送者經過驗證的已簽章 ANNOUNCE；取不到時為 null |
| `adminEnvelope` | bytes | payload 尾端的 369 bytes，原樣，Gateway 不解密（[ADMIN_ENVELOPE_V1.md](ADMIN_ENVELOPE_V1.md) 第 4、9.1 節） |

- `rawPacket` 是管理後台回填時的驗簽材料（ADR-0009、ADR-0015，詳見[第 8 節](#8-給管理後台的介面契約)）；`announcement` 留作日後查驗發送者 ANNOUNCE 的稽核材料。`rawPacket` 必須是**收到時的編碼**，而不是 `MessageHandler` 剝掉 content tag 之後的版本。重新編碼時要保留收到時的壓縮狀態（見 `BinaryProtocol` 對 preimage 的說明）。
- `announcement` 取自 `HealthReportSigningKeyCache.announcementFor`：每份通過驗證的 ANNOUNCE 都會記進這份快取，保留 2 小時（ADR-0006），與 gateway 的暫存期限相同。Gateway 在**收到回報的當下**取這份 ANNOUNCE，連同回報一起暫存。
- 13 個欄位每次都要寫：`lat`、`lng` 與 `announcement` 沒有值時寫 null，不能省略（規則以 `hasAll` 檢查）。
- 一份文件約 1.1 KB（`rawPacket` 補齊後是 512 bytes，仍在 1 KB 上限內）。

### 5.3 `reporter_handles/{uid}/installations/{reporterHandle}`

Reporter 本人登記「這次安裝的 Handle 屬於我」。一個帳號可以有多支手機（多份文件）；一支手機先後登入不同帳號時，同一個 Handle 會出現在多個 uid 底下。

| 欄位 | 型別 | 說明 |
|---|---|---|
| `reporterHandle` | string | 與文件 ID 相同 |
| `signingPublicKey` | bytes | 本機 Ed25519 簽章公鑰（32 bytes，即 ANNOUNCE 中那一把） |
| `noticePublicKey` | bytes | 本機 Admin Notice 收件公鑰（X25519，32 bytes），每次登入換一把（#140，[ADMIN_NOTICE_V1.md](ADMIN_NOTICE_V1.md) 收件者加密金鑰） |
| `registeredAt` | timestamp | 伺服器時間 |

登出時不刪除。

### 5.4 `mesh_reports/{reporterHandle}/task/current`

Rescuer 接下、完成或放棄只在 mesh 上看到的 Mutual-aid Task 時寫入的進度，讓 Administrator 知道已有人前往並在回填 `health_reports` 時一併帶入（[ADMIN_ENVELOPE_V1.md](ADMIN_ENVELOPE_V1.md) 第 11 節）。只有 Administrator 讀得到。

| 欄位 | 型別 | 說明 |
|---|---|---|
| `taskStatus` | string | `waiting`／`accepted`／`done` |
| `helperId` | string 或 null | 接下任務的 Rescuer uid；放棄時為 null |
| `reportTime` | timestamp | 這份進度對應的 Health Report 回報時間 |
| `updatedAt` | timestamp | 伺服器時間 |
| `acceptedAt` | timestamp 或 null | Rescuer 按下「接受」的時間（#176）；放棄時為 null |
| `doneAt` | timestamp 或 null | Rescuer 按下「完成」的時間（#176）；接受與放棄時為 null |

`acceptedAt`、`doneAt` 是 Rescuer 手機的時鐘，不是伺服器時間：離線時按下、連回網路才送到的，會比 `updatedAt` 早很多。規則只限制不晚於伺服器時間加 10 分鐘、`doneAt` 不早於 `acceptedAt`（第 6 節）。#176 之前的 App 寫的文件沒有這兩個欄位。

### 5.5 `mesh_backfills/{reporterHandle}`

管理後台處理過哪些 `mesh_reports` 以及結果，避免重複處理並留存稽核紀錄（[ADMIN_ENVELOPE_V1.md](ADMIN_ENVELOPE_V1.md) 第 9.3 節）。只有 Administrator 能讀寫與刪除。

| 欄位 | 型別 | 說明 |
|---|---|---|
| `reportTime` | timestamp | 處理的是哪一份回報 |
| `outcome` | string | `backfilled`／`backend_newer`／`no_key`／`no_account`／`unregistered`／`bad_signature`／`bad_envelope` |
| `uid` | string 或 null | 解出的 Reporter uid；未解出或無帳號時為 null |
| `processedAt` | timestamp | 伺服器時間（`request.time`） |
| `processedBy` | string | 處理的 Administrator uid（`request.auth.uid`） |

## 6. Firestore 規則

以下是規則要達成的條件，實作時寫進 `firestore.rules`，並在 `firestore-tests/rules.test.mjs` 補上對應測試。

```
function isAdmin() {
  return request.auth != null
      && exists(/databases/$(database)/documents/admins/$(request.auth.uid));
}

match /admins/{uid} {
  allow read: if request.auth != null && request.auth.uid == uid;
  allow write: if false;
}

match /mesh_reports/{handle} {
  allow read, delete: if isAdmin();
  allow create: if validMeshReport(handle);
  allow update: if validMeshReport(handle)
                && request.resource.data.reportTime > resource.data.reportTime;

  match /task/{docId} {
    allow read, delete: if isAdmin();
    allow create: if validMeshTask() && acceptsNow();  // accepted、helperId 是自己、acceptedAt 合法、doneAt 為 null
    allow update: if validMeshTask() && /* 同 reportTime 狀態機，或較新 reportTime 接下 */;
  }
}

match /mesh_backfills/{handle} {
  allow read, delete: if isAdmin();
  allow create, update: if isAdmin() && validMeshBackfill(handle);
}

// health_reports/{docId} 與 health_report_sensitive/{uid} 另開放 Administrator 回填寫入：
//   - 條件：reporterId == 文件 ID，欄位、survey／surveySensitive 與整份文件的 UTF-8 長度上限
//     檢查同本人建立；
//   - Administrator 仍然不能讀 health_report_sensitive，也不能刪這兩份文件。

match /reporter_handles/{uid}/installations/{handle} {
  allow read: if isAdmin() || isOwner(uid);
  allow create, update: if isOwner(uid) && validInstallation(handle);
  allow delete: if isAdmin() || isOwner(uid);
}

// 第 8 節的去重要用 collection group 查詢 installations；collection group 查詢只認
// 遞迴萬用字元的規則，所以另開這一條。規則之間是 OR，非 Administrator 不會因此多讀到
// 任何東西。其他地方不要再用 installations 當集合名稱。
match /{path=**}/installations/{handle} {
  allow read: if isAdmin();
}
```

`validMeshReport(handle)` 必須全部成立：

- `request.auth != null`，且 `gatewayUid == request.auth.uid`。
- 鍵**恰好**是 5.2 列出的 13 個（`hasAll` 與 `hasOnly`），`lat`、`lng` 與 `announcement` 即使為 null 也要在；`schemaVersion == 3`。
- `handle` 符合 `^[0-9a-f]{12}$`，且等於 `reporterHandle`。
- `status` 屬於四個值之一；`sos` 是 bool；合法組合依 ADR-0004：`安全` 不可帶 SOS，`未宣告` 必須帶 SOS。
- `lat`、`lng` 同時為 null，或同時是 number 且在 ±90°、±180° 以內。
- `senderPeerId` 符合 `^[0-9a-f]{16}$`。
- `uploadedAt == request.time`。
- `reportTime` 是 timestamp，且 `<= request.time + 10 分鐘`（容忍時鐘誤差，並防止用未來時間鎖住文件）。
- `reportTime >= request.time - 2 小時 10 分鐘`（不接受超過保留期限的舊回報）。
- `rawPacket` 是 bytes 且不超過 1 KB；`announcement` 為 null 或不超過 1 KB 的 bytes。
- `adminEnvelope` 是 bytes 且長度恰好等於 369。

`mesh_reports/{handle}/task/current`（[ADMIN_ENVELOPE_V1.md](ADMIN_ENVELOPE_V1.md) 第 11 節）：

- `validMeshTask()`：鍵恰好是 5.4 列出的 6 個；`updatedAt == request.time`；`reportTime` 是 timestamp 且 `<= request.time + 10 分鐘`。
- 接下（create、同 `reportTime` 的等待中 → 已接受、較新 `reportTime` 的接下）：`helperId` 是自己，`acceptedAt` 是 timestamp 且 `<= request.time + 10 分鐘`，`doneAt` 為 null。
- 完成：限原本的 Helper，`acceptedAt` 不變，`doneAt` 是 timestamp、`<= request.time + 10 分鐘`，且不早於 `acceptedAt`。
- 放棄：限原本的 Helper，`helperId`、`acceptedAt`、`doneAt` 都清為 null。
- `health_reports` 的 Helper 狀態機有相同的時間限制（#176）。

`mesh_backfills/{handle}`：

- 讀、寫（create／update）、刪：只有 Administrator。
- `validMeshBackfill(handle)`：`handle` 符合 `^[0-9a-f]{12}$`；鍵恰好是 5.5 列出的 5 個；`reportTime` 是 timestamp；`outcome` 屬於 7 個合法值之一；`uid` 為 string 或 null；`processedAt == request.time`；`processedBy == request.auth.uid`。

`health_reports/{docId}` 與 `health_report_sensitive/{uid}` 的 Administrator 回填權限：

- `allow create, update`：需為 Administrator、`request.resource.data.reporterId == 文件 ID`，且通過與本人建立相同的欄位白名單、`sos` 布林（`health_reports`）、`survey`／`surveySensitive` 鍵白名單，以及**整份文件**的 UTF-8 位元組上限檢查（[ADMIN_ENVELOPE_V1.md](ADMIN_ENVELOPE_V1.md) 第 6、9.5 節）。`health_reports` 的 `acceptedAt`、`doneAt` 只檢查型別（不存在、null 或 timestamp），回填帶入的是 `task/current` 裡 Rescuer 手機的時間，可能比回填早很多。
- 不開放 Administrator 讀取 `health_report_sensitive`（回填用不到，相同內容已在 Admin Envelope 內），也不開放刪除這兩份文件。

`validInstallation(handle)`：鍵恰好是 5.3 列出的那些（`hasAll` 與 `hasOnly`）；`handle` 符合 `^[0-9a-f]{12}$` 且等於 `reporterHandle`；`signingPublicKey` 與 `noticePublicKey` 都是 32 bytes；`registeredAt == request.time`。

注意：`mesh_reports` 的 update 要求 `reportTime` **嚴格遞增**。同一秒內送出的第二份回報會被拒；這種情況極少見，接受。

## 7. Gateway 行為

### 7.1 程式位置與生命週期

- `gateway/` 套件：
  - `MeshGateway`：決定上傳什麼。輸入是收到的回報、網路、登入狀態與設定開關，輸出只有注入的上傳 port（`MeshReportUploader`），時鐘也是注入的。輸入依到達順序在單一 coroutine 上處理，上傳一筆一筆來。
  - `FirestoreMeshReportUploader`：上傳 port 的 Firestore 實作，只負責組文件與分類錯誤。
  - `MeshGatewayRuntime`：由 `MeshForegroundService` 在 `onCreate` 建立、`onDestroy` 停止，生命週期與 mesh 相同。它接上協定層 hook、FirebaseAuth 的登入狀態、預設網路與設定；停止時把這些註冊全部解除。行程裡沒有初始化 Firebase 時不建立 Gateway，mesh 照常運作。
- 因為跟著前景服務，使用者關閉「背景執行」、前景服務沒有啟動時，也沒有 Gateway。
- Firebase 程式碼不進 `mesh/`：`MessageHandler` 透過 `VerifiedHealthReportBridge`（類似 `InboundPacketBridge` 的 hook）把回報交出去，`mesh/` 不依賴 Firebase。
- `app/build.gradle.kts` 新增 `firebase-firestore`、`firebase-auth`（版本由現有 BoM 決定）。
- CLAUDE.md 架構限制第 5 條同步改寫（ADR-0009）；CLAUDE.md 不進版控，`AGENTS.md` 也寫了同一條。

### 7.2 掛載點

在 `MessageHandler.handleHealthReport` 中，**通過**未驗證 peer 檢查、`HealthReportPayload.decode` 成功、**不是** `ExperimentHandles` 的 Handle 之後，把以下三樣交給 hook：

- 收到時的**原始封包**（含 content tag；`handleTaggedBroadcast` 剝 tag 之前的那一份，需要一路傳下來）
- 解碼後的 `HealthReportPayload`
- 發送者 peerID

即時 flood 與 gossip sync 補送的回報都經過這條路徑，不需區分。自己的封包在 `handleMessage` 開頭就被濾掉，不會進來。

### 7.3 上傳條件

全部成立才上傳：

1. 使用者沒有關閉 gateway（[7.6](#76-設定與同意)）。
2. `FirebaseAuth.getInstance().currentUser != null`。
3. `now - reportTime <= HEALTH_REPORT_RETENTION_MS`（2 小時）。
4. `reportTime` 比本機記錄的「這個 Handle 已上傳過的最新 `reportTime`」更新。

條件 1、2 不成立時直接丟棄，不暫存。條件 3、4 不成立時丟棄。

登出只是暫停：已暫存的回報不清除（本來就只放記憶體、兩小時內過期），同一個帳號再登入時補傳。換成**另一個帳號**登入時暫存清空：`gatewayUid` 代表「這個帳號當時在附近」，前一個帳號在場時收到的回報不能記到新帳號頭上。關閉設定也會清除暫存（7.6）。

### 7.4 有網路／沒網路

- 「有網路」的定義：`ConnectivityManager` 的預設網路具備 `NET_CAPABILITY_INTERNET` 與 `NET_CAPABILITY_VALIDATED`。以 `registerDefaultNetworkCallback` 監聽。
- **有網路**：立即寫入。
- **沒網路**：放進記憶體暫存。每個 Handle 只留 `reportTime` 最新的一份；超過 2 小時的在補傳前剔除；上限比照 `HealthReportSigningKeyCache` 的 1000 筆，滿了剔除 `reportTime` 最舊的。**不寫磁碟**。
- **網路恢復、或使用者登入、或重新開啟 gateway、或一筆即時上傳成功時**：依 7.3 的條件重新檢查暫存，依 `reportTime` 由舊到新逐筆寫入；遇到暫時性錯誤就停，其餘留到下一次。即時上傳成功代表連得上，所以網路一直沒斷、只是某一筆逾時時，暫存也不會卡到斷線再連上。
- 「網路恢復」指從沒網路變成有網路。預設網路的能力每有變動（例如訊號強度）就會再通知一次，那些不算網路事件，不會觸發補傳。
- 暫存的語意與 `GossipSyncManager` 保留的 Health Report 相同（每個發送者最新一份、2 小時）。但暫存由 gateway 自己持有、只收經過 7.2 掛載點的回報，以確保補傳的都通過驗證與實驗 Handle 過濾，也不讓 Firebase 程式碼耦合到 `sync/`。

### 7.5 寫入與去重

- 用 `set`（整份覆寫，不 merge）寫 `mesh_reports/{reporterHandle}`：`schemaVersion` 3，含原樣的 `adminEnvelope`，`uploadedAt` 用 `FieldValue.serverTimestamp()`。
- **成功**：記下該 Handle 的 `reportTime`，從暫存移除。
- **`PERMISSION_DENIED`**：最可能是其他 gateway 已寫入同一份或更新的回報（規則要求嚴格遞增），**視同成功**處理：記下 `reportTime`、從暫存移除。同時記一筆 log，方便排查是否為欄位或規則錯誤。
- **`UNAVAILABLE` 等暫時性錯誤**：留在暫存，等下一次網路事件再試。`PERMISSION_DENIED` 以外的錯誤都算暫時性；寫入 30 秒沒有得到伺服器確認也算（Firestore 的寫入要等伺服器確認才完成，斷線時會一直等下去）。即時上傳失敗的回報同樣進暫存。
- 不先讀再寫，以節省 Spark 方案每天 50,000 次讀取的額度。寫入額度為每天 20,000 次，每次上傳寫一筆。舉著 SOS 或受傷的 Health Report 會由 Reporter 的裝置每 30 分鐘重發（ADR-0012），但重發不改 `reportTime`，7.3 的條件 4 會把它略過，不會多寫一次；寫入量仍取決於使用者送出新回報的次數，加上本機去重，量級在額度之內。
- 「已上傳過的最新 `reportTime`」只放記憶體；service 重啟後重傳一次會被規則拒絕並視同成功，不影響正確性。
- 寫到一半斷線的那一筆可能留在 Firestore SDK 的磁碟佇列裡（ADR-0009 已接受）。

### 7.6 設定與同意

- 新設定「代傳附近的求救與回報」，**預設開啟**。
- 值存在 Kotlin 端的 `MeshServicePreferences`，讓 service 在 Flutter 不存在時也讀得到；透過 `SettingsBridge` 的 `settings_setGatewayEnabled` 與 `settings_getState` 的 `gatewayEnabled` 讓 Flutter 設定畫面讀寫。執行中的 Gateway 以 `observeGatewayEnabled` 跟著變，不必重啟服務。
- **關閉時**不上傳也不暫存，已暫存的回報一併清除；**重新開啟後**，之後收到的回報才代傳。
- 設定畫面的說明要寫明：開啟時，你的帳號會被記錄為代傳者，管理員因此能推得你當時大致在哪一區；代傳只用到極少的數據與電量。
- `PRIVACY_POLICY.md` 新增 gateway 一節：上傳了什麼（他人的 Broadcast Tier、原始封包、ANNOUNCE、代傳者 uid）、誰讀得到（只有 Administrator）、如何關閉。
- 未登入的手機不是 gateway。開關照樣顯示，說明裡寫明代傳需要登入。

### 7.7 `reporter_handles` 登記（Flutter）

- 時機：App 啟動時與登入成功後，只要已登入就 `set` 一次（idempotent）。不等到送出回報，因為最需要這份對應的，正是登記之後就再也沒有網路的人。離線時交給 Firestore 的離線佇列（這是本人的資料，與 Flutter 端其他寫入一致）。
- Handle：`loadOrCreateReporterHandle`（`own_report_cache.dart`）。
- 簽章公鑰：新增一個 bridge 方法，從 Kotlin `EncryptionService.getSigningPublicKey()` 取得。
- 收件公鑰：bridge 方法 `adminNotice_getPublicKey(uid)`（#140）。先取它再取簽章公鑰，這次即使略過，私鑰也已經換成綁定這個 uid 的那一把。兩把公鑰任一把拿不到就整份略過：規則把兩者都列為必填。
- 失敗不提示使用者，下次啟動再試。

## 8. 給管理後台的介面契約

這一節給負責管理後台的組別，**可以單獨閱讀**。完整背景與設計決策見 [ADR-0015](adr/0015-health-report-carries-admin-envelope.md) 與 [ADMIN_ENVELOPE_V1.md](ADMIN_ENVELOPE_V1.md)；領域語彙見 [GLOSSARY.md](../GLOSSARY.md)。

### 8.1 身分與權限

- **登入**：使用 Administrator 帳號。由專案管理者在 Firebase console（或 Admin SDK）建立 `admins/{你的 uid}` 文件（內容不限）。一般帳號與 Verified Rescuer 都讀不到下列 Gateway 資料。
- **讀寫範圍**：
  - 可讀、可刪：`mesh_reports/{handle}`、`mesh_reports/{handle}/task/current`、`reporter_handles/{uid}/installations/{handle}`（含 collection group `installations`）。
  - 可讀、可寫、可刪：`mesh_backfills/{handle}`。
  - 可讀：`health_reports/{uid}`（所有登入帳號皆可讀）。
  - **回填寫入**：可 create／update `health_reports/{uid}` 與 `health_report_sensitive/{uid}`，條件是 `reporterId == 文件 ID`、鍵名符合白名單、文字欄位不超過 UTF-8 位元組上限（見 8.3）。**規則仍不開放 Administrator 讀取 `health_report_sensitive`**——回填用不到，Administrator 要看的 Detail Tier 與 Sensitive Tier 內容都在 `adminEnvelope` 裡（ADR-0005、ADR-0015）。Administrator 也不能刪除這兩份文件。

### 8.2 讀取 `mesh_reports`

經由 mesh 代傳上來的 Health Report，每個 Reporter Handle 一份文件（文件 ID 為小寫 12 碼十六進位），欄位見 [5.2](#52-mesh_reportsreporterhandle)：

- **`schemaVersion`**：目前為 `3`（帶 369 bytes 的 `adminEnvelope`）。舊版 `schemaVersion` 2 沒有 `adminEnvelope`，無法回填，只用於統計與去重。
- **`lat`／`lng`**：Reporter 的精確座標（1e-7 度精度），與 `health_reports` 的 `lat`／`lng` 同一種形式，可直接派人前往（ADR-0008）。`null` 代表 Reporter 未提供位置。
- **需要協助的判斷**：與 App 的 Mutual-aid Task 一致——`sos == true`，或 `status` 為 `輕傷`、`重傷`；`sos == true` 的排最前。
- **時間**：`reportTime` 來自 Reporter 手機的時鐘（精度到秒），可能不準；`uploadedAt` 是伺服器時間。判斷「回報還有效」的時間窗由後台決定，建議同時參考兩者。
- **更新**：同一份文件被更新時，代表同一個 Reporter 發了較新的回報。SOS 撤回或改報「安全」也是一次更新（`sos` 變 `false`）。
- **`gatewayUid`、`senderPeerId`、`rawPacket`、`announcement`**：`rawPacket` 用於回填驗簽（8.5 步驟 4）；其餘供稽核與異常追查，統計時可忽略。

### 8.3 私鑰保管與 Admin Envelope 解密

**私鑰的保管與載入**（比照 Admin Notice，見 [ADMIN_NOTICE_V1.md](ADMIN_NOTICE_V1.md)「金鑰」與 [工具手冊](../tools/admin-envelope/README.md)）：

- 管理端另有一組 **X25519** 解密金鑰，與 Admin Notice 的 Ed25519 簽章金鑰分開。
- 私鑰由 `tools/admin-envelope/admin_envelope_tool.py keygen --key-id <id>` 產生；私鑰檔內容是**一行 64 個小寫十六進位字元**（32 bytes 原始 X25519 私鑰）。
- 私鑰檔由操作者本機保管。每次開啟管理後台時由操作者選檔載入，**只放在該瀏覽器分頁的記憶體裡**，關閉分頁即消失；後台**不得**將私鑰寫進 `localStorage`、`IndexedDB`、Firestore 或任何雲端儲存。
- 換金鑰過渡期需支援同時載入多把私鑰（依 `keyId` 索引，例如 `0x01`、`0x02`），舊私鑰保留到用它加密的 `mesh_reports` 清空為止。
- 加解密請以純 Dart 實作（例如 `package:cryptography`），不要依賴瀏覽器 WebCrypto 對 X25519 的支援程度。

**參考實作與跨語言測試向量**：

- 參考實作（Python）：[`tools/admin-envelope/envelope_format.py`](../tools/admin-envelope/envelope_format.py)
- 跨語言測試向量：[`tools/admin-envelope/test_vectors.json`](../tools/admin-envelope/test_vectors.json)
  - 內含測試金鑰 `keys`（`0x01`、`0x02`）、完整選項代碼表 `options`、8 組正向向量 `vectors`（附每一步中間值 `sharedHex`、`keyHex`、`nonceHex`、`aadHex`、`plaintextHex`、`envelopeHex`，涵蓋完整調查、無調查 SOS、未登入、全空、上限邊界、UTF-8 多位元組截斷、超長 uid、換 `keyId`），以及 8 組反向向量 `negativeVectors`（`no_key`、密文／tag／公鑰竄改、換 Handle、未知 `keyId`、長度錯誤、未知 `formatVersion`，皆附 `expectedOutcome`）。
  - 實作管理後台解密器時，應直接以這份 JSON 跑單元測試驗證完全一致。

**Admin Envelope 線路格式（固定 369 bytes）**：

| offset | 長度 | 欄位 | 說明 |
|---|---|---|---|
| 0 | 1 | `keyId` | `0x00` 表示無金鑰／實驗填充，不解密；`0x01..0xFF` 對應管理端金鑰 |
| 1 | 32 | `ephemeralPublicKey` | 一次性 X25519 公鑰 |
| 33 | 320 | `ciphertext` | AES-256-GCM 密文（明文固定 320 bytes） |
| 353 | 16 | `tag` | AES-256-GCM 驗證標籤 |

**解密步驟**（`reporterHandleBytes` 為 `mesh_reports` 文件 ID 解回的 6 bytes）：

```text
adminPrivate  = 私鑰對照表[keyId]
adminPublic   = X25519 公鑰(adminPrivate)                        # 32 bytes
shared        = X25519(adminPrivate, ephemeralPublicKey)         # 全為 0 或錯誤時視為無效
okm           = HKDF-SHA256(ikm    = shared,
                            salt   = reporterHandleBytes,        # 6 bytes
                            info   = "CARES-ADMIN-ENVELOPE-v1" || keyId || ephemeralPublicKey || adminPublic,
                            length = 44)
key           = okm[0:32]
nonce         = okm[32:44]
aad           = "CARES-ADMIN-ENVELOPE-v1" || keyId || reporterHandleBytes
plaintext     = AES-256-GCM-Decrypt(key, nonce, ciphertext ‖ tag, aad)
```

**明文格式（固定 320 bytes，多位元組整數皆採 big-endian）**：

| 欄位 | bytes | 說明與 UTF-8 上限 |
|---|---|---|
| `formatVersion` | 1 | 必須為 `1`；其他值拒收 |
| `presence` | 1 | bit0：有帳號（`uid` 非空）；bit1：有狀況調查；bit2：有欄位因超長被截斷；bit3–7 必須為 0 |
| `uid` | 1 + ≤ 36 | 1B 長度 + ASCII Firebase uid；須與 `presence` bit0 一致 |
| `name` | 1 + ≤ 18 | 1B 長度 + UTF-8 姓名（上限 18B） |
| `area` | 1 + ≤ 30 | 1B 長度 + UTF-8 居住區域（上限 30B） |
| `injuries` | 2 | uint16 位元圖：bit 0–7 = `minorInjuryOptions`、bit 8–14 = `severeInjuryOptions`、bit 15 必須為 0 |
| `mobility` | 1 | 0 = 未填；1 起依 `mobilityOptions` |
| `location` | 1 | 0 = 未填；1 起依 `locationOptions` |
| `companions` | 1 | uint8（0–255），同住或同行人數 |
| `housing` | 1 | 0 = 未填；1 起依 `housingOptions` |
| `needs` | 2 | uint16 位元圖：bit *i* = `needOptions[i]`；高位未定義位元須為 0 |
| `vulnerable` | 1 | uint8 位元圖：bit *i* = `vulnerableOptions[i]`；高位未定義位元須為 0 |
| `selfVulnerable` | 1 | uint8 位元圖：bit *i* = `selfVulnerableOptions[i]`；高位未定義位元須為 0 |
| `phone` | 1 + ≤ 16 | 1B 長度 + UTF-8 電話（上限 16B） |
| `bloodType` | 1 | 0 = 未填；1 起依 `bloodTypes`（`A 型`、`B 型`、`O 型`、`AB 型`、`不清楚`） |
| `medicalInfo` | 1 + ≤ 60 | 1B 長度 + UTF-8 病史（上限 60B） |
| `emergencyContactName` | 1 + ≤ 18 | 1B 長度 + UTF-8 緊急聯絡人姓名（上限 18B） |
| `emergencyContactPhone` | 1 + ≤ 16 | 1B 長度 + UTF-8 緊急聯絡人電話（上限 16B） |
| `emergencyContactRelation` | 1 + ≤ 12 | 1B 長度 + UTF-8 與緊急聯絡人關係（上限 12B） |
| `notes` | 1 + ≤ 75 | 1B 長度 + UTF-8 狀況調查補充說明（上限 75B） |
| 尾端補 0 | 剩餘 bytes | 補齊至 320 bytes |

各選項清單的精確順序見 [`tools/admin-envelope/test_vectors.json`](../tools/admin-envelope/test_vectors.json) 的 `options`（與 App 的 `HealthSurvey`、`ProfileValidation.bloodTypes` 及 `envelope_format.py` 一致）。**順序是線路格式的一部分**，不得依字面排序或重新編號。`presence` bit1 為 0 時代表這份回報沒有狀況調查（例如純 SOS），調查欄位視為 `null`。

### 8.4 `rawPacket` 簽章驗證方式（`BinaryProtocol`）

回填前必須用 `reporter_handles/{uid}/installations/{handle}.signingPublicKey`（32 bytes Ed25519 公鑰）驗證 `mesh_reports.rawPacket` 的簽章，確認封包確實出自該帳號登記的裝置（`BitchatPacket.toBinaryDataForSigning()`，對應 `BinaryProtocol.kt` 與 `MessagePadding.kt`）：

1. **移除 PKCS#7 padding**：檢查 `rawPacket` 最後 1 byte 的值 `pad`；若 `1 <= pad <= rawPacket.length` 且最後 `pad` 個 bytes 皆等於 `pad`，移除尾端 `pad` bytes 得到未補齊的封包 `frame`（若不符或未補齊則直接使用原位元組）。
2. **解析標頭**（big-endian）：
   - `version`（offset 0，1B：1 或 2）、`type`（offset 1，1B：必須為 `0x30` `HEALTH_REPORT`）、`ttl`（offset 2，1B）、`timestamp`（offset 3..10，8B）、`flags`（offset 11，1B）、`payloadLength`（v1 為 offset 12..13 共 2B；v2 為 offset 12..15 共 4B）。
   - `flags` 位元：`0x01` `HAS_RECIPIENT`、`0x02` `HAS_SIGNATURE`（必須為 1）、`0x04` `IS_COMPRESSED`、`0x08` `HAS_ROUTE`（僅 v2+）、`0x10` `HAS_SEVERITY`。
   - 依序確認長度：標頭（14B 或 16B）+ `senderID`（8B）+ 選用 `recipientID`（8B）+ 選用 `route`（1B 數量 + N×8B）+ 選用 `severity`（1B）+ `payload`（`payloadLength` bytes）+ `signature`（64B）= `frame.length`。
   - 取出尾端 64 bytes 為 `signature`。
3. **重組簽章 preimage**：
   - 取 `unsigned = frame[0 .. frame.length - 64]`（去掉簽章）。
   - 將 `unsigned[2]`（`ttl`）改為 `0x00`。
   - 將 `unsigned[11]`（`flags`）的 `HAS_SIGNATURE` 位元清除（`flags & ~0x02`）。
   - **原樣保留 `IS_COMPRESSED` 旗標與線上的 payload 位元組**（不要重新壓縮）。
   - 依 `MessagePadding` 補齊：計算 `optimalBlockSize(n)` = `[256, 512, 1024, 2048]` 中第一個 `>= n + 16` 的區塊大小（若都小於 `n + 16` 則不補齊，取 `n`）；若 `pad = optimalSize - n` 介於 `1..255`，在尾端補 `pad` 個值為 `pad` 的 byte，得到 `preimage`。（例如有位置的 HEALTH_REPORT：標頭版本 1 的 14 bytes、senderID 8 bytes、content tag 1 byte 加上版本 4 的 payload 390 bytes，未簽章長度為 413 bytes，`413 + 16 = 429 <= 512`，補 99 個 `0x63` 至 512 bytes。現行 App 送出的 Health Report 不帶 `severity`；若封包帶了 `HAS_SEVERITY`，長度多 1 byte，就是 414 bytes、補 98 個 `0x62`。一律依實際長度計算，不要寫死。）
4. **驗簽與一致性核對**：
   - 驗證 `Ed25519.verify(signingPublicKey, preimage, signature)`。
   - 取出封包內解壓縮後的 payload（若 `IS_COMPRESSED` 為 1，先跳過前 2B／v2 為 4B 的原始長度再以 raw DEFLATE 解壓），確認第 1 個 byte 是 content tag `0x01`、其後是版本 `0x04` 的 Health Report payload，且解出的 `reporterHandle`、`status`、`sos`、`lat`、`lng`、`reportTime` 與尾端 369 bytes `adminEnvelope` 與 `mesh_reports` 文件完全一致（防止惡意 Gateway 拿別人的合法 `rawPacket` 混搭竄改後的文件欄位）。任一步失敗即視為 `bad_signature`。

### 8.5 回填流程

Administrator 開著管理後台並載入私鑰後，監聽 `mesh_reports` 中 `schemaVersion == 3` 的文件。對每一份文件**依序執行以下 6 步**（步驟 2–4 任一步失敗都只寫步驟 6 的 `mesh_backfills`，不寫 `health_reports`／`health_report_sensitive`）：

1. **已處理過就跳過**：讀 `mesh_backfills/{handle}`。若存在且其 `reportTime >= mesh_reports.reportTime`，直接跳過。
2. **解密 Admin Envelope**：
   - `adminEnvelope[0] == 0x00` → 記 `outcome: 'no_key'`、`uid: null`（跳至步驟 6）。
   - 找不到對應 `keyId` 的私鑰、長度非 369、X25519／GCM 驗證失敗，或明文解析失敗（`formatVersion != 1`、未定義位元、非法選項代碼或 UTF-8）→ 記 `outcome: 'bad_envelope'`、`uid: null`（跳至步驟 6）。
   - 解密成功但 `uid` 為空（`presence` bit0 == 0）→ 記 `outcome: 'no_account'`、`uid: null`（跳至步驟 6）。
3. **核對 Handle 登記**：讀 `reporter_handles/{uid}/installations/{handle}`。文件不存在 → 記 `outcome: 'unregistered'`、`uid`（跳至步驟 6）。
   - 步驟 3 與步驟 4 缺一不可：Reporter 可以在自己的 Admin Envelope 裡填任何人的 `uid`，只有那個 `uid` 自己曾登記這個 Handle、且由同一把 `signingPublicKey` 簽章的封包，才能寫進他的文件。
4. **驗證 `rawPacket` 簽章**：依 8.4 以該登記文件的 `signingPublicKey` 驗簽並核對 payload 一致性。不通過 → 記 `outcome: 'bad_signature'`、`uid`（跳至步驟 6）。
5. **以 Firestore transaction 回填**：
   - 先在 transaction 內讀 `health_reports/{uid}` 與 `mesh_reports/{handle}/task/current`（Firestore 規定所有 read 必須在 write 之前）。
   - **比較時間**：若 `health_reports/{uid}` 已存在，將其 `reportTime` 字串解析為時間點；若 `health_reports.reportTime >= mesh_reports.reportTime`（含同一秒但後端有毫秒尾數的情況，代表本人已直接上傳），**不寫入** `health_reports` 與 `health_report_sensitive`，記 `outcome: 'backend_newer'`、`uid`（跳至步驟 6）。
   - **決定任務進度（`taskStatus`、`helperId`、`acceptedAt`、`doneAt`）**：依 App 的 `reportResetsTask` 規則（`flutter_ui/lib/services/sos.dart`）判斷是否重置任務：
     ```text
     existingStatus      = existing?.status
     existingDescription = existing?.description
     existingTaskStatus  = existing?.taskStatus ?? 'waiting'
     reset = (existing == null)
          || (existingStatus != status)
          || (existingDescription != description)
          || (sos && existingTaskStatus == 'done')
     ```
     - 若 `reset == true`：若 `mesh_reports/{handle}/task/current` 存在且其 `reportTime` 與這份 `mesh_reports.reportTime` 相同（比到秒），帶入它的 `taskStatus`、`helperId`、`acceptedAt`、`doneAt`（後兩者缺席時寫 `null`：#176 之前的 App 寫的 `task/current` 沒有這兩個欄位）；否則設為 `taskStatus: 'waiting'`、`helperId: null`、`acceptedAt: null`、`doneAt: null`。
     - 若 `reset == false`：保留 `existing.taskStatus`（缺席時 `'waiting'`）、`existing.helperId`、`existing.acceptedAt`、`existing.doneAt`（後三者缺席時 `null`）。
     - 回填只在當下讀一次 `task/current`，之後才送到的進度不必重新回填：Rescuer 自己的 App 在互助任務清單上把後端那筆與 BLE 那筆合併時，若後端落後於自己的進度，會以自己的身分補寫 `health_reports`（[ADMIN_ENVELOPE_V1.md](ADMIN_ENVELOPE_V1.md) 第 11.1 節，#176）。
   - **整份覆寫 `health_reports/{uid}`**（不要 merge，規則檢查整份文件）：
     | 欄位 | 值與格式 |
     |---|---|
     | `id` | 新產生的 UUID v4 字串 |
     | `reporterId` | `uid`（必須與文件 ID 相同） |
     | `name` | 解出的 `name`（UTF-8 ≤ 18B） |
     | `area` | 解出的 `area`（空字串寫 `null`；UTF-8 ≤ 30B） |
     | `status` | 經步驟 4 驗證的 `status`（`安全`／`輕傷`／`重傷`／`未宣告`） |
     | `sos` | 經步驟 4 驗證的 `sos`（`bool`） |
     | `lat`、`lng` | 經步驟 4 驗證的精確座標（`number` 或 `null`，1e-7 度精度） |
     | `reportTime` | **精度到秒的 ISO-8601 UTC 字串**，例：`2026-11-23T08:00:00Z`（App 依此與 BLE 回報在 ADR-0010 合併成一筆） |
     | `description` | 勾選的傷勢依表單順序（**`severeInjuryOptions` bit 8–14 在前、`minorInjuryOptions` bit 0–7 在後**，各自依代碼表順序）以 `「、」`（U+3001）連接；無狀況調查或未勾選傷勢時為 `null`。（注意：`envelope_format.py` 的 `decode_plaintext` 先列輕傷再列重傷，組 `description` 時須把重傷排前面。） |
     | `survey` | 有狀況調查（`presence` bit1 == 1）時為 `{ mobility, location, companions, housing, needs }`（5 個 Detail Tier 鍵）；無狀況調查時為 `null` |
     | `taskStatus` | 依上述規則決定（`'waiting'`／`'accepted'`／`'done'`） |
     | `helperId` | 依上述規則決定（`string` 或 `null`） |
     | `acceptedAt` | 依上述規則決定（Timestamp 或 `null`）：Helper 按下「接受」的時間（#176） |
     | `doneAt` | 依上述規則決定（Timestamp 或 `null`）：Helper 按下「完成」的時間（#176） |
   - **同一 transaction 整份覆寫 `health_report_sensitive/{uid}`**（不要 merge；規則不允許 Administrator 讀這份文件，直接寫即可）：
     | 欄位 | 值與格式 |
     |---|---|
     | `reporterId` | `uid`（必須與文件 ID 相同） |
     | `phone` | 解出的 `phone`（空字串寫 `null`；UTF-8 ≤ 16B） |
     | `bloodType` | 解出的血型選項文字（`A 型`、`B 型`、`O 型`、`AB 型`、`不清楚`）或 `null` |
     | `medicalInfo` | 解出的 `medicalInfo`（空字串寫 `null`；UTF-8 ≤ 60B） |
     | `emergencyContactName` | 解出的 `emergencyContactName`（空字串寫 `null`；UTF-8 ≤ 18B） |
     | `emergencyContactPhone` | 解出的 `emergencyContactPhone`（空字串寫 `null`；UTF-8 ≤ 16B） |
     | `emergencyContactRelation` | 解出的 `emergencyContactRelation`（空字串寫 `null`；UTF-8 ≤ 12B） |
     | `surveySensitive` | 有狀況調查（`presence` bit1 == 1）時為 `{ vulnerable, selfVulnerable, notes }`（`notes` 空白寫 `null`、UTF-8 ≤ 75B）；無狀況調查時為 `null` |
6. **寫入 `mesh_backfills/{handle}`**（步驟 5 成功時可放進同一個 transaction，其餘結果直接 `set`）：
   - 固定 5 個欄位：`reportTime`（`mesh_reports.reportTime` 的 Timestamp）、`outcome`、`uid`（`string` 或 `null`）、`processedAt`（`FieldValue.serverTimestamp()`）、`processedBy`（目前 Administrator 的 `uid`）。

**`mesh_backfills.outcome` 的各種值**：

| `outcome` | 意義 | `uid` |
|---|---|---|
| `backfilled` | 驗證通過並已寫回 `health_reports` 與 `health_report_sensitive` | 解出的 uid |
| `backend_newer` | 驗證通過，但後端既有 `health_reports/{uid}` 的 `reportTime` 較新或相同，未覆寫 | 解出的 uid |
| `no_key` | `adminEnvelope` 的 `keyId` 為 `0x00`（開發版或實驗發送器），未解密 | `null` |
| `no_account` | 解密成功，但 Reporter 未登入或 uid 超過 36 bytes（`presence` bit0 == 0） | `null` |
| `unregistered` | 解密成功且有 uid，但 `reporter_handles/{uid}/installations/{handle}` 不存在 | 解出的 uid |
| `bad_signature` | `rawPacket` 簽章不符登記的 `signingPublicKey`、格式非法或 payload 與文件不符 | 解出的 uid |
| `bad_envelope` | `adminEnvelope` 長度錯誤、找不到對應 `keyId` 私鑰、GCM 驗證失敗或明文格式不合法 | `null` |

### 8.6 與 `health_reports` 去重

同一個人可能同時出現在 `health_reports/{uid}` 與 `mesh_reports/{handle}`：

- **`schemaVersion` 3（有 Admin Envelope）**：**改以解出的 `uid` 為準**。已回填（`backfilled` 或 `backend_newer`）的回報直接以 `health_reports/{uid}` 為單一來源；未回填（如 `unregistered`）時仍以 `uid` 與 `health_reports` 對應，取時間較新的一份。
- **`schemaVersion` 2 舊文件（或 `no_key`／`no_account`／`bad_envelope` 等未解出 `uid` 的文件）**：沿用 `installations` collection group 查詢（`where reporterHandle == handle`，需於 console 建立 `installations.reporterHandle` 的 collection group 單一欄位索引），從路徑上層取出 `uid`。多個 `uid` 宣稱同一個 Handle 時以 `registeredAt` 最新且 `signingPublicKey` 與 `rawPacket` 相符者為準；都找不到時當作匿名回報計算。
- **Reporter 連回網路會自己上傳**：回填之後，Reporter 連回網路時照常寫入同一份 `health_reports/{uid}` 與 `health_report_sensitive/{uid}`，內容與回填相同，`reportTime` 多了毫秒。這筆寫入要重置任務進度時（離線送出當下依 `reportResetsTask` 決定），規則因為後端已是同一份回報（`reportTime` 比到秒）而整筆擋下，回填之後 Rescuer 的進度不會被蓋回 `waiting`（ADMIN_ENVELOPE_V1.md 第 9.4 節）。本人的寫入若先到，回填時記為 `backend_newer`（8.5 步驟 5）。兩種順序都不會多出文件。
- **回填閘門**：回填的寫入都要在專案管理者開出的 `admin_deployment_policies/production-envelope` 範圍內（一位 Administrator、一位 Reporter 與他的 Handle、最長 60 分鐘），規則見 ADMIN_ENVELOPE_V1.md 第 9.4 節。
- 比較兩份回報時間時，`health_reports.reportTime` 是 ISO-8601 字串、`mesh_reports.reportTime` 是 Timestamp，先轉成 UTC 時間點再比。兩邊的 `lat`／`lng`（四捨五入到 1e-7 度）、`reportTime`（比到秒）、`status` 與 `sos` 都相同時，是同一份 Health Report，App 的 Mutual-aid Task 也這樣合併（ADR-0010）。

### 8.7 信任程度、刪除與計數限制

- **信任程度**：`mesh_reports` 本身仍**未經伺服器驗簽**，任何登入帳號都能寫入假資料或用「安全」蓋掉真的 SOS，異常時可用 `gatewayUid` 追查寫入者。回填流程透過步驟 3–4 的登記核對與 Ed25519 驗簽，確保未簽章或冒充他人 `uid` 的資料寫不進 `health_reports` 與 `health_report_sensitive`。
- **刪除**：App 不會刪除任何 `mesh_reports`、`task/current` 或 `mesh_backfills`。災害結束後由 Administrator 清空 `mesh_reports` 與 `task/current`（規則只允許 Administrator 刪除）；`mesh_backfills` 是稽核紀錄，規則不讓任何客戶端刪除，要由專案管理者在 console 清除。
- **計數限制**：一個 Handle 代表一次 App 安裝，不是一個人。共用手機的人會算成一人，沒有手機的人不會出現，重裝 App 的人會算成兩人。座標是精確位置，可直接對應到村里與收容所。沒有 Administrator 開著後台時不會回填：整段期間都沒有網路的 Reporter，網路上的 Rescuer 要等到有人處理（ADR-0015）；Reporter 連回網路後會自己上傳。

## 9. 已知限制

| 限制 | 影響 | 日後處理方式 |
|---|---|---|
| 伺服器端不驗簽 | 任何人可寫假的 `mesh_reports` 或用「安全」蓋掉真的 SOS；回填會在後台驗簽擋下冒充寫入 `health_reports`，但擋不住假的 `mesh_reports` | 伺服器端驗簽（需 Blaze 方案／Cloud Functions，ADR-0009） |
| 回填要有 Administrator 開著後台 | 整段期間都沒有網路的 Reporter，網路上的 Rescuer 要等管理後台回填才看得到；本人連回網路就自己上傳 | 伺服器端處理（需 Blaze 方案，ADR-0015） |
| 私鑰外洩 | 所有仍在手機暫存或 `mesh_reports` 裡、用該私鑰加密的 Admin Envelope 都解得開，沒有前向保密 | 換 `keyId` 發新版 App、災後清空 `mesh_reports`（ADR-0015） |
| Administrator 在回填閘門內能寫那位 Reporter 的 `health_reports`／`health_report_sensitive` | 規則無法確認寫入內容確實來自 Admin Envelope；閘門把範圍限制在專案管理者開出的一位 Reporter、一個 Handle、最長 60 分鐘，`mesh_backfills` 不能刪；每位 Reporter 都要另開一次閘門 | 伺服器端回填（ADR-0015） |
| 未登記 Handle 的 Reporter 無法回填 | 後台記為 `unregistered`；本人連回網路時會自己上傳（ADMIN_ENVELOPE_V1.md 第 7.3 節） | — |
| 頻寬約加倍 | 每份 Health Report 補齊後從 256 變 512 bytes | 由實驗量測（ADR-0015） |
| 既有的長資料被截斷 | 超過 UTF-8 上限的個人檔案／補充說明在字元邊界截斷後寫進 mesh 與後端 | 使用者編輯個人檔案時縮短（ADR-0015） |
| 離線時接下同一筆 mesh 任務 | 兩位 Rescuer 都在離線時寫 `task/current`，後到者被規則擋下 | — |
| mesh 任務進度靠 Rescuer 的 App 補寫（#176） | 回填之後才送到的進度、Reporter 的寫入先到而回填記為 `backend_newer` 時的進度，要等 Rescuer 登入並打開互助任務清單、收到後端那筆時才補寫；回報時間超過 7 天、或 Rescuer 登出、緊急清除、重裝 App 時，本機進度就沒了，`health_reports` 停在 `waiting`，進度只留在 `task/current` | 伺服器端處理（需 Blaze 方案） |
| 任務時間是手機的時鐘 | `acceptedAt`／`doneAt` 只限制不晚於伺服器時間加 10 分鐘；時鐘不準的手機寫進來的時間可能早很多 | — |
| Handle 冒領 | 攻擊者把聽到的 Handle 登記在自己 uid 底下（回填驗簽會擋下冒領者拿假資料寫進他人文件） | 比對 `signingPublicKey`；長期改用自我認證的 Reporter Handle（ADR-0006） |
| 管理員可推得 gateway 的大略位置 | 即時 flood 收到的回報，`gatewayUid` 代表該帳號當時在附近 | 預設開啟、可關閉、隱私政策揭露 |
| 寫到一半斷線的那一筆會落在磁碟佇列 | 短暫違反「只放記憶體」。逾時的那一筆之後再補傳，SDK 佇列裡就有同一份文件的兩次寫入；先到的生效，後到的被規則拒絕 | 若不可接受，改用 REST 寫入（ADR-0009 Considered Options） |
| Gateway 跟著前景服務 | 使用者關閉「背景執行」時前景服務不會啟動，mesh 只在 App 畫面裡跑，這時沒有 Gateway；設定頁的開關仍顯示開啟 | 若要在畫面裡也代傳，改由 mesh 啟動處建立 Gateway |
| `gatewayUid` 只記錄第一個成功寫入的 gateway | 看不出有幾支 gateway 收到同一份 | 改為每支 gateway 各寫一筆子文件，寫入量會乘上 gateway 數 |
| 2 小時內沒遇到 Gateway 的回報上傳不了 | 成立中的 SOS 雖然持續重發（ADR-0012），`reportTime` 卻不變；超過 2 小時後才被 Gateway 收到，就被 7.3 的條件 3 與規則的 2 小時 10 分鐘下限擋掉 | 同時改條件 3 與 `mesh_reports` 規則，另議（ADR-0012） |
| 同一秒內的兩份回報，後者會被拒 | 極少見 | — |
| 只有已登入的手機能當 gateway | 覆蓋率取決於有多少人登入 | — |

## 10. 測試與驗收

**Kotlin 單元測試**

- 版本 4 的編解碼向量（含負座標、有／無位置與 369 bytes `adminEnvelope`）；版本 1、2、3、長度與 flags 不符、座標超出範圍都被拒收。
- 掛載點：交給 hook 的是含 content tag 的原始封包；未驗證 peer、解碼失敗、實驗 Handle 都不會交出。
- `MeshGateway`（以假的上傳介面測試）：
  - 7.3 的每一個條件各自擋得住。
  - 離線暫存：每個 Handle 只留最新一份、超過 2 小時剔除、上限剔除最舊的。
  - 網路恢復時補傳。
  - 成功與 `PERMISSION_DENIED` 都會記下 `reportTime` 並移出暫存；暫時性錯誤保留在暫存。
  - 關閉設定或登出時不上傳、不暫存。
  - `FirestoreMeshReportUploader` 只寫 `mesh_reports`（`schemaVersion` 3、含原樣 `adminEnvelope`）。

**Python 工具與向量測試**（`tools/admin-envelope/`）

- `envelope_format` 編解碼、UTF-8 字元邊界截斷、X25519／HKDF／AES-256-GCM 加解密、`test_vectors.json` 全數正向與反向向量，以及 `admin_envelope_tool.py keygen`。

**Dart 測試**

- `ble_packet_decoder` 的版本 4 向量，與 Kotlin 共用。
- `reporter_handles` 登記：只在已登入時寫入，欄位正確。
- 互助任務合併：依第 8.5 節契約格式回填寫入的 `health_reports`（含 `reportTime` 到秒與帶入的 `task/current` 進度），與對應的 BLE 回報在互助任務清單上合併成一筆，並顯示帶入的 `taskStatus`／`helperId`。
- BLE 任務進度寫入 `mesh_reports/{handle}/task/current`，帶按下的時間。
- 合併時補寫（#176）：回填先於 Rescuer 連網、Reporter 的寫入後到、Reporter 的寫入先到三種順序，`health_reports` 都寫成 Rescuer 的進度與按下的時間；後端已由別人接下時不覆蓋並提示；App 重開後本機進度仍在並照樣補寫。

**規則測試**（`firestore-tests/rules.test.mjs`）

- `admins`：本人可讀自己，客戶端不可寫。
- `mesh_reports`：
  - 只有 Administrator 能讀、能刪。
  - 登入者可建立格式正確的文件；`gatewayUid` 不是自己時被擋。
  - 多餘欄位、`status` 非法、`安全` 帶 SOS、`未宣告` 不帶 SOS、只有一個座標或座標超出範圍、`schemaVersion` 不是 3、`adminEnvelope` 長度不是 369、`reportTime` 太新或太舊，都被擋。
  - update 時 `reportTime` 沒有嚴格遞增被擋。
- `mesh_reports/{handle}/task/current`：只有 Administrator 能讀能刪；狀態機、冒名、搶別人進行中的任務都被擋；`acceptedAt`／`doneAt` 晚於伺服器時間加 10 分鐘、`doneAt` 早於 `acceptedAt`、完成時改動 `acceptedAt`、放棄時沒清掉時間都被擋。
- `health_reports`／`health_report_sensitive`（回填與上限）：
  - Administrator 以合法欄位 create／update 兩份文件允許；`reporterId` 與文件 ID 不符、夾帶非法欄位或超過 UTF-8 長度上限皆被擋。
  - 非 Administrator 寫別人的文件被擋；Administrator 仍讀不到 `health_report_sensitive`，也不能刪除兩份文件。
- `mesh_backfills`：只有 Administrator 能讀寫與刪除；欄位、Handle 格式、`outcome` 合法值、`uid` 型別、`processedAt` 與 `processedBy` 皆受規則驗證。
- `reporter_handles`：只有本人能寫自己 uid 底下的文件；Administrator 與本人可讀，其他人不可讀；`signingPublicKey` 與 `noticePublicKey` 長度不對被擋；Administrator 能以 collection group 查詢 `installations`，其他人不能。

**實機驗收**（A 無網路的 Reporter、B 無網路的 relay／Rescuer、C 有網路的 Gateway、D 有網路但不在 mesh 範圍內的 Rescuer、管理後台）

1. A 填表送出或舉起 SOS → 一分鐘內出現 `mesh_reports/{A 的 Handle}`（`schemaVersion` 3、含 `adminEnvelope`），`gatewayUid` 是 C。
2. A 撤回 SOS → 同一份 `mesh_reports` 更新為 `sos == false`。
3. C 開飛航模式時收到 A 的回報 → C 關閉飛航模式後補傳；C 關閉 gateway 設定 → 不再上傳；C 滑掉 App 畫面（service 仍在）→ 仍會上傳。
4. 用非 Administrator 帳號讀 `mesh_reports`、`task/current`、`mesh_backfills` → 皆被拒。
5. A 曾在有網路時登入 → `reporter_handles/{A 的 uid}/installations/{A 的 Handle}` 存在。
6. B 在 mesh 上接下 A 的任務 → `mesh_reports/{A 的 Handle}/task/current` 出現。
7. 管理後台處理後 → `health_reports/{A 的 uid}`（含帶入的 `taskStatus`／`helperId`／`acceptedAt`／`doneAt`）、`health_report_sensitive/{A 的 uid}` 與 `mesh_backfills/{A 的 Handle}`（`outcome: 'backfilled'`）出現；D 的互助任務清單看得到 A，B 的清單上後端與 BLE 合併成一筆。
8. A 連回網路 → 照常上傳，覆蓋同一份 `health_reports/{A 的 uid}`；D 的清單上 A 仍只有一筆。
9. B 離線時在 mesh 上接下並完成 A 的任務，管理後台在 B 連回網路前回填 → `health_reports` 停在 `waiting`；B 連回網路、打開互助任務清單後，`health_reports` 變成 B 完成，`acceptedAt`／`doneAt` 是 B 按下的時間（#176）。

## 11. 實作順序

建議拆成四個 PR，依序合併：

1. **geohash 精度 6**：Kotlin、Dart、權威向量。這個 PR 本身就讓所有裝置必須一起更新。之後 ADR-0008 改為精確座標（#150），見第 3 節。
2. **Firestore 規則**：`admins`、`mesh_reports`、`reporter_handles`，以及規則測試。
3. **`reporter_handles` 登記**：Flutter 端與取得簽章公鑰的 bridge 方法。
4. **Kotlin gateway**：`MeshGateway`、掛載點、設定開關、Firebase 依賴、`PRIVACY_POLICY.md`、CLAUDE.md 第 5 條。

PR 2 合併後，就可以通知管理後台那組依第 8 節開工。
