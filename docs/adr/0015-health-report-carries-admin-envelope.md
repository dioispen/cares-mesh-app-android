# Health Report 帶一份只有 Administrator 解得開的 Admin Envelope

Gateway 只代傳 Broadcast Tier（ADR-0009）。管理後台要知道一份 `mesh_reports` 是誰，只能查 `reporter_handles`：這份對照表可以被冒領（MESH_GATEWAY.md 第 9 節），Reporter 登記之後就斷網時也可能還沒送到伺服器。更大的缺口在 App：`mesh_reports` 只有 Administrator 讀得到，整段期間都沒有網路的 Reporter，在有網路、但不在 mesh 範圍內的 Rescuer 的互助任務清單上根本不存在；Verified Rescuer 也拿不到他的 Sensitive Tier。

我們讓**每一份 Health Report 都帶一份 Admin Envelope**：Reporter 的 uid、Detail Tier 與 Sensitive Tier，加密給 Administrator 的公鑰。Gateway 原樣代傳，管理後台解開後替 Reporter 寫回 `health_reports` 與 `health_report_sensitive`，Rescuer 就照常在後端讀到他。格式與流程見 [ADMIN_ENVELOPE_V1.md](../ADMIN_ENVELOPE_V1.md)。

- **每一份都帶，同一個封包。** HEALTH_REPORT 的 payload 升到版本 4，尾端是固定 369 bytes 的 Admin Envelope，SOS 的持續重發（ADR-0012）也一樣。不另開封包類型：之後才走進範圍的 Gateway 收到的每一份回報，都帶著它需要的全部內容。
- **一個封包、不切段。** 整個封包未補齊前約 478 bytes，補齊後是 512 bytes 的區塊，在 bitchat 切段門檻（512 bytes）之內。為此 Detail Tier 與 Sensitive Tier 的文字欄位設長度上限（姓名 18 bytes、居住區域 30、電話 16、病史 60、緊急聯絡人姓名 18、電話 16、關係 12、補充說明 75，以 UTF-8 計），狀況調查的選項以代碼表示。上限同時套用在 App 的輸入與後端規則，mesh 與後端的內容才會一致。
- **加密給 Administrator，不是 Noise。** 一次性 X25519 金鑰、HKDF-SHA256、AES-256-GCM，收件者是 App 內建的 Administrator 公鑰；只有內容變更時才重新加密。轉送的裝置與 Gateway 都解不開。
- **管理後台回填。** Administrator 驗證簽章、解開 Admin Envelope 之後，**只在那個 uid 曾把這個 Reporter Handle 與同一把簽章公鑰登記在自己名下時**，才寫回 `health_reports/{uid}` 與 `health_report_sensitive/{uid}`，而且只在後端那份比較舊時寫。規則新增 Administrator 對這兩份文件的寫入權。
- **本人照常上傳，以文件 ID 覆蓋。** Reporter 離線時送出的回報照舊交給 Firestore 的離線佇列，連回網路就上傳，不管 Gateway 是否已代傳。`health_reports` 與 `health_report_sensitive` 都以 uid 為文件 ID，本人上傳與管理後台回填寫的是同一份文件，不會多出重複資料：本人的寫入先到，回填看到後端已有同一份或更新的回報就跳過；回填先發生，本人的寫入之後以相同內容覆蓋，但不能把同一份回報的任務進度重置回 `waiting`（規則擋下，App 當作已送達）。
- **救援進度也給 Administrator。** Rescuer 接下只在 mesh 上看到的 Mutual-aid Task 時，進度寫進 `mesh_reports/{handle}/task/current`，只有 Administrator 讀得到。回填時進度一併帶進 `health_reports`。

ADR-0009 曾否決「Reporter 用後台公鑰加密 Detail Tier、Gateway 上傳密文」，理由有三，現在各自改變：解密不需要伺服器，管理後台本來就在瀏覽器裡處理 Admin Notice 的金鑰（ADR-0011），新增的規則讓 Administrator 能寫回；封包變大是實驗 5 的自變數，我們接受，只要求不切段；後台當時用不到姓名，現在要把 Reporter 對回帳號，並讓網路上的 Rescuer 看得到他。

## Considered Options

