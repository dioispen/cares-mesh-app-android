# Mesh Gateway 規格

> 狀態：已實作（#108–#113），待實機驗收（第 10 節）。實作與草案不同之處已併入本文。
> 決策紀錄：[ADR-0008](adr/0008-broadcast-tier-carries-precise-location.md)（Broadcast Tier 帶精確座標，取代 geohash-6）、[ADR-0009](adr/0009-gateway-uploads-broadcast-tier-from-kotlin.md)（Gateway 由 Kotlin 寫 Firestore）、[ADR-0015](adr/0015-health-report-carries-admin-envelope.md)（Health Report 帶 Admin Envelope、`schemaVersion` 3 與上傳收據）。
> 前提：ADR-0003（分層揭露）、ADR-0004（SOS 是 Health Report 上的標記，實作見 #105，須先合併）、ADR-0005（Detail／Sensitive Tier）、ADR-0006（驗簽 key 快取）。
> 領域語彙見 [GLOSSARY.md](../GLOSSARY.md)；本文新增 **Gateway** 與 **Administrator**。
> 規劃中的變更：[ADR-0015](adr/0015-health-report-carries-admin-envelope.md) 與 [ADMIN_ENVELOPE_V1.md](ADMIN_ENVELOPE_V1.md)（管理後台回填與本人不補送）後續還會改動第 8、9、10 節。本文描述的是目前已實作的行為，對應的 PR 合併時再改寫。

## 1. 目標與範圍

**目標**：整段期間都沒有網路的 Reporter，其 Health Report（Broadcast Tier 與原樣的 Admin Envelope）經 mesh 到達任何一支已登入、有網路的手機後，由 Gateway 寫進 Firestore（`mesh_reports` 與 `mesh_report_receipts`），讓管理後台能以**村里、收容避難所的層級**統計各區有多少人需要協助、解開 Admin Envelope 辨識 Reporter，並派人前往個別的 Reporter（ADR-0008、ADR-0015）。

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
  ├─ 有網路 ──► batch：set mesh_reports/{reporterHandle}（含 adminEnvelope）
  │                    ＋ set mesh_report_receipts/{reporterHandle}
  └─ 沒網路 ──► 記憶體暫存（每個 Handle 最新一份，≤ 2 小時）── 網路恢復 ──► batch set

Reporter（曾經有網路、已登入）
  └─ App 啟動 ──► set reporter_handles/{uid}/installations/{reporterHandle}

管理後台（Administrator）
  └─ 讀 mesh_reports、reporter_handles、health_reports，統計與去重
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
- **Administrator**：`admins/{uid}` 文件存在的帳號，只能由 Firebase console 或 Admin SDK 授予。讀得到 `mesh_reports` 與 `reporter_handles`。與 Verified Rescuer 是兩個獨立的角色。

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

- `rawPacket` 與 `announcement` 是日後驗簽的材料（ADR-0009），現在沒有人驗。`rawPacket` 必須是**收到時的編碼**，而不是 `MessageHandler` 剝掉 content tag 之後的版本。重新編碼時要保留收到時的壓縮狀態（見 `BinaryProtocol` 對 preimage 的說明）。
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

### 5.4 `mesh_report_receipts/{reporterHandle}`

Gateway 寫入 `mesh_reports/{handle}` 時在同一個 batch 留下的收據，讓沒有網路的 Reporter 連回網路後知道已經有人代傳、不必補送（[ADMIN_ENVELOPE_V1.md](ADMIN_ENVELOPE_V1.md) 第 7.4、9.2 節）。

刻意**不放 `gatewayUid`**：讀得到這份文件的人，只要冒領了 Handle 就能讀，不能讓他因此知道哪些帳號曾在那位 Reporter 附近（ADR-0015）。

| 欄位 | 型別 | 說明 |
|---|---|---|
| `reporterHandle` | string | 與文件 ID 相同 |
| `reportTime` | timestamp | 與同一個 batch 寫入的 `mesh_reports/{handle}.reportTime` 相同 |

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
}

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

`mesh_report_receipts/{handle}`：

- 讀：Administrator，或已於 `reporter_handles/{自己的 uid}/installations/{handle}` 登記該 Handle 的本人。
- 寫（create／update）：任何登入帳號，鍵恰好是 `reporterHandle` 與 `reportTime`（不含 `gatewayUid`），`handle` 符合 `^[0-9a-f]{12}$` 且等於 `reporterHandle`，且 `reportTime` 等於同一個 batch 寫入後的 `mesh_reports/{handle}.reportTime`（以 `getAfter` 檢查）。因為 `mesh_reports` 只能往新的方向更新，收據也就只會往前走。
- 刪：只有 Administrator。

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

- 用一個 `WriteBatch` 同時 `set`（整份覆寫，不 merge）兩份文件：`mesh_reports/{reporterHandle}`（`schemaVersion` 3，含原樣的 `adminEnvelope`，`uploadedAt` 用 `FieldValue.serverTimestamp()`）與 `mesh_report_receipts/{reporterHandle}`（`reporterHandle` 與相同的 `reportTime`）。兩筆一起成功或一起失敗。
- **成功**：記下該 Handle 的 `reportTime`，從暫存移除。
- **`PERMISSION_DENIED`**：最可能是其他 gateway 已寫入同一份或更新的回報（規則要求嚴格遞增），**視同成功**處理：記下 `reportTime`、從暫存移除。同時記一筆 log，方便排查是否為欄位或規則錯誤。
- **`UNAVAILABLE` 等暫時性錯誤**：留在暫存，等下一次網路事件再試。`PERMISSION_DENIED` 以外的錯誤都算暫時性；寫入 30 秒沒有得到伺服器確認也算（Firestore 的寫入要等伺服器確認才完成，斷線時會一直等下去）。即時上傳失敗的回報同樣進暫存。
- 不先讀再寫，以節省 Spark 方案每天 50,000 次讀取的額度。寫入額度為每天 20,000 次；每次上傳是一個含兩筆寫入的 batch（`mesh_reports` 與收據）。舉著 SOS 或受傷的 Health Report 會由 Reporter 的裝置每 30 分鐘重發（ADR-0012），但重發不改 `reportTime`，7.3 的條件 4 會把它略過，不會多寫一次；寫入量仍取決於使用者送出新回報的次數，加上本機去重，量級在額度之內。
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

這一節給負責管理後台的組別，可以單獨閱讀。

**登入**：使用 Administrator 帳號。由專案管理者在 Firebase console 建立 `admins/{你的 uid}` 文件（內容不限）。一般帳號、Verified Rescuer 都讀不到以下資料。