- **在 Health Report 上套用 Noise**：Noise session 是兩台直連裝置之間的加密，要先握手。Health Report 是簽章後經多跳 flood 與 gossip sync 擴散的廣播，每一跳都得解開再加密，範圍內每台裝 App 的手機都讀得到，只擋得住沒裝 App 的人；而且 iOS bitchat 的 Noise 只用在私訊。
- **取消 Broadcast Tier，只分 Detail Tier 與 Sensitive Tier**：沒有網路的 Rescuer 就看不到 Status 與位置，而這正是 mesh 存在的理由。
- **另開一種封包，只在內容變更時與每隔一段時間送**：頻繁的重發維持約 110 bytes。但 Gateway 與管理後台要把兩種封包配對起來，晚到的 Gateway 可能只拿到其中一種。
- **選填，每隔幾份才帶**：Gateway 寫 `mesh_reports` 要改成 merge，保留上一次的 Admin Envelope，增加一種「回報是新的、身分資料是舊的」狀態。
- **放寬長度、切成 2 到 3 段**：病史與補充說明可以寫長一點，但每一份回報都要全部片段送到才收得到，而最需要送到的正是 SOS。
- **Admin Envelope 只放 uid**：後台能把 Handle 對回帳號，卻寫不回 Detail Tier 與 Sensitive Tier，網路上的 Rescuer 一樣看不到這個人。
- **Gateway 已代傳，本人就不補送**：Gateway 每次上傳另寫一份只有 `reportTime` 的收據；Reporter 離線時的回報由 App 自己保留，連回網路時讀收據與自己的 Handle 登記，兩者都確認就不上傳，交給管理後台回填。原本是為了讓每份回報在後端只有一個來源，但兩份文件本來就以 uid 為 ID，覆蓋不會多出資料。這套機制只換來更多狀態（待上傳、收據、登記檢查）、沒有 Administrator 開著後台時的回填延遲、偽造收據就能讓本人不上傳的漏洞，以及加倍的 Gateway 寫入量。曾經規劃為 #167，實作前取消。
- **只有本人補送 `health_reports`、跳過 Sensitive Tier**：互助任務照常，但 Verified Rescuer 讀不到 Sensitive Tier。
- **回填不檢查 Handle 登記**：Reporter 可以在自己的 Admin Envelope 填別人的 uid，讓管理後台用他的內容蓋掉別人的 `health_reports`。

## Consequences

- **所有裝置一起更新。** 版本 4 與版本 3 互相拒收，比照 ADR-0008。封包標頭與簽章方式不變，只轉發、不解讀 payload 的節點不受影響。
- **頻寬約加倍。** 每一份 Health Report 補齊後從 256 變成 512 bytes，flood、gossip sync 與每 30 分鐘的重發都一樣。實驗 5（ADR-0003 的 R4）比較的封包大小因此改變，之前與之後的結果不能直接比較；實驗發送器改送同樣大小的 Admin Envelope（keyId 0，內容是亂數），讓量到的負載與真實回報相同。
- **Administrator 讀得到每一位 Reporter 的 Sensitive Tier。** 修改 ADR-0005；隱私政策要寫明，App 要在個人檔案與健康回報頁說明。
- **私鑰外洩就全部曝光。** Admin Envelope 會留在每台手機的同步暫存 2 小時、成立中的回報留在 Reporter 自己的手機更久，也留在 `mesh_reports` 直到災後清空。私鑰一旦外洩，這些全部解得開，沒有前向保密。換金鑰靠 keyId；舊的私鑰要保留到用它加密的資料都清掉為止。
- **長度看不出內容。** 明文補齊到固定長度，每一份 Admin Envelope 都一樣大。同一位 Reporter 在內容變更前送出的 Admin Envelope 完全相同，但他的回報本來就由 Reporter Handle 串在一起，沒有多出新的連結。
- **回填只補一直沒有網路的人。** 本人連回網路就自己上傳；整段期間都沒有網路的 Reporter，網路上的 Rescuer 要等管理後台處理過才看得到，沒有 Administrator 開著後台時就一直等。
- **既有的長資料會被截斷。** 個人檔案裡超過上限的病史等欄位，送出時在字元邊界截斷，mesh 與後端都用截斷後的值；編輯畫面之後依上限檢查。
- **Rescuer 在 mesh 上的進度可能沒有帶入。** 本人離線時的寫入在送出當下就依 `reportResetsTask` 決定要不要把任務重置為 `waiting`。回填已經寫進同一份回報時，本人後到的這種寫入會被規則擋下（只有比後端新的回報才能重置任務，`reportTime` 比到秒），回填帶入的進度、以及回填之後 Rescuer 直接在後端那筆改的進度都不會被蓋回 `waiting`；App 讀到後端已有這份回報就當作已送達。本人的寫入先到時，回填跳過，`task/current` 的進度不會帶入；離線的 Rescuer 在回填之後才把進度送到，也一樣。改由 Rescuer 的 App 在合併時把自己的進度寫回 `health_reports`（#176，ADMIN_ENVELOPE_V1.md 第 11.1 節）：本機進度存到磁碟，後端落後時以自己的身分補寫，與後端相同時留著，作為保險。要等 Rescuer 登入並打開互助任務清單才補寫，本機進度保留 7 天。`health_reports` 與 `task/current` 也記下 Helper 按下的時間（`acceptedAt`／`doneAt`），規則要求帶時間，所有裝置一起更新。
- **寫入量**：Gateway 每次上傳一筆，回填每份兩筆，Rescuer 接 mesh 上的任務每次一筆，都在 Spark 方案的額度內。
- **ADR-0003 的 A2**（Detail Tier 經 Noise session 釋出給現場的 Rescuer）仍未實作，也不由本 ADR 取代：Admin Envelope 只給 Administrator。