**`mesh_reports`**：經由 mesh 代傳上來的回報，每個 Reporter Handle 一份，欄位見 [5.2](#52-mesh_reportsreporterhandle)。

- 這些 Reporter **在上傳當時沒有自己連上網路**，所以沒有姓名、電話。
- `lat`／`lng` 是 Reporter 的精確座標，與 `health_reports` 的 `lat`／`lng` 同一種形式，可以直接派人前往（ADR-0008）。null 代表 Reporter 沒有提供位置。
- 「需要協助」的判斷與 App 的互助任務一致：`sos == true`，或 `status` 為 `輕傷`、`重傷`。`sos == true` 的優先。
- `reportTime` 來自 Reporter 手機的時鐘，可能不準；`uploadedAt` 是伺服器時間。判斷「回報還有效」的時間窗由後台決定，建議同時參考兩者。
- 同一份文件被更新時，代表同一個 Reporter 發了新回報。SOS 撤回或改報「安全」也是一次更新（`sos` 變 false）。
- `gatewayUid`、`senderPeerId`、`rawPacket`、`announcement` 是稽核與日後驗簽用的，統計時可以忽略。

**與 `health_reports` 去重**：同一個人可能同時在 `health_reports/{uid}`（本人上傳，Detail Tier）與 `mesh_reports/{handle}`（他人代傳）出現。

1. 以 collection group 查詢 `installations` 中 `reporterHandle == handle` 的文件，路徑上層就是 uid。這需要在 console 為 `installations.reporterHandle` 建立 collection group 範圍的單一欄位索引。
2. 若有多個 uid 宣稱同一個 Handle，以 `registeredAt` 最新的為準；若其中一份的 `signingPublicKey` 與 `mesh_reports` 原始封包的簽章 key 不符，那一份是冒領（見第 9 節）。
3. 找到 uid 後，兩份回報取時間較新的那一份。`health_reports.reportTime` 是 ISO-8601 字串，`mesh_reports.reportTime` 是 timestamp，比較前先轉換。
   - 兩邊的 `lat`／`lng`（四捨五入到 1e-7 度）、`reportTime`（比到秒）、`status` 與 `sos` 都相同時，是同一份 Health Report，App 的互助任務也這樣合併（ADR-0010）。
4. 找不到 uid 的 Handle，代表 Reporter 從未在有網路時登入過，只能當作一個匿名的人計算。

**信任程度**：這些資料**沒有經過伺服器驗證**。任何登入帳號都能直接寫 `mesh_reports`，包括偽造 SOS，或用真實 Handle 寫一份「安全」蓋掉真的 SOS。異常時可以用 `gatewayUid` 追查寫入者。

**刪除**：App 不會刪除任何 `mesh_reports`。災害結束後由 Administrator 清空，規則只允許 Administrator 刪除。

**計數的限制**：一個 Handle 代表一次 App 安裝，不是一個人。共用手機的人會算成一人，沒有手機的人不會出現，重裝 App 的人會算成兩人。座標是精確位置，可以直接對應到村里與收容所。

## 9. 已知限制

| 限制 | 影響 | 日後處理方式 |
|---|---|---|
| 伺服器端不驗簽 | 偽造回報、用「安全」蓋掉真的 SOS | 用 `rawPacket`、`announcement` 在後台或 Functions 驗簽 |
| Handle 冒領 | 攻擊者把聽到的 Handle 登記在自己 uid 底下 | 比對 `signingPublicKey`；長期改用自我認證的 Reporter Handle（ADR-0006） |
| 管理員可推得 gateway 的大略位置 | 即時 flood 收到的回報，`gatewayUid` 代表該帳號當時在附近 | 預設開啟、可關閉、隱私政策揭露 |
| 寫到一半斷線的那一筆會落在磁碟佇列 | 短暫違反「只放記憶體」。逾時的那一筆之後再補傳，SDK 佇列裡就有同一份文件的兩次寫入；先到的生效，後到的被規則拒絕 | 若不可接受，改用 REST 寫入（ADR-0009 Considered Options） |
| Gateway 跟著前景服務 | 使用者關閉「背景執行」時前景服務不會啟動，mesh 只在 App 畫面裡跑，這時沒有 Gateway；設定頁的開關仍顯示開啟 | 若要在畫面裡也代傳，改由 mesh 啟動處建立 Gateway |
| `gatewayUid` 只記錄第一個成功寫入的 gateway | 看不出有幾支 gateway 收到同一份 | 改為每支 gateway 各寫一筆子文件，寫入量會乘上 gateway 數 |
| 2 小時內沒遇到 Gateway 的回報上傳不了 | 成立中的 SOS 雖然持續重發（ADR-0012），`reportTime` 卻不變；超過 2 小時後才被 Gateway 收到，就被 7.3 的條件 3 與規則的 2 小時 10 分鐘下限擋掉 | 同時改條件 3 與 `mesh_reports` 規則，另議（ADR-0012） |
| 同一秒內的兩份回報，後者會被拒 | 極少見 | — |
| 只有已登入的手機能當 gateway | 覆蓋率取決於有多少人登入 | — |

## 10. 測試與驗收

**Kotlin 單元測試**

- 版本 3 的編解碼向量（含負座標）；版本 1、2 的 geohash 回報、長度與 flags 不符、座標超出範圍都被拒收。
- 掛載點：交給 hook 的是含 content tag 的原始封包；未驗證 peer、解碼失敗、實驗 Handle 都不會交出。
- `MeshGateway`（以假的上傳介面測試）：
  - 7.3 的每一個條件各自擋得住。
  - 離線暫存：每個 Handle 只留最新一份、超過 2 小時剔除、上限剔除最舊的。
  - 網路恢復時補傳。
  - 成功與 `PERMISSION_DENIED` 都會記下 `reportTime` 並移出暫存；暫時性錯誤保留在暫存。
  - 關閉設定或登出時不上傳、不暫存。

**Dart 測試**

- `ble_packet_decoder` 的版本 3 向量，與 Kotlin 共用。
- `reporter_handles` 登記：只在已登入時寫入，欄位正確。

**規則測試**（`firestore-tests/rules.test.mjs`）

- `admins`：本人可讀自己，客戶端不可寫。
- `mesh_reports`：
  - 只有 Administrator 能讀、能刪。
  - 登入者可建立格式正確的文件；`gatewayUid` 不是自己時被擋。
  - 多餘欄位、`status` 非法、`安全` 帶 SOS、`未宣告` 不帶 SOS、只有一個座標或座標超出範圍、`schemaVersion` 不是 2、`reportTime` 太新或太舊，都被擋。
  - update 時 `reportTime` 沒有嚴格遞增被擋。
- `reporter_handles`：只有本人能寫自己 uid 底下的文件；Administrator 與本人可讀，其他人不可讀；`signingPublicKey` 長度不對被擋；Administrator 能以 collection group 查詢 `installations`，其他人不能。

**實機驗收**（三支手機：A 無網路的 Reporter、B 無網路的 relay、C 有網路的 gateway）

1. A 舉起 SOS → 一分鐘內出現 `mesh_reports/{A 的 Handle}`，`sos == true`，`gatewayUid` 是 C。
2. A 撤回 SOS → 同一份文件更新為 `sos == false`。
3. C 開飛航模式時收到 A 的回報 → C 關閉飛航模式後補傳。
4. C 關閉 gateway 設定 → 不再上傳。
5. C 滑掉 App 畫面（service 仍在）→ 仍會上傳。
6. 用非 Administrator 帳號讀 `mesh_reports` → 被拒。
7. A 曾在有網路時登入 → `reporter_handles/{A 的 uid}/installations/{A 的 Handle}` 存在。

## 11. 實作順序

建議拆成四個 PR，依序合併：

1. **geohash 精度 6**：Kotlin、Dart、權威向量。這個 PR 本身就讓所有裝置必須一起更新。之後 ADR-0008 改為精確座標（#150），見第 3 節。
2. **Firestore 規則**：`admins`、`mesh_reports`、`reporter_handles`，以及規則測試。
3. **`reporter_handles` 登記**：Flutter 端與取得簽章公鑰的 bridge 方法。
4. **Kotlin gateway**：`MeshGateway`、掛載點、設定開關、Firebase 依賴、`PRIVACY_POLICY.md`、CLAUDE.md 第 5 條。

PR 2 合併後，就可以通知管理後台那組依第 8 節開工。
