// Firestore 安全規則測試（跑在 Firebase emulator 上，不會碰到任何線上專案）
//
// 執行方式（在 firestore-tests/ 內）：
//   npm install
//   npm test
//
// 測試重點：
//   issue #34
//   - supply_items：共用型錄，沒有擁有者；客戶端（含 Administrator）不能建立型錄、不能刪、
//     不能改庫存；一般帳號的需求／捐贈總量只能隨 supply_counted 標記一起增加，Administrator
//     可直接將兩個總量校正成非負整數（線上規則，PR #168）
//   - supply_requests / supply_pledges：只有紀錄擁有者能讀、改、刪；已有 supply_pledge_receipts 的認領不能改或刪
//   最關鍵的一條是「使用者能認領別人建立的物資」——那是加擁有者檢查最容易弄壞的地方。
//
//   PR #168
//   - supply_counted：某筆申請／捐贈已計入總量的標記（單筆上限 9999），只能建立一次，同一筆不論本人或 Gateway 先計都只加一次
//
//   issue #33
//   - health_reports：含 Detail Tier 全部欄位，只有 Reporter 本人與救援者可讀
//   - rescuers：救援者身分的唯一依據，客戶端一律不可寫（不可自我提權）
//   - users：含電話、緊急聯絡人、病史，只能讀自己的
//   最關鍵的一條是「在 users 自填 role 不會變成救援者」——角色機制最容易寫錯的地方。
//
//   issue #109
//   - admins：Administrator 身分的唯一依據，客戶端一律不可寫，名單不外流
//   最關鍵的一條是「Administrator 不會被當成 Verified Rescuer」——兩個角色互相獨立。
//
//   issue #110
//   - reporter_handles：Reporter Handle 屬於哪個帳號，只有 Administrator 與本人讀得到
//   最關鍵的一條是「其他登入者（含 Verified Rescuer）查不到 Handle 是誰」（ADR-0009）。
//
//   issue #111 / #165
//   - mesh_reports：Gateway 代傳的 Broadcast Tier 與 Admin Envelope（schemaVersion 3），任何登入帳號都能寫，
//     只有 Administrator 能讀；gatewayUid 必須是寫入者自己、update 的 reportTime 必須嚴格遞增。
//
//   issue #166
//   - health_reports／health_report_sensitive：開放 Administrator 回填寫入（reporterId == 文件 ID、
//     欄位與長度上限檢查同本人寫入）；Administrator 仍然讀不到 health_report_sensitive。
//     線上規則：要在回填閘門（admin_deployment_policies/production-envelope）內，與 mesh_backfills
//     同一個 batch 寫入三份。
//   - mesh_backfills：管理後台回填處理紀錄，只有 Administrator 能讀寫，沒有人能刪。
//   - health_reports 本人的寫入：只有比後端新的回報能重置任務進度，晚到的同一份回報蓋不回 waiting。
//
//   issue #135
//   - admin_notices：Administrator 簽好章的 Admin Notice，所有登入帳號都讀得到，建立後不能修改或刪除
//   - admin_notice_records：管理端留存的明文與操作者，只有 Administrator 能讀與建立
//   線上規則：要有有效的正式環境部署政策（admin_deployment_policies/production-notice），兩份文件
//   必須在同一個 batch 成對建立，wire 的標頭與內容要和留存一致；取代經 replacements/current，只能一次。
//   最關鍵的兩條是「非 Administrator 不能建立」與「createdBy 必須是寫入者自己」——共用私鑰之下，
//   createdBy 是唯一能追查操作者的依據。
//
//   issue #143
//   - admin_notices/{messageId}/receipts：定向公告的回條，只有本人能寫自己的那份，只有 Administrator 讀得到
//   最關鍵的兩條是「不能寫別人的回條」與「本人也讀不到」——via == 'ble' 會透露收件者當時沒有網路。
//
//   PR #145
//   - mesh_supply_packets：Gateway 代傳的物資需求／捐贈，任何登入帳號都能建立，只有 Administrator 能讀與刪
//   最關鍵的兩條是「gatewayUid 必須是寫入者自己」與「同一個 Packet ID 只能建立一次」（Gateway 靠它去重）。

import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { after, before, beforeEach, describe, it } from 'node:test';
import {
  assertFails,
  assertSucceeds,
  initializeTestEnvironment,
} from '@firebase/rules-unit-testing';
import {
  Bytes,
  Timestamp,
  collection,
  collectionGroup,
  deleteDoc,
  doc,
  getDoc,
  getDocs,
  increment,
  query,
  serverTimestamp,
  setDoc,
  updateDoc,
  where,
  writeBatch,
} from 'firebase/firestore';

const ALICE = 'uid-alice';
const BOB = 'uid-bob';
const CAROL = 'uid-carol';
const RESCUER = 'uid-rescuer';
const ADMIN = 'uid-admin';

let testEnv;

const seedItem = {
  name: '礦泉水',
  unit: '瓶',
  category: '食品飲水',
  inventoryQty: 500,
  totalRequestedQty: 0,
  totalPledgedQty: 0,
};

before(async () => {
  testEnv = await initializeTestEnvironment({
    projectId: 'demo-cares',
    firestore: {
      rules: readFileSync(new URL('../firestore.rules', import.meta.url), 'utf8'),
    },
  });
});

after(async () => {
  await testEnv?.cleanup();
});

beforeEach(async () => {
  await testEnv.clearFirestore();
  // 以「繞過規則」的方式鋪底，模擬型錄已經由後台寫入
  await testEnv.withSecurityRulesDisabled(async (ctx) => {
    const db = ctx.firestore();
    await setDoc(doc(db, 'supply_items/water'), seedItem);
    // 救援者身分只能由後台（Firebase console / Admin SDK）寫入
    await setDoc(doc(db, `rescuers/${RESCUER}`), { grantedAt: new Date() });
    // Administrator 同樣只能由後台寫入；刻意不給 rescuers 文件，兩個角色互相獨立
    await setDoc(doc(db, `admins/${ADMIN}`), { grantedAt: new Date() });
    await setDoc(doc(db, 'health_reports/report-alice'), {
      id: 'report-alice',
      reporterId: ALICE,
      name: 'Alice',
      area: '台北市中正區',
      status: '重傷',
      description: '左腿骨折，無法行走',
      lat: 25.0339,
      lng: 121.5645,
      reportTime: new Date().toISOString(),
    });
    await setDoc(doc(db, `users/${ALICE}`), {
      id: ALICE,
      name: 'Alice',
      phone: '0912345678',
      emergencyContactPhone: '0987654321',
      medicalInfo: '盤尼西林過敏',
    });
  });
});

const dbFor = (uid) => testEnv.authenticatedContext(uid).firestore();
const anonDb = () => testEnv.unauthenticatedContext().firestore();

// 繞過規則讀一份文件的內容（檢查寫入後的結果用）。withSecurityRulesDisabled 不會把回呼的回傳值
// 傳回來，所以要用外層變數接。
const readBypassingRules = async (path) => {
  let data;
  await testEnv.withSecurityRulesDisabled(async (ctx) => {
    data = (await getDoc(doc(ctx.firestore(), path))).data();
  });
  return data;
};

// 管理端的 Admin Envelope 回填閘門（線上規則的 envelopeGate／envelopeScope）：
// admin_deployment_policies/production-envelope 同一時間只開給一位 Administrator、一位 Reporter 與他的
// Handle，最長 60 分鐘，只回填 minimumReportTime 之後的 mesh_reports。閘門文件只能從後台寫入，
// 測試繞過規則鋪底，連同閘門檢查的 mesh_reports/{handle}（schemaVersion、reporterHandle、reportTime）。
// 回傳那份 mesh 回報的 reportTime：mesh_backfills 的 reportTime 必須與它相同。
const GATE_HANDLE = 'a1b2c3d4e5f6';
const tsMinutesAgo = (m) => Timestamp.fromMillis(Math.floor((Date.now() - m * 60_000) / 1000) * 1000);
const openEnvelopeGate = async (reporterUid, { handle = GATE_HANDLE, reportTime = tsMinutesAgo(5), ...gate } = {}) => {
  const now = Date.now();
  await testEnv.withSecurityRulesDisabled(async (ctx) => {
    const db = ctx.firestore();
    await setDoc(doc(db, 'admin_deployment_policies/production-envelope'), {
      schemaVersion: 3,
      enabled: true,
      adminUid: ADMIN,
      reporterUid,
      reporterHandle: handle,
      approvalId: 'prod-envelope-test-rules-unit-test',
      issuedAt: Timestamp.fromMillis(now - 60_000),
      expiresAt: Timestamp.fromMillis(now + 30 * 60_000),
      minimumReportTime: Timestamp.fromMillis(now - 60 * 60_000),
      keyId: 1,
      ...gate,
    });
    await setDoc(doc(db, `mesh_reports/${handle}`), { schemaVersion: 3, reporterHandle: handle, reportTime });
  });
  return reportTime;
};

// 管理後台回填（MESH_GATEWAY.md 8.5 步驟 5、6）：health_reports、health_report_sensitive 與
// mesh_backfills 在同一個 batch 寫入，閘門以 getAfter 檢查三份一致。省略 detail／sensitive 時只寫
// mesh_backfills（沒有回填的處理結果）。
const adminBackfill = (uid, { reportTime, handle = GATE_HANDLE, detail, sensitive, audit = {} }) => {
  const db = dbFor(ADMIN);
  const batch = writeBatch(db);
  if (detail) batch.set(doc(db, `health_reports/${uid}`), detail);
  if (sensitive) batch.set(doc(db, `health_report_sensitive/${uid}`), sensitive);
  batch.set(doc(db, `mesh_backfills/${handle}`), {
    reportTime,
    outcome: 'backfilled',
    uid,
    processedAt: serverTimestamp(),
    processedBy: ADMIN,
    ...audit,
  });
  return batch.commit();
};

// supply_items 的需求／捐贈總量只能隨 supply_counted 標記一起加（docs/MESH_SUPPLY_PACKETS.md）。
// 回傳一個寫好「建立標記＋加總量」的 batch，呼叫端決定要不要 commit；overrides 用來造錯誤的組合。
const countBatch = (db, uid, {
  exchangeId = '0123456789abcdef0123456789abcdef',
  action = 'request',
  itemId = 'water',
  quantity = 7,
  marker = {},
  item = undefined,
} = {}) => {
  const batch = writeBatch(db);
  batch.set(doc(db, `supply_counted/${exchangeId}`), {
    exchangeId,
    action,
    itemId,
    quantity,
    countedBy: uid,
    countedAt: serverTimestamp(),
    ...marker,
  });
  const field = action === 'request' ? 'totalRequestedQty' : 'totalPledgedQty';
  batch.update(doc(db, `supply_items/${itemId}`), item ?? {
    [field]: increment(quantity),
    lastExchangeId: exchangeId,
  });
  return batch;
};

describe('supply_items', () => {
  it('登入用戶可讀', async () => {
    await assertSucceeds(getDoc(doc(dbFor(BOB), 'supply_items/water')));
  });

  it('未登入不可讀', async () => {
    await assertFails(getDoc(doc(anonDb(), 'supply_items/water')));
  });

  // ★ issue #34：共用型錄不可做擁有者比對，否則無法登記他人建立的物資。
  it('★ 使用者可以在共用物資上累加需求與捐贈計數（隨 supply_counted 標記）', async () => {
    await assertSucceeds(countBatch(dbFor(BOB), BOB, { action: 'request', quantity: 5 }).commit());
    await assertSucceeds(countBatch(dbFor(BOB), BOB, {
      exchangeId: 'fedcba9876543210fedcba9876543210', action: 'offer', quantity: 3,
    }).commit());
    const item = await readBypassingRules('supply_items/water');
    assert.equal(item.totalRequestedQty, 5);
    assert.equal(item.totalPledgedQty, 3);
  });

  it('★ 缺少總量欄位的品項（例如從 Firebase console 建立）也能正常計入申請與捐贈', async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), 'supply_items/tent'), {
        name: '帳篷',
        unit: '頂',
        category: '避難裝備',
        inventoryQty: 20,
      });
    });

    await assertSucceeds(countBatch(dbFor(BOB), BOB, {
      exchangeId: '11111111111111111111111111111111',
      action: 'request',
      itemId: 'tent',
      quantity: 4,
    }).commit());
    await assertSucceeds(countBatch(dbFor(BOB), BOB, {
      exchangeId: '22222222222222222222222222222222',
      action: 'offer',
      itemId: 'tent',
      quantity: 2,
    }).commit());

    const tent = await readBypassingRules('supply_items/tent');
    assert.equal(tent.totalRequestedQty, 4);
    assert.equal(tent.totalPledgedQty, 2);
  });

  it('★ 沒有 supply_counted 標記不能直接加總量', async () => {
    await assertFails(
      updateDoc(doc(dbFor(BOB), 'supply_items/water'), { totalRequestedQty: increment(5) }),
    );
    await assertFails(
      updateDoc(doc(dbFor(BOB), 'supply_items/water'), {
        totalRequestedQty: increment(5),
        lastExchangeId: '0123456789abcdef0123456789abcdef',
      }),
    );
  });

  it('未登入不可更新計數', async () => {
    await assertFails(countBatch(anonDb(), BOB).commit());
  });

  // 庫存不開放給客戶端（含 Administrator）；總量一般帳號不能直接改，Administrator 可校正成非負整數。
  it('★ 客戶端不能改庫存；一般帳號不能直接改總量，Administrator 可以校正兩個總量', async () => {
    await assertFails(updateDoc(doc(dbFor(BOB), 'supply_items/water'), { inventoryQty: 480 }));
    await assertFails(updateDoc(doc(dbFor(BOB), 'supply_items/water'), { totalRequestedQty: 3 }));
    await assertFails(updateDoc(doc(dbFor(BOB), 'supply_items/water'), { totalPledgedQty: 2 }));

    await assertFails(updateDoc(doc(dbFor(ADMIN), 'supply_items/water'), { inventoryQty: 480 }));
    await assertSucceeds(updateDoc(doc(dbFor(ADMIN), 'supply_items/water'), { totalRequestedQty: 12 }));
    await assertSucceeds(updateDoc(doc(dbFor(ADMIN), 'supply_items/water'), { totalPledgedQty: 4 }));
    await assertSucceeds(updateDoc(doc(dbFor(ADMIN), 'supply_items/water'), {
      totalRequestedQty: 0,
      totalPledgedQty: 0,
    }));
    const item = await readBypassingRules('supply_items/water');
    assert.equal(item.totalRequestedQty, 0);
    assert.equal(item.totalPledgedQty, 0);
  });

  it('★ Administrator 校正總量時，負數、非整數或夾帶其他欄位一律被擋', async () => {
    const ref = doc(dbFor(ADMIN), 'supply_items/water');
    await assertFails(updateDoc(ref, { totalRequestedQty: -1 }));
    await assertFails(updateDoc(ref, { totalPledgedQty: -1 }));
    await assertFails(updateDoc(ref, { totalRequestedQty: 1.5 }));
    await assertFails(updateDoc(ref, { totalPledgedQty: 1.5 }));
    await assertFails(updateDoc(ref, { totalRequestedQty: 10, inventoryQty: 480 }));
    await assertFails(updateDoc(ref, { totalRequestedQty: 10, name: '改名' }));
    await assertFails(updateDoc(ref, {
      totalRequestedQty: 10,
      lastExchangeId: '0123456789abcdef0123456789abcdef',
    }));
  });

  it('不可竄改 name', async () => {
    await assertFails(updateDoc(doc(dbFor(BOB), 'supply_items/water'), { name: '假資料' }));
  });

  it('不可在更新計數時夾帶型錄欄位', async () => {
    await assertFails(countBatch(dbFor(BOB), BOB, {
      item: {
        totalRequestedQty: increment(7),
        lastExchangeId: '0123456789abcdef0123456789abcdef',
        category: '衣物',
      },
    }).commit());
  });

  it('計數不可設為負數或非整數', async () => {
    await assertFails(
      updateDoc(doc(dbFor(BOB), 'supply_items/water'), { totalPledgedQty: -1 }),
    );
    await assertFails(
      updateDoc(doc(dbFor(BOB), 'supply_items/water'), { totalRequestedQty: 'many' }),
    );
  });

  it('任何人都不可刪除', async () => {
    await assertFails(deleteDoc(doc(dbFor(BOB), 'supply_items/water')));
    await assertFails(deleteDoc(doc(dbFor(ALICE), 'supply_items/water')));
  });

  // 線上規則：型錄由後台維護。App 在型錄為空時寫入種子（supply_screen.dart）會被擋下，
  // 只記一行 log；型錄已經有資料時 App 不會嘗試寫。
  it('★ 客戶端不能建立型錄，連 Dart 模型的種子也不行，Administrator 也一樣', async () => {
    const blanket = { ...seedItem, name: '毛毯', unit: '條', category: '生活用品', inventoryQty: 150 };
    for (const uid of [ALICE, ADMIN]) {
      await assertFails(setDoc(doc(dbFor(uid), 'supply_items/blanket'), blanket));
      await assertFails(setDoc(doc(dbFor(uid), 'supply_items/evil'), { ...seedItem, totalRequestedQty: 9999 }));
    }
  });
});

describe('supply_requests', () => {
  const newRequest = (uid) => ({
    userId: uid,
    userName: 'Someone',
    itemId: 'water',
    itemName: '礦泉水',
    unit: '瓶',
    quantity: 3,
    status: 'pending',
    createdAt: serverTimestamp(),
  });

  it('可以建立自己的物資申請', async () => {
    await assertSucceeds(
      setDoc(doc(dbFor(BOB), 'supply_requests/request-bob'), newRequest(BOB)),
    );
  });

  it('不可冒用他人 userId 建立申請', async () => {
    await assertFails(
      setDoc(doc(dbFor(BOB), 'supply_requests/request-fake'), newRequest(ALICE)),
    );
  });

  it('數量必須為正整數，且狀態必須從 pending 開始', async () => {
    await assertFails(setDoc(doc(dbFor(BOB), 'supply_requests/request-zero'), {
      ...newRequest(BOB),
      quantity: 0,
    }));
    await assertFails(setDoc(doc(dbFor(BOB), 'supply_requests/request-status'), {
      ...newRequest(BOB),
      status: 'fulfilled',
    }));
  });

  it('建立時不可夾帶未定義欄位', async () => {
    await assertFails(setDoc(doc(dbFor(BOB), 'supply_requests/request-extra'), {
      ...newRequest(BOB),
      role: 'admin',
    }));
  });

  it('只有擁有者可以讀取、更新或刪除申請', async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), 'supply_requests/request-alice'), newRequest(ALICE));
    });

    await assertSucceeds(getDoc(doc(dbFor(ALICE), 'supply_requests/request-alice')));
    await assertFails(getDoc(doc(dbFor(BOB), 'supply_requests/request-alice')));
    await assertSucceeds(updateDoc(doc(dbFor(ALICE), 'supply_requests/request-alice'), {
      quantity: 4,
      status: 'cancelled',
    }));
    await assertFails(updateDoc(doc(dbFor(BOB), 'supply_requests/request-alice'), {
      quantity: 4,
    }));
    await assertFails(updateDoc(doc(dbFor(ALICE), 'supply_requests/request-alice'), {
      userId: BOB,
    }));
    await assertSucceeds(deleteDoc(doc(dbFor(ALICE), 'supply_requests/request-alice')));
    await assertFails(deleteDoc(doc(dbFor(BOB), 'supply_requests/request-alice')));
  });
});

describe('supply_pledges', () => {
  const newSupplyPledge = (uid) => ({
    userId: uid,
    userName: 'Someone',
    itemId: 'water',
    itemName: '礦泉水',
    unit: '瓶',
    qty: 3,
    status: 'pledged',
    pledgedAt: serverTimestamp(),
  });

  it('可以建立自己的物資認領', async () => {
    await assertSucceeds(
      setDoc(doc(dbFor(BOB), 'supply_pledges/pledge-bob'), newSupplyPledge(BOB)),
    );
  });

  it('不可冒用他人 userId 建立認領', async () => {
    await assertFails(
      setDoc(doc(dbFor(BOB), 'supply_pledges/pledge-fake'), newSupplyPledge(ALICE)),
    );
  });

  it('數量必須為正整數，且狀態必須從 pledged 開始', async () => {
    await assertFails(setDoc(doc(dbFor(BOB), 'supply_pledges/pledge-zero'), {
      ...newSupplyPledge(BOB),
      qty: 0,
    }));
    await assertFails(setDoc(doc(dbFor(BOB), 'supply_pledges/pledge-status'), {
      ...newSupplyPledge(BOB),
      status: 'delivered',
    }));
  });

  it('建立時不可夾帶未定義欄位', async () => {
    await assertFails(setDoc(doc(dbFor(BOB), 'supply_pledges/pledge-extra'), {
      ...newSupplyPledge(BOB),
      role: 'admin',
    }));
  });

  it('只有擁有者可以讀取、更新或刪除認領', async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), 'supply_pledges/pledge-alice'), newSupplyPledge(ALICE));
    });

    await assertSucceeds(getDoc(doc(dbFor(ALICE), 'supply_pledges/pledge-alice')));
    await assertFails(getDoc(doc(dbFor(BOB), 'supply_pledges/pledge-alice')));
    await assertSucceeds(updateDoc(doc(dbFor(ALICE), 'supply_pledges/pledge-alice'), {
      qty: 4,
      status: 'delivered',
    }));
    await assertFails(updateDoc(doc(dbFor(BOB), 'supply_pledges/pledge-alice'), {
      qty: 4,
    }));
    await assertFails(updateDoc(doc(dbFor(ALICE), 'supply_pledges/pledge-alice'), {
      userId: BOB,
    }));
    await assertSucceeds(deleteDoc(doc(dbFor(ALICE), 'supply_pledges/pledge-alice')));
    await assertFails(deleteDoc(doc(dbFor(BOB), 'supply_pledges/pledge-alice')));
  });

  // 線上規則：後台確認收到物資時寫入 supply_pledge_receipts/{pledgeId}，之後認領就鎖住。
  it('★ 已有 supply_pledge_receipts 的認領，擁有者也不能改或刪', async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), 'supply_pledges/pledge-alice'), newSupplyPledge(ALICE));
      await setDoc(doc(ctx.firestore(), 'supply_pledge_receipts/pledge-alice'), { receivedAt: new Date() });
    });

    await assertSucceeds(getDoc(doc(dbFor(ALICE), 'supply_pledges/pledge-alice')));
    await assertFails(updateDoc(doc(dbFor(ALICE), 'supply_pledges/pledge-alice'), {
      qty: 4,
      status: 'cancelled',
    }));
    await assertFails(deleteDoc(doc(dbFor(ALICE), 'supply_pledges/pledge-alice')));
  });

  it('★ supply_pledge_receipts 只能由後台寫入，客戶端讀寫都不行，Administrator 也一樣', async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), 'supply_pledge_receipts/pledge-alice'), { receivedAt: new Date() });
    });
    for (const uid of [ALICE, ADMIN]) {
      await assertFails(getDoc(doc(dbFor(uid), 'supply_pledge_receipts/pledge-alice')));
      await assertFails(setDoc(doc(dbFor(uid), 'supply_pledge_receipts/pledge-bob'), { receivedAt: new Date() }));
      await assertFails(deleteDoc(doc(dbFor(uid), 'supply_pledge_receipts/pledge-alice')));
    }
  });
});

// 對應 supply_screen.dart 寫入雲端的方式（PR #168）。
describe('物資申請與認領批次流程（supply_screen.dart）', () => {
  // 申請者本人分兩個 batch 寫：紀錄一個、「標記＋加總量」一個。紀錄 ID 是 UUID，
  // 標記 ID 是同一個 UUID 去掉連字號（也是 mesh 封包的 exchangeId）。
  const REQUEST_ID = '0266794f-8eab-4135-8076-b4ea1855e1f2';
  const EXCHANGE_ID = REQUEST_ID.replaceAll('-', '');
  const waterTotals = () => readBypassingRules('supply_items/water');
  const bobRequest = () => ({
    userId: BOB,
    userName: 'Bob',
    itemId: 'water',
    itemName: '礦泉水',
    unit: '瓶',
    quantity: 7,
    status: 'pending',
    createdAt: serverTimestamp(),
  });

  it('申請：建立 supply_requests，再以標記累加 totalRequestedQty', async () => {
    const db = dbFor(BOB);
    await assertSucceeds(setDoc(doc(db, `supply_requests/${REQUEST_ID}`), bobRequest()));
    await assertSucceeds(countBatch(db, BOB, { exchangeId: EXCHANGE_ID, quantity: 7 }).commit());
    assert.equal((await waterTotals()).totalRequestedQty, 7);
  });

  it('認領：建立 supply_pledges，再以標記累加他人建立物資的 totalPledgedQty', async () => {
    const db = dbFor(BOB);
    await assertSucceeds(setDoc(doc(db, 'supply_pledges/pledge-bob'), {
      userId: BOB,
      userName: 'Bob',
      itemId: 'water',
      itemName: '礦泉水',
      unit: '瓶',
      qty: 7,
      status: 'pledged',
      pledgedAt: serverTimestamp(),
    }));
    await assertSucceeds(countBatch(db, BOB, { exchangeId: EXCHANGE_ID, action: 'offer', quantity: 7 }).commit());
    assert.equal((await waterTotals()).totalPledgedQty, 7);
  });

  it('★ Gateway 先計過，申請者本人之後連上網：紀錄寫得進去，總量不會重複加', async () => {
    await assertSucceeds(countBatch(dbFor(CAROL), CAROL, { exchangeId: EXCHANGE_ID, quantity: 7 }).commit());

    const db = dbFor(BOB);
    await assertSucceeds(setDoc(doc(db, `supply_requests/${REQUEST_ID}`), bobRequest()));
    await assertFails(countBatch(db, BOB, { exchangeId: EXCHANGE_ID, quantity: 7 }).commit());
    assert.equal((await waterTotals()).totalRequestedQty, 7);
  });

  // PR #168 之前的寫法：紀錄與 increment 放在同一個 batch、沒有標記。batch 整批成功或整批失敗，
  // 所以在線上規則下連紀錄也寫不進去。
  it('★ 舊寫法（紀錄與加總量同一個 batch、沒有標記）整批被擋，紀錄也沒有寫進去', async () => {
    const db = dbFor(BOB);
    const batch = writeBatch(db);
    batch.set(doc(db, `supply_requests/${REQUEST_ID}`), bobRequest());
    batch.update(doc(db, 'supply_items/water'), { totalRequestedQty: increment(7) });
    await assertFails(batch.commit());
    assert.equal(await readBypassingRules(`supply_requests/${REQUEST_ID}`), undefined);
  });
});

describe('supply_counted（每筆物資申請／捐贈只計入總量一次）', () => {
  const EXCHANGE_ID = '0123456789abcdef0123456789abcdef';
  const marker = (db) => doc(db, `supply_counted/${EXCHANGE_ID}`);
  const waterTotals = () => readBypassingRules('supply_items/water');

  it('★ 本人與 Gateway 都能計；同一個 exchangeId 第二次一律被擋，總量只加一次', async () => {
    await assertSucceeds(countBatch(dbFor(BOB), BOB).commit());
    await assertFails(countBatch(dbFor(CAROL), CAROL).commit());
    await assertFails(countBatch(dbFor(BOB), BOB).commit());
    assert.equal((await waterTotals()).totalRequestedQty, 7);
  });

  it('★ 標記與加總量必須在同一個 batch：只建標記不加數會被擋', async () => {
    await assertFails(setDoc(marker(dbFor(BOB)), {
      exchangeId: EXCHANGE_ID,
      action: 'request',
      itemId: 'water',
      quantity: 7,
      countedBy: BOB,
      countedAt: serverTimestamp(),
    }));
  });

  it('★ 加的數量必須等於標記上的數量，且加在對應的欄位', async () => {
    await assertFails(countBatch(dbFor(BOB), BOB, {
      item: { totalRequestedQty: increment(70), lastExchangeId: EXCHANGE_ID },
    }).commit());
    await assertFails(countBatch(dbFor(BOB), BOB, {
      item: { totalPledgedQty: increment(7), lastExchangeId: EXCHANGE_ID },
    }).commit());
    await assertFails(countBatch(dbFor(BOB), BOB, {
      item: { totalRequestedQty: increment(7), totalPledgedQty: increment(1), lastExchangeId: EXCHANGE_ID },
    }).commit());
  });

  it('標記上的物資必須存在於型錄', async () => {
    await assertFails(countBatch(dbFor(BOB), BOB, { itemId: 'not-in-catalog' }).commit());
  });

  it('格式不對被擋：exchangeId、action、數量、countedBy、countedAt、多餘欄位', async () => {
    await assertFails(countBatch(dbFor(BOB), BOB, { exchangeId: 'ABC' }).commit());
    await assertFails(countBatch(dbFor(BOB), BOB, { marker: { exchangeId: 'fedcba9876543210fedcba9876543210' } }).commit());
    await assertFails(countBatch(dbFor(BOB), BOB, { marker: { action: 'cancel' } }).commit());
    await assertFails(countBatch(dbFor(BOB), BOB, { quantity: 0 }).commit());
    await assertFails(countBatch(dbFor(BOB), BOB, { marker: { countedBy: ALICE } }).commit());
    await assertFails(countBatch(dbFor(BOB), BOB, { marker: { countedAt: Timestamp.now() } }).commit());
    await assertFails(countBatch(dbFor(BOB), BOB, { marker: { userName: 'Bob' } }).commit());
  });

  it('★ 單筆數量上限 9999：9999 成功，10000 被擋', async () => {
    await assertSucceeds(countBatch(dbFor(BOB), BOB, {
      exchangeId: '11111111111111111111111111111111',
      quantity: 9999,
    }).commit());
    assert.equal((await waterTotals()).totalRequestedQty, 9999);

    await assertFails(countBatch(dbFor(BOB), BOB, {
      exchangeId: '22222222222222222222222222222222',
      quantity: 10000,
    }).commit());
    assert.equal((await waterTotals()).totalRequestedQty, 9999);
  });

  it('只有 Administrator 讀得到、刪得掉；建立後任何人都不能改', async () => {
    await assertSucceeds(countBatch(dbFor(BOB), BOB).commit());
    await assertFails(getDoc(marker(dbFor(BOB))));
    await assertFails(getDoc(marker(dbFor(CAROL))));
    await assertSucceeds(getDoc(marker(dbFor(ADMIN))));
    await assertFails(updateDoc(marker(dbFor(BOB)), { quantity: 70 }));
    await assertFails(updateDoc(marker(dbFor(ADMIN)), { quantity: 70 }));
    await assertFails(deleteDoc(marker(dbFor(BOB))));
    await assertSucceeds(deleteDoc(marker(dbFor(ADMIN))));
  });
});

// ADR-0005：Health Report 在後端分成兩份文件。
//   health_reports/{uid}            Detail Tier：任何登入帳號都能讀
//   health_report_sensitive/{uid}   Sensitive Tier：本人，或正接著這筆任務的 Verified Rescuer
const detailTier = (uid, extra = {}) => ({
  id: `report-${uid}`,
  reporterId: uid,
  name: 'Someone',
  area: '台北市中正區',
  status: '重傷',
  description: '骨折',
  lat: 25.0,
  lng: 121.5,
  reportTime: '2026-10-12T10:00:00.000Z',
  ...extra,
});
const sensitiveTier = (uid) => ({
  reporterId: uid,
  phone: '0912345678',
  bloodType: 'O',
  medicalInfo: '盤尼西林過敏',
  emergencyContactName: '王大明',
  emergencyContactPhone: '0987654321',
  emergencyContactRelation: '父親',
});
describe('health_reports／health_report_sensitive 分層揭露（ADR-0005）', () => {
  const seed = async (uid, extra = {}) => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), `health_reports/${uid}`), detailTier(uid, extra));
      await setDoc(doc(ctx.firestore(), `health_report_sensitive/${uid}`), sensitiveTier(uid));
    });
  };
  const sensitiveOf = (reader, uid) =>
    getDoc(doc(dbFor(reader), `health_report_sensitive/${uid}`));

  describe('Detail Tier', () => {
    it('★ 任何登入帳號都能讀他人的回報', async () => {
      await seed(ALICE);
      await assertSucceeds(getDoc(doc(dbFor(BOB), `health_reports/${ALICE}`)));
    });

    it('★ 任何登入帳號都能列出待救援回報（health_screen 的互助任務查詢）', async () => {
      await seed(ALICE);
      await assertSucceeds(getDocs(query(
        collection(dbFor(BOB), 'health_reports'),
        where('status', 'in', ['輕傷', '重傷']),
      )));
    });

    it('未登入不可讀', async () => {
      await seed(ALICE);
      await assertFails(getDoc(doc(anonDb(), `health_reports/${ALICE}`)));
    });

    it('可以建立自己的回報（文件 ID 是自己的 uid）', async () => {
      await assertSucceeds(setDoc(doc(dbFor(BOB), `health_reports/${BOB}`), detailTier(BOB)));
    });

    it('不可冒用他人 reporterId 建立回報', async () => {
      await assertFails(setDoc(doc(dbFor(BOB), 'health_reports/report-fake'), detailTier(ALICE)));
    });

    it('★ 建立時不能夾帶 Sensitive Tier 欄位（這份文件大家都讀得到）', async () => {
      await assertFails(setDoc(doc(dbFor(BOB), `health_reports/${BOB}`), {
        ...detailTier(BOB),
        phone: '0900000000',
      }));
    });

    it('★ 更新時也不能補上 Sensitive Tier 欄位', async () => {
      await seed(ALICE);
      await assertFails(
        updateDoc(doc(dbFor(ALICE), `health_reports/${ALICE}`), { bloodType: 'O' }),
      );
    });

    it('Reporter 可更新自己回報的狀態', async () => {
      await seed(ALICE);
      await assertSucceeds(
        updateDoc(doc(dbFor(ALICE), `health_reports/${ALICE}`), { status: '輕傷' }),
      );
    });

    it('Reporter 不可把自己的回報轉手給他人（會連帶交出 Sensitive Tier 的讀取權）', async () => {
      await seed(ALICE);
      await assertFails(
        updateDoc(doc(dbFor(ALICE), `health_reports/${ALICE}`), { reporterId: BOB }),
      );
    });

    it('Verified Rescuer 不因身分而能竄改或刪除他人的回報', async () => {
      await seed(ALICE);
      await assertFails(
        updateDoc(doc(dbFor(RESCUER), `health_reports/${ALICE}`), { status: '安全' }),
      );
      await assertFails(deleteDoc(doc(dbFor(RESCUER), `health_reports/${ALICE}`)));
    });
  });

  // 健康回報的狀況調查（ADR-0007）：survey／surveySensitive 是巢狀 map，最外層的 hasOnly()
  // 擋不到裡面的鍵，所以兩份文件各自鎖住能有哪些鍵。
  describe('狀況調查 survey 的分層（ADR-0007）', () => {
    const detailSurvey = {
      mobility: '需要協助才能移動',
      location: '家中',
      companions: 2,
      housing: '輕微損壞，仍可居住',
      needs: ['飲用水', '藥品'],
    };
    const sensitiveSurvey = { vulnerable: ['長者'], notes: '降血壓藥快用完了' };

    it('Detail Tier 可以帶公開的調查項目', async () => {
      await assertSucceeds(setDoc(
        doc(dbFor(BOB), `health_reports/${BOB}`),
        detailTier(BOB, { survey: detailSurvey }),
      ));
    });

    it('沒有填調查（survey 為 null）也可以回報', async () => {
      await assertSucceeds(setDoc(
        doc(dbFor(BOB), `health_reports/${BOB}`),
        detailTier(BOB, { survey: null }),
      ));
    });

    it('★ Detail Tier 的 survey 不能夾帶「需要特別照顧的人」', async () => {
      await assertFails(setDoc(
        doc(dbFor(BOB), `health_reports/${BOB}`),
        detailTier(BOB, { survey: { ...detailSurvey, vulnerable: ['身心障礙者'] } }),
      ));
    });

    it('★ Detail Tier 的 survey 不能夾帶補充說明（自由文字）', async () => {
      await seed(ALICE);
      await assertFails(updateDoc(
        doc(dbFor(ALICE), `health_reports/${ALICE}`),
        { survey: { ...detailSurvey, notes: '有心臟病' } },
      ));
    });

    it('Detail Tier 的 survey 必須是 map', async () => {
      await assertFails(setDoc(
        doc(dbFor(BOB), `health_reports/${BOB}`),
        detailTier(BOB, { survey: '有心臟病' }),
      ));
    });

    it('Sensitive Tier 可以帶敏感的調查項目', async () => {
      await assertSucceeds(setDoc(
        doc(dbFor(BOB), `health_report_sensitive/${BOB}`),
        { ...sensitiveTier(BOB), surveySensitive: sensitiveSurvey },
      ));
    });

    it('Sensitive Tier 可以帶「我本人」需要特別照顧的項目', async () => {
      await assertSucceeds(setDoc(
        doc(dbFor(BOB), `health_report_sensitive/${BOB}`),
        { ...sensitiveTier(BOB), surveySensitive: { ...sensitiveSurvey, selfVulnerable: ['孕婦'] } },
      ));
    });

    it('★ Detail Tier 的 survey 不能夾帶「我本人」需要特別照顧的項目', async () => {
      await assertFails(setDoc(
        doc(dbFor(BOB), `health_reports/${BOB}`),
        detailTier(BOB, { survey: { ...detailSurvey, selfVulnerable: ['孕婦'] } }),
      ));
    });

    it('Sensitive Tier 的 surveySensitive 不能帶其他鍵', async () => {
      await assertFails(setDoc(
        doc(dbFor(BOB), `health_report_sensitive/${BOB}`),
        { ...sensitiveTier(BOB), surveySensitive: { ...sensitiveSurvey, password: 'x' } },
      ));
    });
  });

  describe('Sensitive Tier', () => {
    it('Reporter 可讀寫自己的 Sensitive Tier', async () => {
      await seed(ALICE);
      await assertSucceeds(sensitiveOf(ALICE, ALICE));
      await assertSucceeds(setDoc(
        doc(dbFor(ALICE), `health_report_sensitive/${ALICE}`),
        { ...sensitiveTier(ALICE), phone: '0911111111' },
      ));
    });

    it('還沒回報過的人也能讀自己的 Sensitive Tier（文件不存在）', async () => {
      await assertSucceeds(sensitiveOf(BOB, BOB));
    });

    it('★ 一般登入帳號讀不到他人的 Sensitive Tier', async () => {
      await seed(ALICE);
      await assertFails(sensitiveOf(BOB, ALICE));
    });

    it('未登入讀不到', async () => {
      await seed(ALICE);
      await assertFails(getDoc(doc(anonDb(), `health_report_sensitive/${ALICE}`)));
    });

    it('★ Verified Rescuer 還沒接下這筆任務時讀不到', async () => {
      await seed(ALICE);
      await assertFails(sensitiveOf(RESCUER, ALICE));
    });

    it('★ 沒認證的協助者接下任務了也讀不到', async () => {
      await seed(ALICE, { taskStatus: 'accepted', helperId: BOB });
      await assertFails(sensitiveOf(BOB, ALICE));
    });

    it('★ Verified Rescuer 接下這筆任務後讀得到', async () => {
      await seed(ALICE, { taskStatus: 'accepted', helperId: RESCUER });
      await assertSucceeds(sensitiveOf(RESCUER, ALICE));
    });

    it('★ 只解鎖自己接的那幾筆：接了 Alice 的任務讀不到 Carol 的', async () => {
      await seed(ALICE, { taskStatus: 'accepted', helperId: RESCUER });
      await seed(CAROL);
      await assertFails(sensitiveOf(RESCUER, CAROL));
    });

    it('★ 任務被別人接走時，Verified Rescuer 讀不到', async () => {
      await seed(ALICE, { taskStatus: 'accepted', helperId: BOB });
      await assertFails(sensitiveOf(RESCUER, ALICE));
    });

    it('★ 完成任務之後就讀不到', async () => {
      await seed(ALICE, { taskStatus: 'done', helperId: RESCUER });
      await assertFails(sensitiveOf(RESCUER, ALICE));
    });

    it('★ 實際流程：認領 → 讀得到 → 放棄 → 讀不到', async () => {
      await seed(ALICE);
      const ref = doc(dbFor(RESCUER), `health_reports/${ALICE}`);
      await assertSucceeds(updateDoc(ref, {
        taskStatus: 'accepted', helperId: RESCUER, acceptedAt: Timestamp.now(), doneAt: null,
      }));
      await assertSucceeds(sensitiveOf(RESCUER, ALICE));
      await assertSucceeds(updateDoc(ref, { taskStatus: 'waiting', helperId: null, acceptedAt: null, doneAt: null }));
      await assertFails(sensitiveOf(RESCUER, ALICE));
    });

    it('沒有對應的 Detail Tier 文件時，Verified Rescuer 讀不到', async () => {
      await testEnv.withSecurityRulesDisabled(async (ctx) => {
        await setDoc(doc(ctx.firestore(), `health_report_sensitive/${CAROL}`), sensitiveTier(CAROL));
      });
      await assertFails(sensitiveOf(RESCUER, CAROL));
    });

    it('不能替別人寫 Sensitive Tier', async () => {
      await assertFails(setDoc(
        doc(dbFor(BOB), `health_report_sensitive/${ALICE}`),
        sensitiveTier(ALICE),
      ));
      await assertFails(setDoc(
        doc(dbFor(BOB), `health_report_sensitive/${ALICE}`),
        sensitiveTier(BOB),
      ));
    });

    it('接著任務的 Verified Rescuer 也不能改或刪 Sensitive Tier', async () => {
      await seed(ALICE, { taskStatus: 'accepted', helperId: RESCUER });
      const ref = doc(dbFor(RESCUER), `health_report_sensitive/${ALICE}`);
      await assertFails(updateDoc(ref, { phone: '0900000000' }));
      await assertFails(deleteDoc(ref));
    });

    it('不能夾帶未定義的欄位', async () => {
      await assertFails(setDoc(doc(dbFor(BOB), `health_report_sensitive/${BOB}`), {
        ...sensitiveTier(BOB),
        idNumber: 'A123456789',
      }));
    });
  });

  // ADR-0015 / #160：Detail Tier 與 Sensitive Tier 的文字欄位以 UTF-8 bytes 設上限，
  // 欄位不存在或為 null 時照常允許。
  describe('文字欄位 UTF-8 位元組上限（ADR-0015、#160）', () => {
    // 產出剛好 n bytes 的中文混合字串（盡量填 3-byte 中文字，尾端補 ASCII）。
    const cjkBytes = (n) => '中'.repeat(Math.floor(n / 3)) + 'a'.repeat(n % 3);

    const detailCaps = [
      ['name', 18],
      ['area', 30],
    ];
    for (const [field, cap] of detailCaps) {
      it(`health_reports.${field}：剛好 ${cap} bytes 允許、多 1 byte 被擋（create 與 update）`, async () => {
        const ref = doc(dbFor(BOB), `health_reports/${BOB}`);
        await assertSucceeds(setDoc(ref, detailTier(BOB, { [field]: 'a'.repeat(cap) })));
        await assertSucceeds(updateDoc(ref, { [field]: cjkBytes(cap) }));
        await assertFails(updateDoc(ref, { [field]: 'a'.repeat(cap + 1) }));
        await assertFails(updateDoc(ref, { [field]: cjkBytes(cap + 1) }));

        const carolRef = doc(dbFor(CAROL), `health_reports/${CAROL}`);
        await assertFails(setDoc(carolRef, detailTier(CAROL, { [field]: 'a'.repeat(cap + 1) })));
        await assertFails(setDoc(carolRef, detailTier(CAROL, { [field]: cjkBytes(cap + 1) })));
      });

      it(`health_reports.${field}：欄位不存在或為 null 時照常允許`, async () => {
        const missing = detailTier(BOB);
        delete missing[field];
        await assertSucceeds(setDoc(doc(dbFor(BOB), `health_reports/${BOB}`), missing));
        await assertSucceeds(setDoc(
          doc(dbFor(CAROL), `health_reports/${CAROL}`),
          detailTier(CAROL, { [field]: null }),
        ));
      });
    }

    const sensitiveCaps = [
      ['phone', 16],
      ['medicalInfo', 60],
      ['emergencyContactName', 18],
      ['emergencyContactPhone', 16],
      ['emergencyContactRelation', 12],
    ];
    for (const [field, cap] of sensitiveCaps) {
      it(`health_report_sensitive.${field}：剛好 ${cap} bytes 允許、多 1 byte 被擋（create 與 update）`, async () => {
        const ref = doc(dbFor(BOB), `health_report_sensitive/${BOB}`);
        await assertSucceeds(setDoc(ref, { ...sensitiveTier(BOB), [field]: 'a'.repeat(cap) }));
        await assertSucceeds(updateDoc(ref, { [field]: cjkBytes(cap) }));
        await assertFails(updateDoc(ref, { [field]: 'a'.repeat(cap + 1) }));
        await assertFails(updateDoc(ref, { [field]: cjkBytes(cap + 1) }));

        const carolRef = doc(dbFor(CAROL), `health_report_sensitive/${CAROL}`);
        await assertFails(setDoc(carolRef, { ...sensitiveTier(CAROL), [field]: 'a'.repeat(cap + 1) }));
        await assertFails(setDoc(carolRef, { ...sensitiveTier(CAROL), [field]: cjkBytes(cap + 1) }));
      });

      it(`health_report_sensitive.${field}：欄位不存在或為 null 時照常允許`, async () => {
        const missing = sensitiveTier(BOB);
        delete missing[field];
        await assertSucceeds(setDoc(doc(dbFor(BOB), `health_report_sensitive/${BOB}`), missing));
        await assertSucceeds(setDoc(
          doc(dbFor(CAROL), `health_report_sensitive/${CAROL}`),
          { ...sensitiveTier(CAROL), [field]: null },
        ));
      });
    }

    it('health_report_sensitive.surveySensitive.notes：剛好 75 bytes 允許、多 1 byte 被擋（create 與 update）', async () => {
      const ref = doc(dbFor(BOB), `health_report_sensitive/${BOB}`);
      await assertSucceeds(setDoc(ref, {
        ...sensitiveTier(BOB),
        surveySensitive: { notes: 'a'.repeat(75) },
      }));
      await assertSucceeds(updateDoc(ref, {
        surveySensitive: { notes: cjkBytes(75) },
      }));
      await assertFails(updateDoc(ref, {
        surveySensitive: { notes: 'a'.repeat(76) },
      }));
      await assertFails(updateDoc(ref, {
        surveySensitive: { notes: cjkBytes(76) },
      }));

      const carolRef = doc(dbFor(CAROL), `health_report_sensitive/${CAROL}`);
      await assertFails(setDoc(carolRef, {
        ...sensitiveTier(CAROL),
        surveySensitive: { notes: 'a'.repeat(76) },
      }));
      await assertFails(setDoc(carolRef, {
        ...sensitiveTier(CAROL),
        surveySensitive: { notes: cjkBytes(76) },
      }));
    });

    it('health_report_sensitive.surveySensitive.notes：欄位不存在或為 null 時照常允許', async () => {
      const ref = doc(dbFor(BOB), `health_report_sensitive/${BOB}`);
      await assertSucceeds(setDoc(ref, sensitiveTier(BOB)));
      await assertSucceeds(updateDoc(ref, { surveySensitive: null }));
      await assertSucceeds(updateDoc(ref, { surveySensitive: { vulnerable: ['長者'] } }));
      await assertSucceeds(updateDoc(ref, { surveySensitive: { notes: null } }));
    });

    // SOS 的寫法（sos.dart）：以 merge 寫入姓名、Status、SOS 與五個聯絡／病史欄位，不帶 surveySensitive。
    it('★ SOS 以 merge 寫入兩份文件：寫入後的整份文件在上限內就允許', async () => {
      await assertSucceeds(setDoc(doc(dbFor(ALICE), `health_report_sensitive/${ALICE}`), {
        ...sensitiveTier(ALICE),
        surveySensitive: { vulnerable: ['長者'], notes: cjkBytes(75) },
      }));
      await assertSucceeds(setDoc(
        doc(dbFor(ALICE), `health_report_sensitive/${ALICE}`),
        {
          reporterId: ALICE,
          phone: '0912345678',
          medicalInfo: '盤尼西林過敏',
          emergencyContactName: '王大明',
          emergencyContactPhone: '0987654321',
          emergencyContactRelation: '父親',
        },
        { merge: true },
      ));

      await assertSucceeds(setDoc(doc(dbFor(ALICE), `health_reports/${ALICE}`), detailTier(ALICE)));
      await assertSucceeds(updateDoc(doc(dbFor(ALICE), `health_reports/${ALICE}`), {
        sos: true,
        status: '未宣告',
        reportTime: '2026-10-12T10:05:00.000Z',
      }));
    });

    // App 送出前已在字元邊界截斷，後端不會有超過上限的資料；規則不為這種文件留例外。
    it('update 檢查寫入後的整份文件：沒動到的欄位超過上限也被擋', async () => {
      await testEnv.withSecurityRulesDisabled(async (ctx) => {
        await setDoc(
          doc(ctx.firestore(), `health_reports/${ALICE}`),
          detailTier(ALICE, { name: 'a'.repeat(40) }),
        );
        await setDoc(doc(ctx.firestore(), `health_report_sensitive/${ALICE}`), {
          ...sensitiveTier(ALICE),
          surveySensitive: { notes: '說'.repeat(300) },
        });
      });

      await assertFails(updateDoc(doc(dbFor(ALICE), `health_reports/${ALICE}`), { sos: true, status: '未宣告' }));
      await assertFails(updateDoc(doc(dbFor(ALICE), `health_report_sensitive/${ALICE}`), { phone: '0911111111' }));
    });
  });

  // ADR-0015 / #166：管理後台回填。Administrator 解開 Admin Envelope 後，在管理端的回填閘門
  // （openEnvelopeGate）範圍內，把 health_reports/{uid}、health_report_sensitive/{uid} 與
  // mesh_backfills/{handle} 同一個 batch 整份寫入；仍不能讀取 health_report_sensitive。
  describe('管理後台回填：Administrator 寫入 Detail／Sensitive Tier（#166、ADR-0015）', () => {
    const cjkBytes = (n) => '中'.repeat(Math.floor(n / 3)) + 'a'.repeat(n % 3);
    const detailSurvey = {
      mobility: '需要協助才能移動',
      location: '家中',
      companions: 2,
      housing: '輕微損壞，仍可居住',
      needs: ['飲用水', '醫療協助'],
    };
    const sensitiveSurvey = {
      vulnerable: ['長者'],
      selfVulnerable: ['慢性病患'],
      notes: '三樓樓梯受損，請由後門進入',
    };
    // 一次回填：每次都是新的 Health Report id（UUID v4），detail／sensitive 覆寫部分欄位。
    const backfill = (uid, reportTime, { detail = {}, sensitive = {} } = {}) =>
      adminBackfill(uid, {
        reportTime,
        detail: detailTier(uid, { id: crypto.randomUUID(), ...detail }),
        sensitive: { ...sensitiveTier(uid), ...sensitive },
      });

    it('★ Administrator 可以在閘門內以合法欄位建立與更新 health_reports（含 survey、sos、taskStatus／helperId、acceptedAt／doneAt）', async () => {
      let reportTime = await openEnvelopeGate(BOB);
      await assertSucceeds(backfill(BOB, reportTime, {
        detail: {
          sos: true,
          survey: detailSurvey,
          taskStatus: 'accepted',
          helperId: RESCUER,
          acceptedAt: tsMinutesAgo(60),
          doneAt: null,
        },
      }));
      // 同一個 Handle 較新的回報
      reportTime = await openEnvelopeGate(BOB, { reportTime: tsMinutesAgo(1) });
      await assertSucceeds(backfill(BOB, reportTime, {
        detail: {
          status: '輕傷',
          sos: false,
          description: '擦傷',
          survey: detailSurvey,
          taskStatus: 'waiting',
          helperId: null,
          acceptedAt: null,
          doneAt: null,
        },
      }));
    });

    it('★ 回填帶入的 acceptedAt／doneAt 必須是 timestamp 或 null（#176）', async () => {
      const reportTime = await openEnvelopeGate(BOB);
      await assertFails(backfill(BOB, reportTime, {
        detail: { taskStatus: 'accepted', helperId: RESCUER, acceptedAt: new Date().toISOString() },
      }));
      await assertFails(backfill(BOB, reportTime, {
        detail: { taskStatus: 'done', helperId: RESCUER, acceptedAt: Timestamp.now(), doneAt: Date.now() },
      }));
      await assertSucceeds(backfill(BOB, reportTime, {
        detail: { taskStatus: 'done', helperId: RESCUER, acceptedAt: tsMinutesAgo(3), doneAt: tsMinutesAgo(2) },
      }));
    });

    it('★ Administrator 可以在閘門內以合法欄位建立與更新 health_report_sensitive（含 surveySensitive）', async () => {
      let reportTime = await openEnvelopeGate(BOB);
      await assertSucceeds(backfill(BOB, reportTime, {
        sensitive: { bloodType: 'O 型', surveySensitive: sensitiveSurvey },
      }));
      reportTime = await openEnvelopeGate(BOB, { reportTime: tsMinutesAgo(1) });
      await assertSucceeds(backfill(BOB, reportTime, {
        sensitive: {
          phone: '0911222333',
          bloodType: 'AB 型',
          surveySensitive: { vulnerable: [], selfVulnerable: [], notes: null },
        },
      }));
    });

    it('★ reporterId 與文件 ID 不符被擋（兩份文件、create 與 update）', async () => {
      await assertFails(setDoc(doc(dbFor(ADMIN), 'health_reports/random-id'), detailTier(ALICE)));
      await assertFails(setDoc(doc(dbFor(ADMIN), 'health_report_sensitive/random-id'), sensitiveTier(ALICE)));

      let reportTime = await openEnvelopeGate(BOB);
      await assertFails(backfill(BOB, reportTime, { detail: { reporterId: ALICE } }));
      await assertFails(backfill(BOB, reportTime, { sensitive: { reporterId: ALICE } }));
      await assertSucceeds(backfill(BOB, reportTime));

      reportTime = await openEnvelopeGate(BOB, { reportTime: tsMinutesAgo(1) });
      await assertFails(backfill(BOB, reportTime, { detail: { reporterId: ALICE } }));
      await assertFails(backfill(BOB, reportTime, { sensitive: { reporterId: ALICE } }));
    });

    it('★ 夾帶非法欄位、非法 survey／surveySensitive 或非布林 sos 被擋', async () => {
      const reportTime = await openEnvelopeGate(BOB);
      await assertFails(backfill(BOB, reportTime, { detail: { phone: '0912345678' } }));
      await assertFails(backfill(BOB, reportTime, { detail: { survey: { ...detailSurvey, vulnerable: ['長者'] } } }));
      await assertFails(backfill(BOB, reportTime, { detail: { survey: { ...detailSurvey, notes: '不該進 Detail Tier' } } }));
      await assertFails(backfill(BOB, reportTime, { detail: { sos: 'true' } }));
      await assertFails(backfill(BOB, reportTime, { sensitive: { idNumber: 'A123456789' } }));
      await assertFails(backfill(BOB, reportTime, { sensitive: { surveySensitive: { ...sensitiveSurvey, extra: 'x' } } }));
      await assertSucceeds(backfill(BOB, reportTime, {
        detail: { survey: detailSurvey },
        sensitive: { surveySensitive: sensitiveSurvey },
      }));
    });

    it('★ 超過 UTF-8 位元組上限被擋（Detail Tier 與 Sensitive Tier 的 create 與 update）', async () => {
      // 每次都開在同一個 Handle：閘門不讓同一份回報回填兩次，所以每次開閘門都要是這個 Handle
      // 更新的一份回報（同一秒內連開會被當成同一份）。
      let minutesAgo = 50;
      const nextReport = (uid) => openEnvelopeGate(uid, { reportTime: tsMinutesAgo(minutesAgo--) });
      const capped = async (uid, overLimit, atLimit) => {
        let reportTime = await nextReport(uid);
        for (const over of overLimit) await assertFails(backfill(uid, reportTime, over));
        await assertSucceeds(backfill(uid, reportTime, atLimit));
        reportTime = await nextReport(uid);
        for (const over of overLimit) await assertFails(backfill(uid, reportTime, over));
      };

      for (const [field, cap] of [['name', 18], ['area', 30]]) {
        await capped(
          `uid-cap-detail-${field}`,
          [{ detail: { [field]: 'a'.repeat(cap + 1) } }, { detail: { [field]: cjkBytes(cap + 1) } }],
          { detail: { [field]: cjkBytes(cap) } },
        );
      }

      for (const [field, cap] of [
        ['phone', 16],
        ['medicalInfo', 60],
        ['emergencyContactName', 18],
        ['emergencyContactPhone', 16],
        ['emergencyContactRelation', 12],
      ]) {
        await capped(
          `uid-cap-sensitive-${field}`,
          [{ sensitive: { [field]: 'a'.repeat(cap + 1) } }, { sensitive: { [field]: cjkBytes(cap + 1) } }],
          { sensitive: { [field]: cjkBytes(cap) } },
        );
      }

      await capped(
        CAROL,
        [
          { sensitive: { surveySensitive: { notes: 'a'.repeat(76) } } },
          { sensitive: { surveySensitive: { notes: cjkBytes(76) } } },
        ],
        { sensitive: { surveySensitive: { notes: cjkBytes(75) } } },
      );

      // 回填是整份覆寫：既有文件含超長資料時，只改其他欄位而不截斷超長欄位也會被擋。
      await testEnv.withSecurityRulesDisabled(async (ctx) => {
        await setDoc(doc(ctx.firestore(), `health_reports/${ALICE}`), detailTier(ALICE, { name: 'a'.repeat(40) }));
      });
      const reportTime = await nextReport(ALICE);
      const db = dbFor(ADMIN);
      const partial = writeBatch(db);
      partial.update(doc(db, `health_reports/${ALICE}`), { status: '輕傷', id: crypto.randomUUID() });
      partial.set(doc(db, `health_report_sensitive/${ALICE}`), sensitiveTier(ALICE));
      partial.set(doc(db, `mesh_backfills/${GATE_HANDLE}`), {
        reportTime, outcome: 'backfilled', uid: ALICE, processedAt: serverTimestamp(), processedBy: ADMIN,
      });
      await assertFails(partial.commit());
      await assertSucceeds(backfill(ALICE, reportTime, { detail: { name: '陳小明' } }));
    });

    it('★ 非 Administrator（一般帳號、Verified Rescuer、未登入）不能寫別人的文件', async () => {
      for (const db of [dbFor(BOB), dbFor(RESCUER), anonDb()]) {
        await assertFails(setDoc(doc(db, `health_reports/${CAROL}`), detailTier(CAROL)));
        await assertFails(setDoc(doc(db, `health_report_sensitive/${CAROL}`), sensitiveTier(CAROL)));
      }
      await seed(ALICE);
      for (const db of [dbFor(BOB), dbFor(RESCUER), anonDb()]) {
        await assertFails(setDoc(doc(db, `health_reports/${ALICE}`), detailTier(ALICE, { status: '安全' })));
        await assertFails(setDoc(doc(db, `health_report_sensitive/${ALICE}`), sensitiveTier(ALICE)));
      }
    });

    it('★ Administrator 仍然讀不到 health_report_sensitive，也不能刪除這兩份文件', async () => {
      const reportTime = await openEnvelopeGate(BOB);
      await assertSucceeds(backfill(BOB, reportTime));

      await assertFails(sensitiveOf(ADMIN, BOB));
      await assertFails(getDocs(collection(dbFor(ADMIN), 'health_report_sensitive')));
      await assertFails(deleteDoc(doc(dbFor(ADMIN), `health_reports/${BOB}`)));
      await assertFails(deleteDoc(doc(dbFor(ADMIN), `health_report_sensitive/${BOB}`)));
    });

    it('★ 實際流程：Administrator 回填並帶入 task/current 的進度後，Rescuer 與接下任務的 Verified Rescuer 照常讀得到', async () => {
      const reportTime = await openEnvelopeGate(BOB);
      await assertSucceeds(backfill(BOB, reportTime, {
        detail: { sos: true, survey: detailSurvey, taskStatus: 'accepted', helperId: RESCUER },
        sensitive: { surveySensitive: sensitiveSurvey },
      }));

      await assertSucceeds(getDoc(doc(dbFor(CAROL), `health_reports/${BOB}`)));
      await assertFails(sensitiveOf(CAROL, BOB));
      await assertSucceeds(sensitiveOf(RESCUER, BOB));
    });

    // 管理端的回填閘門（線上規則的 envelopeGate／envelopeScope／envelopeTriplet）。
    describe('回填閘門（admin_deployment_policies/production-envelope）', () => {
      it('★ 沒有閘門時，Administrator 也不能回填', async () => {
        await assertFails(backfill(BOB, tsMinutesAgo(5)));
      });

      it('★ 閘門關閉、過期、還沒開始、超過 60 分鐘，或對象、核准編號、keyId 不符時被擋', async () => {
        const now = Date.now();
        const at = (minutes) => Timestamp.fromMillis(now + minutes * 60_000);
        const closed = [
          { enabled: false },
          { schemaVersion: 2 },
          { adminUid: CAROL },
          { reporterUid: CAROL },
          { reporterHandle: 'ffffffffffff' },
          { approvalId: 'prod-notice-not-for-envelope' },
          { keyId: 2 },
          { issuedAt: at(-90), expiresAt: at(-30) },
          { issuedAt: at(5), expiresAt: at(30) },
          { issuedAt: at(-1), expiresAt: at(61) },
          // mesh 回報早於閘門允許的最早回報時間
          { minimumReportTime: at(-1) },
        ];
        for (const gate of closed) {
          const reportTime = await openEnvelopeGate(BOB, gate);
          try {
            await assertFails(backfill(BOB, reportTime));
          } catch (e) {
            throw new Error(`閘門 ${JSON.stringify(gate)} 應該擋下回填：${e.message}`);
          }
        }
        await assertSucceeds(backfill(BOB, await openEnvelopeGate(BOB)));
      });

      it('★ Administrator 不能回填自己的帳號', async () => {
        const reportTime = await openEnvelopeGate(ADMIN);
        await assertFails(backfill(ADMIN, reportTime));
      });

      it('★ 三份文件要在同一個 batch 寫齊，mesh_backfills 要對得上這份 mesh 回報', async () => {
        const reportTime = await openEnvelopeGate(BOB);
        const detail = detailTier(BOB, { id: crypto.randomUUID() });
        const sensitive = sensitiveTier(BOB);
        await assertFails(setDoc(doc(dbFor(ADMIN), `health_reports/${BOB}`), detail));
        await assertFails(setDoc(doc(dbFor(ADMIN), `health_report_sensitive/${BOB}`), sensitive));

        const db = dbFor(ADMIN);
        const withoutAudit = writeBatch(db);
        withoutAudit.set(doc(db, `health_reports/${BOB}`), detail);
        withoutAudit.set(doc(db, `health_report_sensitive/${BOB}`), sensitive);
        await assertFails(withoutAudit.commit());

        await assertFails(adminBackfill(BOB, { reportTime: tsMinutesAgo(4), detail, sensitive }));
        await assertFails(adminBackfill(BOB, { reportTime, detail, sensitive, audit: { uid: CAROL } }));
        await assertFails(adminBackfill(BOB, { reportTime, detail, sensitive, audit: { outcome: 'backend_newer' } }));
        await assertSucceeds(adminBackfill(BOB, { reportTime, detail, sensitive }));
      });

      it('★ 同一份 mesh 回報回填過就不能再回填；Health Report id 必須是新的 UUID v4', async () => {
        let reportTime = await openEnvelopeGate(BOB);
        await assertFails(backfill(BOB, reportTime, { detail: { id: `report-${BOB}` } }));
        await assertFails(backfill(BOB, reportTime, { detail: { id: crypto.randomUUID().toUpperCase() } }));
        const id = crypto.randomUUID();
        await assertSucceeds(backfill(BOB, reportTime, { detail: { id } }));
        await assertFails(backfill(BOB, reportTime));

        reportTime = await openEnvelopeGate(BOB, { reportTime: tsMinutesAgo(1) });
        await assertFails(backfill(BOB, reportTime, { detail: { id } }));
        await assertSucceeds(backfill(BOB, reportTime));
      });

      it('★ 回填之後，Administrator 可以把任務進度同步成 task/current 的那份（同一份回報）', async () => {
        const reportTime = await openEnvelopeGate(BOB);
        await assertSucceeds(backfill(BOB, reportTime, {
          detail: { taskStatus: 'waiting', helperId: null, acceptedAt: null, doneAt: null },
        }));
        const acceptedAt = tsMinutesAgo(3);
        const doneAt = tsMinutesAgo(2);
        const seedTask = (taskReportTime) => testEnv.withSecurityRulesDisabled(async (ctx) => {
          await setDoc(doc(ctx.firestore(), `mesh_reports/${GATE_HANDLE}/task/current`), {
            taskStatus: 'done', helperId: RESCUER, reportTime: taskReportTime, updatedAt: Timestamp.now(), acceptedAt, doneAt,
          });
        });
        const ref = doc(dbFor(ADMIN), `health_reports/${BOB}`);
        const synced = { taskStatus: 'done', helperId: RESCUER, acceptedAt, doneAt };

        // task/current 是較舊回報的進度
        await seedTask(tsMinutesAgo(10));
        await assertFails(updateDoc(ref, synced));

        await seedTask(reportTime);
        await assertFails(updateDoc(ref, { ...synced, helperId: CAROL }));
        await assertFails(updateDoc(ref, { ...synced, doneAt: tsMinutesAgo(1) }));
        await assertFails(updateDoc(ref, { ...synced, status: '安全' }));
        await assertFails(updateDoc(doc(dbFor(CAROL), `health_reports/${BOB}`), synced));
        await assertSucceeds(updateDoc(ref, synced));
      });
    });
  });
});

describe('rescuers（issue #33：救援者身分不可自我提權）', () => {
  it('★ 使用者不可把自己登記為救援者', async () => {
    await assertFails(setDoc(doc(dbFor(BOB), `rescuers/${BOB}`), { grantedAt: new Date() }));
  });

  it('★ 救援者也不可替他人授權', async () => {
    await assertFails(
      setDoc(doc(dbFor(RESCUER), `rescuers/${BOB}`), { grantedAt: new Date() }),
    );
  });

  it('救援者不可改動或撤銷自己的身分文件', async () => {
    await assertFails(updateDoc(doc(dbFor(RESCUER), `rescuers/${RESCUER}`), { extra: 1 }));
    await assertFails(deleteDoc(doc(dbFor(RESCUER), `rescuers/${RESCUER}`)));
  });

  it('★ 在 users 文件自填 role 不會取得 Sensitive Tier 讀取權', async () => {
    // 就算 Bob 接下了 Alice 的任務，自填的 role 也不算 Verified Rescuer。
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), `health_reports/${ALICE}`), {
        reporterId: ALICE,
        status: '重傷',
        taskStatus: 'accepted',
        helperId: BOB,
      });
      await setDoc(doc(ctx.firestore(), `health_report_sensitive/${ALICE}`), {
        reporterId: ALICE,
        phone: '0912345678',
      });
    });
    const db = dbFor(BOB);
    await assertSucceeds(setDoc(doc(db, `users/${BOB}`), { id: BOB, role: 'rescuer' }));
    await assertFails(getDoc(doc(db, `health_report_sensitive/${ALICE}`)));
  });

  it('使用者可讀自己的救援者身分文件（供 App 判斷顯示）', async () => {
    await assertSucceeds(getDoc(doc(dbFor(RESCUER), `rescuers/${RESCUER}`)));
    await assertSucceeds(getDoc(doc(dbFor(BOB), `rescuers/${BOB}`)));
  });

  it('不可讀取他人的救援者身分文件', async () => {
    await assertFails(getDoc(doc(dbFor(BOB), `rescuers/${RESCUER}`)));
  });
});

describe('admins（#109：Administrator 身分不可自我提權）', () => {
  it('本人可讀自己的 Administrator 身分文件（供 App 判斷顯示）', async () => {
    await assertSucceeds(getDoc(doc(dbFor(ADMIN), `admins/${ADMIN}`)));
    // 不是 Administrator 的人查自己也要能查（文件不存在）
    await assertSucceeds(getDoc(doc(dbFor(BOB), `admins/${BOB}`)));
  });

  it('★ 不可讀取他人的 Administrator 身分文件（名單不外流）', async () => {
    await assertFails(getDoc(doc(dbFor(BOB), `admins/${ADMIN}`)));
    await assertFails(getDoc(doc(dbFor(RESCUER), `admins/${ADMIN}`)));
    await assertFails(getDocs(collection(dbFor(BOB), 'admins')));
  });

  it('未登入不可讀', async () => {
    await assertFails(getDoc(doc(anonDb(), `admins/${ADMIN}`)));
  });

  it('★ 使用者不可把自己登記為 Administrator', async () => {
    await assertFails(setDoc(doc(dbFor(BOB), `admins/${BOB}`), { grantedAt: new Date() }));
    await assertFails(setDoc(doc(dbFor(BOB), `admins/${BOB}`), {}));
  });

  it('★ Verified Rescuer 不可把自己登記為 Administrator', async () => {
    await assertFails(setDoc(doc(dbFor(RESCUER), `admins/${RESCUER}`), { grantedAt: new Date() }));
  });

  it('★ Administrator 也不可替他人授權', async () => {
    await assertFails(setDoc(doc(dbFor(ADMIN), `admins/${BOB}`), { grantedAt: new Date() }));
  });

  it('Administrator 不可改動或撤銷自己的身分文件', async () => {
    await assertFails(updateDoc(doc(dbFor(ADMIN), `admins/${ADMIN}`), { extra: 1 }));
    await assertFails(deleteDoc(doc(dbFor(ADMIN), `admins/${ADMIN}`)));
  });

  it('Administrator 不可刪除他人的身分文件', async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), `admins/${CAROL}`), { grantedAt: new Date() });
    });
    await assertFails(deleteDoc(doc(dbFor(ADMIN), `admins/${CAROL}`)));
    await assertFails(deleteDoc(doc(dbFor(BOB), `admins/${CAROL}`)));
  });

  it('未登入不可寫', async () => {
    await assertFails(setDoc(doc(anonDb(), `admins/${BOB}`), { grantedAt: new Date() }));
  });

  it('★ Administrator 不會被當成 Verified Rescuer：接下任務也讀不到 Sensitive Tier', async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), `health_reports/${ALICE}`), {
        reporterId: ALICE,
        status: '重傷',
        taskStatus: 'accepted',
        helperId: ADMIN,
      });
      await setDoc(doc(ctx.firestore(), `health_report_sensitive/${ALICE}`), {
        reporterId: ALICE,
        phone: '0912345678',
      });
    });
    await assertFails(getDoc(doc(dbFor(ADMIN), `health_report_sensitive/${ALICE}`)));

    // 對照組：同一個帳號另外被列為 Verified Rescuer 後就讀得到，
    // 所以上面讀不到只能是因為 Administrator 身分不算 Verified Rescuer。
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), `rescuers/${ADMIN}`), { grantedAt: new Date() });
    });
    await assertSucceeds(getDoc(doc(dbFor(ADMIN), `health_report_sensitive/${ALICE}`)));
  });
});

// 測試用的 bytes 欄位：長度 n、內容固定。
const bytesOf = (n, fill = 7) => Bytes.fromUint8Array(new Uint8Array(n).fill(fill));

// reporter_handles/{uid}/installations/{reporterHandle}（#110、docs/MESH_GATEWAY.md 5.3）
describe('reporter_handles（#110：Reporter Handle 與帳號的對應只給 Administrator 與本人）', () => {
  const HANDLE = 'a1b2c3d4e5f6';
  const pathOf = (uid, handle = HANDLE) => `reporter_handles/${uid}/installations/${handle}`;
  const installation = (handle = HANDLE, extra = {}) => ({
    reporterHandle: handle,
    signingPublicKey: bytesOf(32),
    noticePublicKey: bytesOf(32, 9),
    registeredAt: serverTimestamp(),
    ...extra,
  });
  const register = (uid, handle = HANDLE, data = installation(handle)) =>
    setDoc(doc(dbFor(uid), pathOf(uid, handle)), data);
  // 以後台身分鋪底：Alice 已在有網路時登記過這支手機
  const seed = async (uid = ALICE, handle = HANDLE) => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), pathOf(uid, handle)), {
        reporterHandle: handle,
        signingPublicKey: bytesOf(32),
        noticePublicKey: bytesOf(32, 9),
        registeredAt: Timestamp.now(),
      });
    });
  };

  describe('寫入', () => {
    it('★ 本人可以在自己的 uid 底下登記（registeredAt 用伺服器時間）', async () => {
      await assertSucceeds(register(ALICE));
    });

    it('★ 本人可以重複登記同一份（App 每次啟動整份覆寫）', async () => {
      await seed();
      await assertSucceeds(register(ALICE));
      await assertSucceeds(register(ALICE));
    });

    it('一個帳號可以登記多支手機', async () => {
      await seed();
      await assertSucceeds(register(ALICE, '0123456789ab'));
    });

    it('同一個 Handle 可以出現在不同 uid 底下（一支手機先後登入不同帳號）', async () => {
      await seed(ALICE);
      await assertSucceeds(register(BOB));
    });

    it('★ 不能寫在別人的 uid 底下', async () => {
      await assertFails(setDoc(doc(dbFor(BOB), pathOf(ALICE)), installation()));
    });

    it('Administrator 也不能替別人登記', async () => {
      await assertFails(setDoc(doc(dbFor(ADMIN), pathOf(ALICE)), installation()));
    });

    it('未登入不能寫', async () => {
      await assertFails(setDoc(doc(anonDb(), pathOf(ALICE)), installation()));
    });

    it('不能夾帶多餘欄位', async () => {
      await assertFails(register(ALICE, HANDLE, installation(HANDLE, { name: 'Alice' })));
    });

    it('不能缺欄位', async () => {
      const { signingPublicKey, ...withoutKey } = installation();
      await assertFails(register(ALICE, HANDLE, withoutKey));
      const { registeredAt, ...withoutTime } = installation();
      await assertFails(register(ALICE, HANDLE, withoutTime));
    });

    it('★ signingPublicKey 必須剛好 32 bytes', async () => {
      await assertFails(register(ALICE, HANDLE, installation(HANDLE, { signingPublicKey: bytesOf(31) })));
      await assertFails(register(ALICE, HANDLE, installation(HANDLE, { signingPublicKey: bytesOf(33) })));
    });

    it('signingPublicKey 必須是 bytes', async () => {
      await assertFails(register(ALICE, HANDLE, installation(HANDLE, { signingPublicKey: 'ab'.repeat(32) })));
      await assertFails(register(ALICE, HANDLE, installation(HANDLE, { signingPublicKey: Array(32).fill(7) })));
    });

    // Admin Notice 的收件公鑰（#140、docs/ADMIN_NOTICE_V1.md 收件者加密金鑰）：管理後台用它加密定向公告。
    it('★ 缺少 noticePublicKey 被擋（必填，比照 ADR-0008 所有裝置一起更新）', async () => {
      const { noticePublicKey, ...withoutNoticeKey } = installation();
      await assertFails(register(ALICE, HANDLE, withoutNoticeKey));
    });

    it('★ noticePublicKey 必須剛好 32 bytes', async () => {
      await assertFails(register(ALICE, HANDLE, installation(HANDLE, { noticePublicKey: bytesOf(31) })));
      await assertFails(register(ALICE, HANDLE, installation(HANDLE, { noticePublicKey: bytesOf(33) })));
      await assertFails(register(ALICE, HANDLE, installation(HANDLE, { noticePublicKey: bytesOf(0) })));
    });

    it('noticePublicKey 必須是 bytes', async () => {
      await assertFails(register(ALICE, HANDLE, installation(HANDLE, { noticePublicKey: 'ab'.repeat(32) })));
      await assertFails(register(ALICE, HANDLE, installation(HANDLE, { noticePublicKey: Array(32).fill(9) })));
      await assertFails(register(ALICE, HANDLE, installation(HANDLE, { noticePublicKey: null })));
    });

    it('Handle 必須是小寫 12 碼十六進位', async () => {
      for (const bad of ['A1B2C3D4E5F6', 'a1b2c3d4e5f', 'a1b2c3d4e5f6a', 'g1b2c3d4e5f6']) {
        await assertFails(register(ALICE, bad, installation(bad)));
      }
    });

    it('★ reporterHandle 必須等於文件 ID', async () => {
      await assertFails(register(ALICE, HANDLE, installation('0123456789ab')));
    });

    it('registeredAt 必須是伺服器時間', async () => {
      await assertFails(register(ALICE, HANDLE, installation(HANDLE, { registeredAt: Timestamp.now() })));
      await assertFails(register(ALICE, HANDLE, installation(HANDLE, { registeredAt: new Date() })));
    });
  });

  describe('讀取', () => {
    it('★ Administrator 與本人讀得到', async () => {
      await seed();
      await assertSucceeds(getDoc(doc(dbFor(ADMIN), pathOf(ALICE))));
      await assertSucceeds(getDoc(doc(dbFor(ALICE), pathOf(ALICE))));
      await assertSucceeds(getDocs(collection(dbFor(ALICE), `reporter_handles/${ALICE}/installations`)));
    });

    it('★ 其他登入者讀不到，Verified Rescuer 也一樣（不是 Administrator）', async () => {
      await seed();
      await assertFails(getDoc(doc(dbFor(BOB), pathOf(ALICE))));
      await assertFails(getDoc(doc(dbFor(RESCUER), pathOf(ALICE))));
      await assertFails(getDocs(collection(dbFor(BOB), `reporter_handles/${ALICE}/installations`)));
    });

    it('未登入讀不到', async () => {
      await seed();
      await assertFails(getDoc(doc(anonDb(), pathOf(ALICE))));
    });

    // 管理後台的去重流程（docs/MESH_GATEWAY.md 第 8 節）：由 Handle 反查 uid。
    it('★ Administrator 可以用 collection group 查詢由 Handle 找出 uid', async () => {
      await seed(ALICE);
      await seed(BOB, '0123456789ab');
      const snap = await assertSucceeds(getDocs(query(
        collectionGroup(dbFor(ADMIN), 'installations'),
        where('reporterHandle', '==', HANDLE),
      )));
      const owners = snap.docs.map((d) => d.ref.parent.parent.id);
      if (owners.length !== 1 || owners[0] !== ALICE) {
        throw new Error(`查到的 uid 不對：${JSON.stringify(owners)}`);
      }
    });

    it('★ 非 Administrator 不能用 collection group 查詢，Verified Rescuer 也一樣', async () => {
      await seed();
      for (const db of [dbFor(BOB), dbFor(ALICE), dbFor(RESCUER), anonDb()]) {
        await assertFails(getDocs(query(
          collectionGroup(db, 'installations'),
          where('reporterHandle', '==', HANDLE),
        )));
      }
    });
  });

  describe('刪除', () => {
    it('Administrator 與本人可以刪', async () => {
      await seed();
      await assertSucceeds(deleteDoc(doc(dbFor(ALICE), pathOf(ALICE))));
      await seed();
      await assertSucceeds(deleteDoc(doc(dbFor(ADMIN), pathOf(ALICE))));
    });

    it('其他人不能刪', async () => {
      await seed();
      await assertFails(deleteDoc(doc(dbFor(BOB), pathOf(ALICE))));
      await assertFails(deleteDoc(doc(dbFor(RESCUER), pathOf(ALICE))));
      await assertFails(deleteDoc(doc(anonDb(), pathOf(ALICE))));
    });
  });
});

// mesh_reports/{reporterHandle}（#111、docs/MESH_GATEWAY.md 5.2）：Gateway 代傳的 Broadcast Tier。
// 情境：Alice（無網路的 Reporter）的回報經 mesh 到達 Carol（有網路的 Gateway），由 Carol 寫入。
describe('mesh_reports（#111：Gateway 代傳的 Health Report，只給 Administrator 讀）', () => {
  const GATEWAY = CAROL;
  const OTHER_GATEWAY = BOB;
  const HANDLE = 'a1b2c3d4e5f6';
  // reportTime 是 Reporter 手機的時鐘，精度到秒
  const minutesFromNow = (m) =>
    Timestamp.fromMillis(Math.floor((Date.now() + m * 60_000) / 1000) * 1000);
  const meshReport = (extra = {}) => ({
    schemaVersion: 3,
    reporterHandle: HANDLE,
    status: '未宣告',
    sos: true,
    lat: 25.033,
    lng: 121.5654,
    reportTime: minutesFromNow(-1),
    uploadedAt: serverTimestamp(),
    gatewayUid: GATEWAY,
    senderPeerId: '0123456789abcdef',
    rawPacket: bytesOf(512),
    announcement: bytesOf(256, 9),
    adminEnvelope: bytesOf(369, 5),
    ...extra,
  });
  const upload = (data, uid = GATEWAY, handle = HANDLE) =>
    setDoc(doc(dbFor(uid), `mesh_reports/${handle}`), data);
  const uploadFails = (extra) => assertFails(upload(meshReport(extra)));
  // 以後台身分鋪底：Carol 已經寫入 Alice 一份 reportTime 為 at 的回報
  const seed = async (at = minutesFromNow(-5)) => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), `mesh_reports/${HANDLE}`), {
        ...meshReport({ reportTime: at }),
        uploadedAt: Timestamp.now(),
      });
    });
    return at;
  };
  const reportRef = (db) => doc(db, `mesh_reports/${HANDLE}`);

  describe('讀取與刪除', () => {
    it('★ 只有 Administrator 讀得到（單筆與整個 collection）', async () => {
      await seed();
      await assertSucceeds(getDoc(reportRef(dbFor(ADMIN))));
      await assertSucceeds(getDocs(collection(dbFor(ADMIN), 'mesh_reports')));
    });

    it('★ 寫入的 Gateway、一般登入者、Verified Rescuer、未登入都讀不到', async () => {
      await seed();
      for (const db of [dbFor(GATEWAY), dbFor(ALICE), dbFor(RESCUER), anonDb()]) {
        await assertFails(getDoc(reportRef(db)));
        await assertFails(getDocs(collection(db, 'mesh_reports')));
      }
    });

    it('只有 Administrator 能刪', async () => {
      await seed();
      for (const db of [dbFor(GATEWAY), dbFor(ALICE), dbFor(RESCUER), anonDb()]) {
        await assertFails(deleteDoc(reportRef(db)));
      }
      await assertSucceeds(deleteDoc(reportRef(dbFor(ADMIN))));
    });
  });

  describe('建立', () => {
    it('★ 格式正確的文件可以建立（未宣告 + SOS）', async () => {
      await assertSucceeds(upload(meshReport()));
    });

    it('沒有位置時 lat、lng 都是 null；announcement 可以是 null', async () => {
      await assertSucceeds(upload(meshReport({ lat: null, lng: null, announcement: null })));
    });

    it('座標是整數也可以，地球的邊界也合法', async () => {
      await assertSucceeds(upload(meshReport({ lat: 25, lng: 121 })));
      await assertSucceeds(upload(meshReport({ reporterHandle: 'a1b2c3d4e5f0', lat: -90, lng: 180 }), GATEWAY, 'a1b2c3d4e5f0'));
      await assertSucceeds(upload(meshReport({ reporterHandle: 'a1b2c3d4e5f1', lat: 90, lng: -180 }), GATEWAY, 'a1b2c3d4e5f1'));
    });

    it('Status 與 SOS 的其他合法組合都可以建立（ADR-0004）', async () => {
      const combos = [
        ['輕傷', true], ['重傷', true], ['安全', false], ['輕傷', false], ['重傷', false],
      ];
      // 每個組合各寫一份新的 Handle，都是 create
      for (const [i, [status, sos]] of combos.entries()) {
        const handle = `a1b2c3d4e5f${i}`;
        await assertSucceeds(upload(meshReport({ reporterHandle: handle, status, sos }), GATEWAY, handle));
      }
    });

    it('★ gatewayUid 不是自己被擋', async () => {
      await assertFails(upload(meshReport({ gatewayUid: OTHER_GATEWAY })));
      await assertFails(upload(meshReport(), OTHER_GATEWAY));
    });

    it('未登入被擋', async () => {
      await assertFails(setDoc(reportRef(anonDb()), meshReport()));
      await assertFails(setDoc(reportRef(anonDb()), meshReport({ gatewayUid: null })));
    });

    it('多餘欄位被擋', async () => {
      await uploadFails({ name: 'Alice' });
      // schemaVersion 1 的 geohash 欄位已經換成 lat／lng（ADR-0008）
      await uploadFails({ geohash: 'wsqqqm' });
    });

    it('缺欄位被擋（lat、lng、announcement 沒有值也要寫 null）', async () => {
      for (const field of ['lat', 'lng', 'announcement', 'senderPeerId', 'rawPacket', 'schemaVersion', 'adminEnvelope']) {
        const { [field]: _, ...rest } = meshReport();
        await assertFails(upload(rest));
      }
    });

    it('非法 Status 被擋', async () => {
      await uploadFails({ status: '受傷' });
      await uploadFails({ status: 'safe', sos: false });
      await uploadFails({ status: null });
    });

    it('★ 「安全」帶 SOS 被擋', async () => {
      await uploadFails({ status: '安全', sos: true });
    });

    it('★ 「未宣告」不帶 SOS 被擋', async () => {
      await uploadFails({ status: '未宣告', sos: false });
    });

    it('sos 必須是布林值', async () => {
      await uploadFails({ sos: 'true' });
      await uploadFails({ sos: null });
    });

    it('★ 只有一個座標、座標不是數字或超出地球範圍被擋', async () => {
      await uploadFails({ lat: null });
      await uploadFails({ lng: null });
      await uploadFails({ lat: '25.033' });
      await uploadFails({ lng: true });
      await uploadFails({ lat: 90.0000001 });
      await uploadFails({ lat: -90.0000001 });
      await uploadFails({ lng: 180.0000001 });
      await uploadFails({ lng: -180.0000001 });
    });

    it('★ Handle 格式錯誤或不等於文件 ID 被擋', async () => {
      for (const bad of ['A1B2C3D4E5F6', 'a1b2c3d4e5f']) {
        await assertFails(upload(meshReport({ reporterHandle: bad }), GATEWAY, bad));
      }
      await uploadFails({ reporterHandle: '0123456789ab' });
    });

    it('★ schemaVersion 必須是 3（舊版 Gateway 的 schemaVersion 2 與 geohash 文件都被擋）', async () => {
      await uploadFails({ schemaVersion: 1 });
      await uploadFails({ schemaVersion: 2 });
      await uploadFails({ schemaVersion: 4 });
      await uploadFails({ schemaVersion: '3' });
      const { adminEnvelope: _env, ...v2 } = meshReport();
      await assertFails(upload({ ...v2, schemaVersion: 2 }));
      const { lat: _lat, lng: _lng, ...v1Base } = v2;
      await assertFails(upload({ ...v1Base, schemaVersion: 1, geohash: 'wsqqqm' }));
    });

    it('★ adminEnvelope 必須是剛好 369 bytes 的 bytes', async () => {
      await uploadFails({ adminEnvelope: bytesOf(368) });
      await uploadFails({ adminEnvelope: bytesOf(370) });
      await uploadFails({ adminEnvelope: bytesOf(0) });
      await uploadFails({ adminEnvelope: 'deadbeef' });
      await uploadFails({ adminEnvelope: null });
    });

    it('uploadedAt 必須是伺服器時間', async () => {
      await uploadFails({ uploadedAt: Timestamp.now() });
      await uploadFails({ uploadedAt: minutesFromNow(-1) });
    });

    it('★ reportTime 比伺服器時間晚 10 分鐘以上被擋，10 分鐘內可以', async () => {
      await uploadFails({ reportTime: minutesFromNow(11) });
      await assertSucceeds(upload(meshReport({ reportTime: minutesFromNow(9) })));
    });

    it('★ reportTime 比伺服器時間早 2 小時 10 分鐘以上被擋，以內可以', async () => {
      await uploadFails({ reportTime: minutesFromNow(-131) });
      await assertSucceeds(upload(meshReport({ reportTime: minutesFromNow(-129) })));
    });

    it('reportTime 必須是 timestamp', async () => {
      await uploadFails({ reportTime: new Date().toISOString() });
      await uploadFails({ reportTime: Date.now() });
    });

    it('rawPacket 超過 1 KB 被擋，剛好 1 KB 可以', async () => {
      await uploadFails({ rawPacket: bytesOf(1025) });
      await assertSucceeds(upload(meshReport({ rawPacket: bytesOf(1024) })));
    });

    it('announcement 超過 1 KB 被擋，剛好 1 KB 可以', async () => {
      await uploadFails({ announcement: bytesOf(1025) });
      await assertSucceeds(upload(meshReport({ announcement: bytesOf(1024) })));
    });

    it('rawPacket、announcement 必須是 bytes', async () => {
      await uploadFails({ rawPacket: 'deadbeef' });
      await uploadFails({ rawPacket: null });
      await uploadFails({ announcement: 'deadbeef' });
    });

    it('senderPeerId 必須是 16 個小寫十六進位字元', async () => {
      for (const bad of ['0123456789ABCDEF', '0123456789abcde', '0123456789abcdef0', 'g123456789abcdef']) {
        await uploadFails({ senderPeerId: bad });
      }
      await uploadFails({ senderPeerId: 1234567890123456 });
    });
  });

  describe('更新（每個 Handle 只保留最新的一份）', () => {
    it('★ reportTime 相同被擋（包括同一秒內的第二份回報）', async () => {
      const at = await seed();
      await assertFails(upload(meshReport({ reportTime: at, status: '安全', sos: false })));
    });

    it('★ reportTime 較舊被擋：慢一步的 Gateway 不會蓋掉較新的回報', async () => {
      const at = await seed();
      const older = Timestamp.fromMillis(at.toMillis() - 1000);
      await assertFails(upload(meshReport({ reportTime: older })));
      await assertFails(upload(meshReport({ reportTime: older, gatewayUid: OTHER_GATEWAY }), OTHER_GATEWAY));
    });

    it('★ reportTime 嚴格遞增可以更新', async () => {
      const at = await seed();
      const newer = Timestamp.fromMillis(at.toMillis() + 1000);
      await assertSucceeds(upload(meshReport({ reportTime: newer, status: '安全', sos: false })));
    });

    it('★ 換另一支 Gateway 寫入較新的回報也可以，gatewayUid 改成新的寫入者', async () => {
      await seed();
      await assertSucceeds(upload(
        meshReport({ reportTime: minutesFromNow(0), gatewayUid: OTHER_GATEWAY }),
        OTHER_GATEWAY,
      ));
      const snap = await getDoc(reportRef(dbFor(ADMIN)));
      if (snap.data().gatewayUid !== OTHER_GATEWAY) {
        throw new Error(`gatewayUid 沒有換成新的寫入者：${snap.data().gatewayUid}`);
      }
    });

    it('更新時也不能冒用別人的 gatewayUid', async () => {
      await seed();
      await assertFails(upload(meshReport({ reportTime: minutesFromNow(0), gatewayUid: OTHER_GATEWAY })));
    });

    it('較新但格式不對的回報仍被擋', async () => {
      await seed();
      await assertFails(upload(meshReport({ reportTime: minutesFromNow(0), status: '安全', sos: true })));
    });

    it('實際流程：Alice 舉起 SOS → 撤回 SOS，同一份文件更新為不帶 SOS', async () => {
      await assertSucceeds(upload(meshReport({ reportTime: minutesFromNow(-2) })));
      await assertSucceeds(upload(meshReport({ reportTime: minutesFromNow(-1), status: '安全', sos: false })));
      const snap = await getDoc(reportRef(dbFor(ADMIN)));
      if (snap.data().sos !== false || snap.data().status !== '安全') {
        throw new Error(`沒有更新成撤回 SOS：${JSON.stringify(snap.data())}`);
      }
    });
  });

  // mesh_reports/{handle}/task/current（#163、#176、docs/ADMIN_ENVELOPE_V1.md 第 11 節）：
  // Rescuer 在 mesh 上接下、完成或放棄 BLE 任務時寫入的進度與按下的時間，只給 Administrator 讀。
  describe('task/current（#163：mesh 任務進度，只給 Administrator 讀）', () => {
    const taskRef = (db, handle = HANDLE, docId = 'current') =>
      doc(db, `mesh_reports/${handle}/task/${docId}`);
    // Helper 按下的時間（#176）：接受時記 acceptedAt，完成時另記 doneAt，放棄時兩者都清掉。
    const ACCEPTED_AT = minutesFromNow(-3);
    const DONE_AT = minutesFromNow(-1);
    const taskDoc = (extra = {}) => {
      const status = extra.taskStatus ?? 'accepted';
      return {
        taskStatus: 'accepted',
        helperId: BOB,
        reportTime: minutesFromNow(-5),
        updatedAt: serverTimestamp(),
        acceptedAt: status === 'waiting' ? null : ACCEPTED_AT,
        doneAt: status === 'done' ? DONE_AT : null,
        ...extra,
      };
    };
    const writeTask = (data, uid = BOB, handle = HANDLE, docId = 'current') =>
      setDoc(taskRef(dbFor(uid), handle, docId), data);
    const seedTask = async (extra = {}) => {
      const reportTime = extra.reportTime ?? minutesFromNow(-5);
      await testEnv.withSecurityRulesDisabled(async (ctx) => {
        await setDoc(taskRef(ctx.firestore()), {
          ...taskDoc({ ...extra, reportTime }),
          updatedAt: Timestamp.now(),
        });
      });
      return reportTime;
    };

    describe('讀取與刪除', () => {
      it('★ 只有 Administrator 讀得到（單筆與整個 subcollection）', async () => {
        await seedTask();
        await assertSucceeds(getDoc(taskRef(dbFor(ADMIN))));
        await assertSucceeds(getDocs(collection(dbFor(ADMIN), `mesh_reports/${HANDLE}/task`)));
      });

      it('★ 寫入的 Helper、其他 Rescuer、Verified Rescuer、未登入都讀不到', async () => {
        await seedTask();
        for (const db of [dbFor(BOB), dbFor(CAROL), dbFor(ALICE), dbFor(RESCUER), anonDb()]) {
          await assertFails(getDoc(taskRef(db)));
          await assertFails(getDocs(collection(db, `mesh_reports/${HANDLE}/task`)));
        }
      });

      it('只有 Administrator 能刪', async () => {
        await seedTask();
        for (const db of [dbFor(BOB), dbFor(CAROL), dbFor(RESCUER), anonDb()]) {
          await assertFails(deleteDoc(taskRef(db)));
        }
        await assertSucceeds(deleteDoc(taskRef(dbFor(ADMIN))));
      });
    });

    describe('建立', () => {
      it('★ 登入的 Rescuer 可以接下 mesh 任務（accepted、helperId 是自己）', async () => {
        await assertSucceeds(writeTask(taskDoc()));
      });

      it('離線數小時前的回報也可以寫入，reportTime 晚於伺服器時間 10 分鐘以內也可以', async () => {
        await assertSucceeds(writeTask(taskDoc({ reportTime: minutesFromNow(-300) })));
        await assertSucceeds(writeTask(taskDoc({ reportTime: minutesFromNow(9) }), BOB, 'a1b2c3d4e5f0'));
      });

      it('未登入被擋', async () => {
        await assertFails(setDoc(taskRef(anonDb()), taskDoc()));
        await assertFails(setDoc(taskRef(anonDb()), taskDoc({ helperId: null })));
      });

      it('★ 冒名（helperId 不是自己）被擋', async () => {
        await assertFails(writeTask(taskDoc({ helperId: CAROL }), BOB));
        await assertFails(writeTask(taskDoc({ helperId: null }), BOB));
      });

      it('建立時只能是 accepted，waiting、done 或其他狀態都被擋', async () => {
        await assertFails(writeTask(taskDoc({ taskStatus: 'waiting', helperId: null })));
        await assertFails(writeTask(taskDoc({ taskStatus: 'done' })));
        await assertFails(writeTask(taskDoc({ taskStatus: 'in_progress' })));
      });

      it('★ 欄位多或少都被擋', async () => {
        await assertFails(writeTask(taskDoc({ extra: 'x' })));
        for (const field of ['taskStatus', 'helperId', 'reportTime', 'updatedAt', 'acceptedAt', 'doneAt']) {
          const { [field]: _, ...missing } = taskDoc();
          await assertFails(writeTask(missing));
        }
      });

      it('updatedAt 必須是伺服器時間', async () => {
        await assertFails(writeTask(taskDoc({ updatedAt: Timestamp.now() })));
        await assertFails(writeTask(taskDoc({ updatedAt: minutesFromNow(-1) })));
      });

      it('reportTime 晚於伺服器時間 10 分鐘以上或不是 timestamp 被擋', async () => {
        await assertFails(writeTask(taskDoc({ reportTime: minutesFromNow(11) })));
        await assertFails(writeTask(taskDoc({ reportTime: new Date().toISOString() })));
        await assertFails(writeTask(taskDoc({ reportTime: Date.now() })));
      });

      it('★ 接下時要記下接受的時間（#176）：沒有、不是 timestamp 或比伺服器時間晚 10 分鐘以上被擋；不能帶完成的時間', async () => {
        await assertFails(writeTask(taskDoc({ acceptedAt: null })));
        await assertFails(writeTask(taskDoc({ acceptedAt: new Date().toISOString() })));
        await assertFails(writeTask(taskDoc({ acceptedAt: minutesFromNow(11) })));
        await assertFails(writeTask(taskDoc({ doneAt: DONE_AT })));
        await assertSucceeds(writeTask(taskDoc({ acceptedAt: minutesFromNow(-600) })));
      });

      it('文件 ID 不是 current 或 Handle 格式不符被擋', async () => {
        await assertFails(writeTask(taskDoc(), BOB, HANDLE, 'other'));
        await assertFails(writeTask(taskDoc(), BOB, 'A1B2C3D4E5F6', 'current'));
        await assertFails(writeTask(taskDoc(), BOB, 'short', 'current'));
      });
    });

    describe('更新（同一個 reportTime）', () => {
      it('★ 等待中 → 已接受，只能填自己；冒名被擋', async () => {
        const t = await seedTask({ taskStatus: 'waiting', helperId: null });
        await assertFails(writeTask(taskDoc({ reportTime: t, helperId: CAROL }), BOB));
        await assertSucceeds(writeTask(taskDoc({ reportTime: t, helperId: BOB }), BOB));
      });

      it('★ 搶別人進行中的任務被擋（兩位離線 Rescuer 接同一筆，後到者被擋）', async () => {
        const t = await seedTask({ taskStatus: 'accepted', helperId: BOB });
        await assertFails(writeTask(taskDoc({ reportTime: t, taskStatus: 'accepted', helperId: CAROL }), CAROL));
        await assertFails(writeTask(taskDoc({ reportTime: t, taskStatus: 'accepted', helperId: BOB }), BOB));
      });

      it('★ 已接受 → 完成，限原本的 Helper，且 helperId 維持自己', async () => {
        const t = await seedTask({ taskStatus: 'accepted', helperId: BOB });
        await assertFails(writeTask(taskDoc({ reportTime: t, taskStatus: 'done', helperId: CAROL }), CAROL));
        await assertFails(writeTask(taskDoc({ reportTime: t, taskStatus: 'done', helperId: BOB }), CAROL));
        await assertFails(writeTask(taskDoc({ reportTime: t, taskStatus: 'done', helperId: CAROL }), BOB));
        await assertFails(writeTask(taskDoc({ reportTime: t, taskStatus: 'done', helperId: null }), BOB));
        await assertSucceeds(writeTask(taskDoc({ reportTime: t, taskStatus: 'done', helperId: BOB }), BOB));
      });

      it('★ 已接受 → 放棄，限原本的 Helper，且 helperId 必須清為 null', async () => {
        const t = await seedTask({ taskStatus: 'accepted', helperId: BOB });
        await assertFails(writeTask(taskDoc({ reportTime: t, taskStatus: 'waiting', helperId: null }), CAROL));
        await assertFails(writeTask(taskDoc({ reportTime: t, taskStatus: 'waiting', helperId: BOB }), BOB));
        await assertSucceeds(writeTask(taskDoc({ reportTime: t, taskStatus: 'waiting', helperId: null }), BOB));
      });

      it('★ 從已完成翻回去被擋', async () => {
        const t = await seedTask({ taskStatus: 'done', helperId: BOB });
        await assertFails(writeTask(taskDoc({ reportTime: t, taskStatus: 'waiting', helperId: null }), BOB));
        await assertFails(writeTask(taskDoc({ reportTime: t, taskStatus: 'accepted', helperId: BOB }), BOB));
        await assertFails(writeTask(taskDoc({ reportTime: t, taskStatus: 'accepted', helperId: CAROL }), CAROL));
      });

      it('★ 更新時欄位多或少、updatedAt 非伺服器時間都被擋', async () => {
        const t = await seedTask({ taskStatus: 'accepted', helperId: BOB });
        await assertFails(writeTask(taskDoc({ reportTime: t, taskStatus: 'done', helperId: BOB, note: 'x' }), BOB));
        const { helperId: _, ...missingHelper } = taskDoc({ reportTime: t, taskStatus: 'waiting', helperId: null });
        await assertFails(writeTask(missingHelper, BOB));
        await assertFails(writeTask(taskDoc({ reportTime: t, taskStatus: 'done', helperId: BOB, updatedAt: Timestamp.now() }), BOB));
      });

      it('★ 完成時（#176）：接受的時間不能改，完成的時間必填、不晚於伺服器時間 10 分鐘、不早於接受的時間', async () => {
        const t = await seedTask({ taskStatus: 'accepted', helperId: BOB });
        const done = (extra) => taskDoc({ reportTime: t, taskStatus: 'done', helperId: BOB, ...extra });
        await assertFails(writeTask(done({ acceptedAt: minutesFromNow(-4) }), BOB));
        await assertFails(writeTask(done({ acceptedAt: null }), BOB));
        await assertFails(writeTask(done({ doneAt: null }), BOB));
        await assertFails(writeTask(done({ doneAt: minutesFromNow(11) }), BOB));
        await assertFails(writeTask(done({ doneAt: Timestamp.fromMillis(ACCEPTED_AT.toMillis() - 1000) }), BOB));
        await assertSucceeds(writeTask(done({ doneAt: ACCEPTED_AT }), BOB));
      });

      it('★ 放棄時（#176）兩個時間都要清掉', async () => {
        const t = await seedTask({ taskStatus: 'accepted', helperId: BOB });
        const release = (extra) => taskDoc({ reportTime: t, taskStatus: 'waiting', helperId: null, ...extra });
        await assertFails(writeTask(release({ acceptedAt: ACCEPTED_AT }), BOB));
        await assertFails(writeTask(release({ doneAt: DONE_AT }), BOB));
        await assertSucceeds(writeTask(release(), BOB));
      });

      it('實際流程：Bob 接下 → 放棄 → Carol 接下 → 完成', async () => {
        const t = minutesFromNow(-5);
        await assertSucceeds(writeTask(taskDoc({ reportTime: t, taskStatus: 'accepted', helperId: BOB }), BOB));
        await assertSucceeds(writeTask(taskDoc({ reportTime: t, taskStatus: 'waiting', helperId: null }), BOB));
        await assertSucceeds(writeTask(taskDoc({ reportTime: t, taskStatus: 'accepted', helperId: CAROL }), CAROL));
        await assertSucceeds(writeTask(taskDoc({ reportTime: t, taskStatus: 'done', helperId: CAROL }), CAROL));
      });
    });

    describe('更新（較新或較舊的 reportTime）', () => {
      it('★ 原本為 waiting 時，可以接下較新的 reportTime', async () => {
        const t1 = await seedTask({ taskStatus: 'waiting', helperId: null, reportTime: minutesFromNow(-10) });
        const t2 = Timestamp.fromMillis(t1.toMillis() + 60_000);
        await assertSucceeds(writeTask(taskDoc({ reportTime: t2, taskStatus: 'accepted', helperId: CAROL }), CAROL));
      });

      it('★ 原本為 done 時，自己或另一位 Rescuer 都可以接下較新的 reportTime', async () => {
        const t1 = await seedTask({ taskStatus: 'done', helperId: BOB, reportTime: minutesFromNow(-10) });
        const t2 = Timestamp.fromMillis(t1.toMillis() + 60_000);
        await assertSucceeds(writeTask(taskDoc({ reportTime: t2, taskStatus: 'accepted', helperId: CAROL }), CAROL));

        const t3 = await seedTask({ taskStatus: 'done', helperId: BOB, reportTime: minutesFromNow(-10) });
        const t4 = Timestamp.fromMillis(t3.toMillis() + 60_000);
        await assertSucceeds(writeTask(taskDoc({ reportTime: t4, taskStatus: 'accepted', helperId: BOB }), BOB));
      });

      it('★ 原本是自己 accepted 中時，自己可以接下較新的 reportTime', async () => {
        const t1 = await seedTask({ taskStatus: 'accepted', helperId: BOB, reportTime: minutesFromNow(-10) });
        const t2 = Timestamp.fromMillis(t1.toMillis() + 60_000);
        await assertSucceeds(writeTask(taskDoc({ reportTime: t2, taskStatus: 'accepted', helperId: BOB }), BOB));
      });

      it('★ 原本是別人 accepted 中時，不能用較新的 reportTime 搶走', async () => {
        const t1 = await seedTask({ taskStatus: 'accepted', helperId: BOB, reportTime: minutesFromNow(-10) });
        const t2 = Timestamp.fromMillis(t1.toMillis() + 60_000);
        await assertFails(writeTask(taskDoc({ reportTime: t2, taskStatus: 'accepted', helperId: CAROL }), CAROL));
      });

      it('★ 較新的 reportTime 只能是自己接下（accepted），不能冒名或寫成 done／waiting', async () => {
        const t1 = await seedTask({ taskStatus: 'done', helperId: BOB, reportTime: minutesFromNow(-10) });
        const t2 = Timestamp.fromMillis(t1.toMillis() + 60_000);
        await assertFails(writeTask(taskDoc({ reportTime: t2, taskStatus: 'accepted', helperId: CAROL }), BOB));
        await assertFails(writeTask(taskDoc({ reportTime: t2, taskStatus: 'done', helperId: BOB }), BOB));
        await assertFails(writeTask(taskDoc({ reportTime: t2, taskStatus: 'waiting', helperId: null }), BOB));
      });

      it('接下較新的 reportTime 也要記下接受的時間，不能帶完成的時間', async () => {
        const t1 = await seedTask({ taskStatus: 'done', helperId: BOB, reportTime: minutesFromNow(-10) });
        const t2 = Timestamp.fromMillis(t1.toMillis() + 60_000);
        await assertFails(writeTask(taskDoc({ reportTime: t2, helperId: CAROL, acceptedAt: null }), CAROL));
        await assertFails(writeTask(taskDoc({ reportTime: t2, helperId: CAROL, doneAt: DONE_AT }), CAROL));
        await assertSucceeds(writeTask(taskDoc({ reportTime: t2, helperId: CAROL }), CAROL));
      });

      it('較新的 reportTime 晚於伺服器時間 10 分鐘以上被擋', async () => {
        await seedTask({ taskStatus: 'done', helperId: BOB, reportTime: minutesFromNow(-10) });
        await assertFails(writeTask(taskDoc({ reportTime: minutesFromNow(11), taskStatus: 'accepted', helperId: CAROL }), CAROL));
      });

      it('★ 較舊的 reportTime 一律被擋', async () => {
        const t2 = await seedTask({ taskStatus: 'waiting', helperId: null, reportTime: minutesFromNow(-5) });
        const t1 = Timestamp.fromMillis(t2.toMillis() - 60_000);
        await assertFails(writeTask(taskDoc({ reportTime: t1, taskStatus: 'accepted', helperId: CAROL }), CAROL));
      });
    });
  });
});

// mesh_backfills/{reporterHandle}（#166、ADR-0015、docs/ADMIN_ENVELOPE_V1.md 9.3）：
// 管理後台處理過哪些 mesh_reports 以及結果，只有 Administrator 能讀寫，在管理端的回填閘門內
// （openEnvelopeGate）；稽核紀錄不能刪。
describe('mesh_backfills（#166：管理後台回填紀錄，只有 Administrator 能讀寫）', () => {
  const HANDLE = GATE_HANDLE;
  const refOf = (db, handle = HANDLE) => doc(db, `mesh_backfills/${handle}`);
  const secondsAgo = (s) => Timestamp.fromMillis(Math.floor((Date.now() - s * 1000) / 1000) * 1000);
  // 閘門內這份 mesh 回報的處理結果。預設是沒有回填的結果，不必同時寫兩份回報文件。
  const REPORT_TIME = secondsAgo(60);
  const record = (extra = {}) => ({
    reportTime: REPORT_TIME,
    outcome: 'backend_newer',
    uid: ALICE,
    processedAt: serverTimestamp(),
    processedBy: ADMIN,
    ...extra,
  });
  const write = (data, uid = ADMIN, handle = HANDLE) =>
    setDoc(refOf(dbFor(uid), handle), data);
  const seed = async (extra = {}) => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(refOf(ctx.firestore()), {
        ...record(extra),
        processedAt: Timestamp.now(),
      });
    });
  };

  describe('讀取與刪除', () => {
    it('★ 只有 Administrator 讀得到（單筆與整個 collection）', async () => {
      await seed();
      await assertSucceeds(getDoc(refOf(dbFor(ADMIN))));
      await assertSucceeds(getDocs(collection(dbFor(ADMIN), 'mesh_backfills')));
    });

    it('★ 非 Administrator（一般帳號、Verified Rescuer、未登入）都讀不到', async () => {
      await seed();
      for (const db of [dbFor(ALICE), dbFor(BOB), dbFor(RESCUER), anonDb()]) {
        await assertFails(getDoc(refOf(db)));
        await assertFails(getDocs(collection(db, 'mesh_backfills')));
      }
    });

    it('★ 稽核紀錄沒有人能刪，Administrator 也不行', async () => {
      await seed();
      for (const db of [dbFor(ALICE), dbFor(BOB), dbFor(RESCUER), anonDb(), dbFor(ADMIN)]) {
        await assertFails(deleteDoc(refOf(db)));
      }
    });
  });

  describe('建立與更新', () => {
    beforeEach(async () => {
      await openEnvelopeGate(ALICE, { reportTime: REPORT_TIME });
    });

    it('★ Administrator 可以寫入所有合法 outcome（含 uid 為字串或 null）並更新同一份文件', async () => {
      const failures = [
        ['backend_newer', ALICE],
        ['no_key', null],
        ['no_account', null],
        ['unregistered', ALICE],
        ['bad_signature', ALICE],
        ['bad_envelope', null],
      ];
      for (const [outcome, uid] of failures) {
        await assertSucceeds(write(record({ outcome, uid })));
      }
      // 沒有回填的結果，uid 只能是 null 或閘門開給的那位 Reporter
      await assertFails(write(record({ uid: CAROL })));
      // backfilled 要和兩份回報文件同一個 batch 寫入
      await assertFails(write(record({ outcome: 'backfilled' })));
      await assertSucceeds(adminBackfill(ALICE, {
        reportTime: REPORT_TIME,
        detail: detailTier(ALICE, { id: crypto.randomUUID() }),
        sensitive: sensitiveTier(ALICE),
      }));
      // 同一份回報回填之後，不能再改寫成沒有回填的結果
      await assertFails(write(record()));
    });

    it('★ 較久以前的 reportTime（管理後台稍後才開啟處理）在閘門的 minimumReportTime 之後也允許', async () => {
      const handle = 'b1b2c3d4e5f6';
      const reportTime = await openEnvelopeGate(ALICE, {
        handle,
        reportTime: secondsAgo(24 * 3600),
        minimumReportTime: secondsAgo(25 * 3600),
      });
      await assertSucceeds(write(record({ reportTime }), ADMIN, handle));
    });

    it('★ reportTime 要等於這份 mesh 回報的 reportTime', async () => {
      await assertFails(write(record({ reportTime: secondsAgo(120) })));
      await assertSucceeds(write(record()));
    });

    it('★ 非 Administrator（一般帳號、Verified Rescuer、未登入）不能建立或更新', async () => {
      for (const uid of [ALICE, BOB, RESCUER]) {
        await assertFails(write(record({ processedBy: uid }), uid));
      }
      await assertFails(setDoc(refOf(anonDb()), record({ processedBy: null })));

      await seed();
      for (const uid of [ALICE, BOB, RESCUER]) {
        await assertFails(write(record({ processedBy: uid, outcome: 'backend_newer' }), uid));
      }
      await assertFails(setDoc(refOf(anonDb()), record({ processedBy: null })));
    });

    it('★ 非法 outcome 被擋', async () => {
      for (const outcome of ['skipped', 'ok', 'pending', '', null, 1]) {
        await assertFails(write(record({ outcome })));
      }
    });

    it('★ 缺欄位與多餘欄位都被擋', async () => {
      await assertFails(write(record({ extra: 'x' })));
      for (const field of ['reportTime', 'outcome', 'uid', 'processedAt', 'processedBy']) {
        const { [field]: _, ...missing } = record();
        await assertFails(write(missing));
      }
    });

    it('★ Handle 格式錯誤被擋', async () => {
      for (const bad of ['A1B2C3D4E5F6', 'a1b2c3d4e5f', 'a1b2c3d4e5f6a', 'g1b2c3d4e5f6']) {
        await assertFails(write(record(), ADMIN, bad));
      }
    });

    it('★ reportTime 必須是 timestamp；uid 必須是字串或 null', async () => {
      await assertFails(write(record({ reportTime: new Date().toISOString() })));
      await assertFails(write(record({ reportTime: Date.now() })));
      await assertFails(write(record({ reportTime: null })));
      await assertFails(write(record({ uid: 123 })));
      await assertFails(write(record({ uid: true })));
      await assertFails(write(record({ uid: { id: ALICE } })));
    });

    it('★ processedAt 必須是伺服器時間；processedBy 必須是寫入的 Administrator 自己', async () => {
      await assertFails(write(record({ processedAt: Timestamp.now() })));
      await assertFails(write(record({ processedAt: new Date() })));
      await assertFails(write(record({ processedBy: ALICE })));
      await assertFails(write(record({ processedBy: null })));
    });
  });
});

describe('mesh_supply_packets（Gateway 代傳的物資需求／捐贈，只給 Administrator 讀）', () => {
  const GATEWAY = CAROL;
  const OTHER_GATEWAY = BOB;
  const PACKET_ID = '0123456789abcdef0123456789abcdef';
  const EXCHANGE_ID = 'fedcba9876543210fedcba9876543210';
  const minutesFromNow = (m) => Timestamp.fromMillis(Date.now() + m * 60_000);
  const supplyPacket = (extra = {}) => ({
    schemaVersion: 1,
    packetId: PACKET_ID,
    exchangeId: EXCHANGE_ID,
    action: 'request',
    originPeerId: '0123456789abcdef',
    itemId: 'water',
    itemName: '礦泉水',
    quantity: 12,
    unit: '瓶',
    createdAt: minutesFromNow(-1),
    uploadedAt: serverTimestamp(),
    gatewayUid: GATEWAY,
    rawPacket: bytesOf(120),
    ...extra,
  });
  const upload = (data, uid = GATEWAY, id = PACKET_ID) =>
    setDoc(doc(dbFor(uid), `mesh_supply_packets/${id}`), data);
  const uploadFails = (extra) => assertFails(upload(supplyPacket(extra)));
  const seed = async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), `mesh_supply_packets/${PACKET_ID}`), {
        ...supplyPacket(),
        uploadedAt: Timestamp.now(),
      });
    });
  };
  const ref = (db) => doc(db, `mesh_supply_packets/${PACKET_ID}`);

  describe('讀取與刪除', () => {
    it('★ 只有 Administrator 讀得到（單筆與整個 collection）', async () => {
      await seed();
      await assertSucceeds(getDoc(ref(dbFor(ADMIN))));
      await assertSucceeds(getDocs(collection(dbFor(ADMIN), 'mesh_supply_packets')));
    });

    it('★ 寫入的 Gateway、一般登入者、Verified Rescuer、未登入都讀不到', async () => {
      await seed();
      await assertFails(getDoc(ref(dbFor(GATEWAY))));
      await assertFails(getDoc(ref(dbFor(ALICE))));
      await assertFails(getDoc(ref(dbFor(RESCUER))));
      await assertFails(getDoc(ref(anonDb())));
      await assertFails(getDocs(collection(dbFor(ALICE), 'mesh_supply_packets')));
    });

    it('只有 Administrator 能刪', async () => {
      await seed();
      await assertFails(deleteDoc(ref(dbFor(GATEWAY))));
      await assertFails(deleteDoc(ref(dbFor(ALICE))));
      await assertSucceeds(deleteDoc(ref(dbFor(ADMIN))));
    });
  });

  describe('建立', () => {
    it('★ 登入的 Gateway 可以建立格式正確的物資封包（request 與 offer）', async () => {
      await assertSucceeds(upload(supplyPacket()));
      await assertSucceeds(
        upload(supplyPacket({ packetId: 'abcdef0123456789abcdef0123456789', action: 'offer' }), GATEWAY, 'abcdef0123456789abcdef0123456789'),
      );
    });

    it('★ 同一個 Packet ID 只能建立一次：第二支 Gateway 寫同一份被擋（去重）', async () => {
      await seed();
      await assertFails(upload(supplyPacket({ gatewayUid: OTHER_GATEWAY }), OTHER_GATEWAY));
      await assertFails(upload(supplyPacket()));
    });

    it('★ 未登入不能建立；gatewayUid 必須是自己', async () => {
      await assertFails(setDoc(doc(anonDb(), `mesh_supply_packets/${PACKET_ID}`), supplyPacket()));
      await uploadFails({ gatewayUid: OTHER_GATEWAY });
    });

    it('文件 ID 必須等於 packetId，且為 32 碼小寫十六進位', async () => {
      await assertFails(upload(supplyPacket(), GATEWAY, 'ffffffffffffffffffffffffffffffff'));
      await assertFails(upload(supplyPacket({ packetId: 'not-hex' }), GATEWAY, 'not-hex'));
      await assertFails(upload(supplyPacket({ packetId: PACKET_ID.toUpperCase() }), GATEWAY, PACKET_ID.toUpperCase()));
    });

    it('exchangeId、action、originPeerId 格式不對被擋', async () => {
      await uploadFails({ exchangeId: 'abc' });
      await uploadFails({ exchangeId: EXCHANGE_ID.toUpperCase() });
      await uploadFails({ action: 'cancel' });
      await uploadFails({ originPeerId: '0123' });
    });

    it('數量必須是 1..4294967295 的整數；字串不可空白或超長', async () => {
      await uploadFails({ quantity: 0 });
      await uploadFails({ quantity: -1 });
      await uploadFails({ quantity: 4294967296 });
      await uploadFails({ quantity: '12' });
      await uploadFails({ itemId: '' });
      await uploadFails({ itemId: 'x'.repeat(65) });
      await uploadFails({ itemName: 'x'.repeat(97) });
      await uploadFails({ unit: 'x'.repeat(17) });
    });

    it('多餘欄位、缺欄位、schemaVersion 不是 1 都被擋', async () => {
      await uploadFails({ userName: '周名韋' });
      await uploadFails({ schemaVersion: 2 });
      const { itemName, ...missing } = supplyPacket();
      await assertFails(upload(missing));
    });

    it('createdAt 太新或太舊被擋；uploadedAt 必須是伺服器時間', async () => {
      await uploadFails({ createdAt: minutesFromNow(11) });
      await uploadFails({ createdAt: minutesFromNow(-131) });
      await uploadFails({ uploadedAt: Timestamp.now() });
    });

    it('rawPacket 必須是 bytes 且不超過 1 KB', async () => {
      await uploadFails({ rawPacket: 'base64==' });
      await uploadFails({ rawPacket: bytesOf(1025) });
    });
  });

  describe('更新', () => {
    it('★ 建立後任何人都不能改，連 Administrator 與寫入的 Gateway 也不行', async () => {
      await seed();
      await assertFails(updateDoc(ref(dbFor(GATEWAY)), { quantity: 99 }));
      await assertFails(updateDoc(ref(dbFor(ADMIN)), { quantity: 99 }));
      await assertFails(upload(supplyPacket({ quantity: 99 })));
    });
  });
});

// admin_notices/{messageId}（#135、docs/ADMIN_NOTICE_V1.md「Firestore」）：Administrator 簽好章的
// Admin Notice，所有 Gateway 都讀得到。情境：Administrator 發一則廣播，Carol（Gateway）讀取後注入 mesh。
describe('admin_notices（#135：只有 Administrator 能發 Admin Notice，所有登入帳號都讀得到）', () => {
  const MESSAGE_ID = 'a1b2c3d4e5f60718';
  const hoursFromNow = (h) => Timestamp.fromMillis(Date.now() + h * 3_600_000);
  const notice = (extra = {}) => ({
    wire: bytesOf(157),
    expiresAt: hoursFromNow(6),
    createdAt: serverTimestamp(),
    createdBy: ADMIN,
    ...extra,
  });
  const noticeRef = (db, id = MESSAGE_ID) => doc(db, `admin_notices/${id}`);
  const recordRef = (db, id = MESSAGE_ID) => doc(db, `admin_notice_records/${id}`);

  // admin_notice_records 的明文留存，欄位見 docs/ADMIN_NOTICE_V1.md「Firestore」。issuedAt 取一分鐘前，
  // 有效期 6 小時；extra 可以整個換掉 issuedAt／expiresAt。
  const record = (extra = {}) => {
    const issuedAt = Timestamp.fromMillis(Date.now() - 60_000);
    return {
      kind: 'broadcast',
      level: 'urgent',
      content: '土石流警戒：請立即撤離至大同國小避難所',
      issuedAt,
      expiresAt: Timestamp.fromMillis(issuedAt.toMillis() + 6 * 3_600_000),
      replaces: null,
      batchId: MESSAGE_ID,
      createdBy: ADMIN,
      createdAt: serverTimestamp(),
      ...extra,
    };
  };

  // 定向公告的留存：一個收件裝置。recipientDevices 的內容規則不看，只看數量。
  const targetedRecord = (extra = {}) => record({
    kind: 'targeted',
    content: '救援人員約 10 分鐘內抵達，請留在原地',
    recipientUids: [ALICE],
    recipientHandles: ['abcdef012345'],
    recipientCount: 1,
    recipientDevices: [{ handle: 'abcdef012345' }],
    ...extra,
  });

  // docs/ADMIN_NOTICE_V1.md 的 wire：36 bytes 標頭（version、kind、keyId、level、messageId、issuedAt、
  // expiresAt、replaces），廣播接 UTF-8 內容，定向接加密給收件裝置的欄位，最後是 64 bytes 簽章。
  // 規則只比對 wire 與留存的格式是否一致，不驗簽，所以簽章與密文填固定的假資料。
  const LEVEL_CODE = { info: 1, important: 2, urgent: 3 };
  const hexBytes = (hex) => Uint8Array.from(hex.match(/../g) ?? [], (b) => parseInt(b, 16) || 0);
  const u64 = (n) => {
    const out = new Uint8Array(8);
    new DataView(out.buffer).setBigUint64(0, BigInt(n));
    return out;
  };
  const concatBytes = (...parts) => {
    const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
    let offset = 0;
    for (const p of parts) {
      out.set(p, offset);
      offset += p.length;
    }
    return out;
  };
  const noticeWire = (id, r, { recipientCount = r.recipientCount, signature = 64 } = {}) => {
    const header = concatBytes(
      Uint8Array.of(1, r.kind === 'broadcast' ? 1 : 2, 1, LEVEL_CODE[r.level]),
      hexBytes(id),
      u64(r.issuedAt.toMillis()),
      u64(r.expiresAt.toMillis()),
      r.replaces == null ? new Uint8Array(8) : hexBytes(r.replaces),
    );
    const body = r.kind === 'broadcast'
      ? new TextEncoder().encode(r.content)
      : concatBytes(
        new Uint8Array(32).fill(1), // 一次性公鑰
        Uint8Array.of(recipientCount),
        new Uint8Array(40 * recipientCount).fill(2), // 每個收件裝置一份包好的金鑰
        new Uint8Array(12).fill(3), // nonce
        new Uint8Array(17 + new TextEncoder().encode(r.content).length).fill(4), // 密文與 tag
      );
    return Bytes.fromUint8Array(concatBytes(header, body, new Uint8Array(signature).fill(9)));
  };

  // 管理端的實際寫法：一次 batch 寫入 admin_notices 與 admin_notice_records（docs/ADMIN_NOTICE_V1.md
  // 介面契約）。wire 由留存的欄位產生；editNotice 用來把公告文件改成不一致或格式錯誤的樣子。
  const pairBatch = ({
    uid = ADMIN,
    id = MESSAGE_ID,
    db = dbFor(uid),
    makeRecord = record,
    recordExtra = {},
    editNotice = (n) => n,
  } = {}) => {
    const r = makeRecord({ batchId: id, createdBy: uid, ...recordExtra });
    const n = { wire: noticeWire(id, r), expiresAt: r.expiresAt, createdAt: serverTimestamp(), createdBy: uid };
    const batch = writeBatch(db);
    batch.set(noticeRef(db, id), editNotice(n, r));
    batch.set(recordRef(db, id), r);
    return batch;
  };
  const publishPair = (opts) => pairBatch(opts).commit();

  // 線上規則：發公告要有一份有效的正式環境部署政策，只能由後台寫入（admin_deployment_policies）。
  const POLICY_PATH = 'admin_deployment_policies/production-notice';
  const policy = (extra = {}) => ({
    enabled: true,
    schemaVersion: 1,
    approvalId: 'prod-notice-rules-test',
    expiresAt: hoursFromNow(72),
    ...extra,
  });
  const setPolicy = (data) => testEnv.withSecurityRulesDisabled(async (ctx) => {
    if (data == null) {
      await deleteDoc(doc(ctx.firestore(), POLICY_PATH));
    } else {
      await setDoc(doc(ctx.firestore(), POLICY_PATH), data);
    }
  });

  beforeEach(async () => {
    await setPolicy(policy());
  });

  describe('建立', () => {
    it('★ Administrator 用一次 batch 成對建立公告與留存（createdAt 用伺服器時間）', async () => {
      await assertSucceeds(publishPair());
    });

    it('★ 定向公告：wire 的收件裝置數與留存一致才收', async () => {
      await assertSucceeds(publishPair({ makeRecord: targetedRecord }));
      await assertFails(publishPair({
        id: 'b1b2c3d4e5f60718',
        makeRecord: targetedRecord,
        editNotice: (n, r) => ({ ...n, wire: noticeWire('b1b2c3d4e5f60718', r, { recipientCount: 2 }) }),
      }));
      // 廣播不能帶收件對象
      await assertFails(publishPair({
        id: 'c1b2c3d4e5f60718',
        recordExtra: { recipientUids: [ALICE], recipientHandles: ['abcdef012345'], recipientCount: 1, recipientDevices: [{}] },
      }));
    });

    it('★ 沒有部署政策，或政策停用、過期、期限超過 7 天、格式不對時被擋', async () => {
      const bad = [
        null,
        policy({ enabled: false }),
        policy({ expiresAt: hoursFromNow(-1) }),
        policy({ expiresAt: hoursFromNow(7 * 24 + 1) }),
        policy({ schemaVersion: 2 }),
        policy({ approvalId: 'approved' }),
      ];
      for (const p of bad) {
        await setPolicy(p);
        await assertFails(publishPair());
      }
      await setPolicy(policy());
      await assertSucceeds(publishPair());
    });

    it('★ 部署政策只能由後台寫入，客戶端讀寫都不行，Administrator 也一樣', async () => {
      for (const uid of [ALICE, ADMIN]) {
        await assertFails(getDoc(doc(dbFor(uid), POLICY_PATH)));
        await assertFails(setDoc(doc(dbFor(uid), POLICY_PATH), policy()));
        await assertFails(deleteDoc(doc(dbFor(uid), POLICY_PATH)));
      }
    });

    it('★ 公告與留存必須成對：只寫其中一份被擋', async () => {
      const r = record();
      await assertFails(setDoc(noticeRef(dbFor(ADMIN)), {
        wire: noticeWire(MESSAGE_ID, r), expiresAt: r.expiresAt, createdAt: serverTimestamp(), createdBy: ADMIN,
      }));
      await assertFails(setDoc(recordRef(dbFor(ADMIN)), r));
    });

    it('★ 非 Administrator 不能建立，Verified Rescuer 也一樣', async () => {
      for (const uid of [ALICE, CAROL, RESCUER]) {
        await assertFails(publishPair({ uid }));
      }
      await assertFails(publishPair({ uid: ALICE, db: anonDb() }));
    });

    // 所有 Gateway 都讀得到這份文件，明文內容或收件者 uid 一旦寫進來，定向加密就白做了。
    it('★ 多餘欄位被擋（例如明文內容、收件者 uid）', async () => {
      await assertFails(publishPair({ editNotice: (n) => ({ ...n, content: '土石流警戒：請立即撤離' }) }));
      await assertFails(publishPair({ editNotice: (n) => ({ ...n, recipients: [ALICE] }) }));
    });

    it('★ 缺欄位被擋', async () => {
      for (const field of ['wire', 'expiresAt', 'createdAt', 'createdBy']) {
        await assertFails(publishPair({ editNotice: ({ [field]: _, ...rest }) => rest }));
      }
    });

    // 規則比對 wire 標頭與留存的每個欄位，廣播還比對內容：wire 是簽過章的東西，留存對不上就查不清楚發了什麼。
    it('★ wire 與留存對不上被擋：內容、level、時間、messageId、簽章長度', async () => {
      const wireFrom = (edit, opts) => (n, r) => ({ ...n, wire: noticeWire(MESSAGE_ID, edit(r), opts) });
      for (const editNotice of [
        wireFrom((r) => ({ ...r, content: '解除警戒' })),
        wireFrom((r) => ({ ...r, level: 'info' })),
        wireFrom((r) => ({ ...r, expiresAt: Timestamp.fromMillis(r.expiresAt.toMillis() + 1) })),
        wireFrom((r) => ({ ...r, replaces: 'ffffffffffffffff' })),
        wireFrom((r) => r, { signature: 63 }),
        (n, r) => ({ ...n, wire: noticeWire('ffffffffffffffff', r) }),
      ]) {
        await assertFails(publishPair({ editNotice }));
      }
    });

    it('wire 必須是 bytes', async () => {
      await assertFails(publishPair({ editNotice: (n) => ({ ...n, wire: 'deadbeef' }) }));
      await assertFails(publishPair({ editNotice: (n) => ({ ...n, wire: Array(157).fill(7) }) }));
      await assertFails(publishPair({ editNotice: (n) => ({ ...n, wire: null }) }));
    });

    // Admin Notice 的有效期最長 24 小時（docs/ADMIN_NOTICE_V1.md）。
    it('★ 有效期超過 24 小時被擋，剛好 24 小時可以', async () => {
      const issuedAt = Timestamp.fromMillis(Date.now() - 60_000);
      const after = (ms) => Timestamp.fromMillis(issuedAt.toMillis() + ms);
      await assertFails(publishPair({ recordExtra: { issuedAt, expiresAt: after(24 * 3_600_000 + 1) } }));
      await assertSucceeds(publishPair({ recordExtra: { issuedAt, expiresAt: after(24 * 3_600_000) } }));
    });

    it('expiresAt 必須是 timestamp，且與留存相同', async () => {
      await assertFails(publishPair({ editNotice: (n) => ({ ...n, expiresAt: Date.now() + 3_600_000 }) }));
      await assertFails(publishPair({ editNotice: (n) => ({ ...n, expiresAt: new Date(Date.now() + 3_600_000).toISOString() }) }));
      await assertFails(publishPair({ editNotice: (n) => ({ ...n, expiresAt: hoursFromNow(1) }) }));
    });

    it('createdAt 必須是伺服器時間（公告與留存都是）', async () => {
      await assertFails(publishPair({ editNotice: (n) => ({ ...n, createdAt: Timestamp.now() }) }));
      await assertFails(publishPair({ editNotice: (n) => ({ ...n, createdAt: new Date() }) }));
      await assertFails(publishPair({ recordExtra: { createdAt: Timestamp.now() } }));
    });

    // 所有操作者共用一把私鑰，createdBy 是追查哪位 Administrator 發的唯一依據（ADR-0011）。
    it('★ createdBy 不是自己被擋', async () => {
      await assertFails(publishPair({ editNotice: (n) => ({ ...n, createdBy: ALICE }) }));
      await assertFails(publishPair({ editNotice: (n) => ({ ...n, createdBy: null }) }));
      await assertFails(publishPair({ recordExtra: { createdBy: ALICE } }));
    });

    it('★ messageId 必須是 16 個小寫十六進位字元，且不能全為 0', async () => {
      for (const bad of ['A1B2C3D4E5F60718', 'a1b2c3d4e5f6071', 'a1b2c3d4e5f607189', 'g1b2c3d4e5f60718', '0000000000000000']) {
        await assertFails(publishPair({ id: bad }));
      }
    });

    // 取代或撤回：同一個 batch 寫入新公告、它的留存，以及原公告底下的 replacements/current 鎖。
    it('★ 取代經 replacements/current，同一則只能被取代一次', async () => {
      const ORIGINAL = 'd1b2c3d4e5f60718';
      const original = record({ batchId: ORIGINAL, createdAt: Timestamp.now() });
      await testEnv.withSecurityRulesDisabled(async (ctx) => {
        await setDoc(recordRef(ctx.firestore(), ORIGINAL), original);
      });
      const replace = (id) => {
        const db = dbFor(ADMIN);
        const batch = pairBatch({ id, db, recordExtra: { replaces: ORIGINAL, expiresAt: original.expiresAt } });
        batch.set(doc(db, `admin_notice_records/${ORIGINAL}/replacements/current`), {
          schemaVersion: 1,
          replacementIds: [id],
          batchId: id,
          createdBy: ADMIN,
          createdAt: serverTimestamp(),
        });
        return batch.commit();
      };

      // 沒有寫鎖的取代被擋
      await assertFails(publishPair({ id: 'e1b2c3d4e5f60718', recordExtra: { replaces: ORIGINAL, expiresAt: original.expiresAt } }));
      await assertSucceeds(replace('e2b2c3d4e5f60718'));
      await assertFails(replace('e3b2c3d4e5f60718'));
    });
  });

  // 以後台身分鋪底：Administrator 已經發出一則公告
  const seed = async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(noticeRef(ctx.firestore()), { ...notice(), createdAt: Timestamp.now() });
    });
  };

  describe('讀取', () => {
    it('★ 任何登入帳號都能讀（任何登入帳號都可能是 Gateway），Verified Rescuer 也一樣', async () => {
      await seed();
      for (const uid of [CAROL, ALICE, RESCUER, ADMIN]) {
        await assertSucceeds(getDoc(noticeRef(dbFor(uid))));
      }
    });

    it('★ Gateway 的 listener 查詢（expiresAt 晚於掛上的時間）讀得到', async () => {
      await seed();
      const snap = await assertSucceeds(getDocs(query(
        collection(dbFor(CAROL), 'admin_notices'),
        where('expiresAt', '>', Timestamp.now()),
      )));
      if (snap.size !== 1) throw new Error(`查到 ${snap.size} 則，預期 1 則`);
    });

    it('未登入讀不到', async () => {
      await seed();
      await assertFails(getDoc(noticeRef(anonDb())));
      await assertFails(getDocs(collection(anonDb(), 'admin_notices')));
    });
  });

  describe('修改與刪除', () => {
    // 撤回只能靠撤回公告（docs/ADMIN_NOTICE_V1.md「撤回與取代」），不能改已經進到 mesh 的內容。
    it('★ 建立後不能修改，Administrator 也不行', async () => {
      await seed();
      await assertFails(updateDoc(noticeRef(dbFor(ADMIN)), { expiresAt: hoursFromNow(1) }));
      await assertFails(updateDoc(noticeRef(dbFor(CAROL)), { wire: bytesOf(157, 9) }));
    });

    it('★ messageId 撞號時整份覆寫也被擋（set() 變成 update）', async () => {
      await seed();
      await assertFails(publishPair());
    });

    // 線上規則：刪除只能從後台（Firebase console／Admin SDK）做。
    it('★ 不能刪除，Administrator 也不行', async () => {
      await seed();
      for (const db of [dbFor(CAROL), dbFor(ALICE), dbFor(RESCUER), dbFor(ADMIN), anonDb()]) {
        await assertFails(deleteDoc(noticeRef(db)));
      }
    });
  });

  // admin_notices/{messageId}/receipts/{uid}（#143、docs/ADMIN_NOTICE_V1.md「回條」）：定向公告的收件者
  // 自己申報的送達與已讀。情境：Alice 是收件者，沒有網路時經 mesh 收到，回條在離線佇列裡等到連上網路
  // 才送出，所以時間是幾小時前的手機時間。
  describe('receipts（#143：只有本人能寫自己的回條，只有 Administrator 讀得到）', () => {
    const hoursAgo = (h) => Timestamp.fromMillis(Date.now() - h * 3_600_000);
    const receiptRef = (db, uid = ALICE, id = MESSAGE_ID) => doc(db, `admin_notices/${id}/receipts/${uid}`);
    // App 的寫法（FirestoreAdminNoticeReceipts）：送達與已讀分兩次 merge 寫入同一份。
    const deliver = (fields = {}, uid = ALICE, owner = uid) =>
      setDoc(receiptRef(dbFor(uid), owner), { deliveredAt: hoursAgo(3), via: 'ble', ...fields }, { merge: true });
    const markRead = (uid = ALICE) => setDoc(receiptRef(dbFor(uid), uid), { readAt: hoursAgo(2) }, { merge: true });
    const storedReceipt = async (uid = ALICE) => {
      let data;
      await testEnv.withSecurityRulesDisabled(async (ctx) => {
        data = (await getDoc(receiptRef(ctx.firestore(), uid))).data();
      });
      return data;
    };

    it('★ 收件者寫得進自己的回條：送達與之後的已讀合在同一份', async () => {
      await seed();
      await assertSucceeds(deliver());
      await assertSucceeds(markRead());

      const receipt = await storedReceipt();
      if (receipt.via !== 'ble' || !receipt.deliveredAt || !receipt.readAt) {
        throw new Error(`回條內容不對：${JSON.stringify(receipt)}`);
      }
    });

    it('★ 經 Firestore 收到的回條 via 是 firestore', async () => {
      await seed();
      await assertSucceeds(deliver({ via: 'firestore' }));
    });

    it('★ 不能寫別人的回條，Administrator、Verified Rescuer、未登入都不行', async () => {
      await seed();
      for (const uid of [BOB, ADMIN, RESCUER]) {
        await assertFails(deliver({}, uid, ALICE));
      }
      await assertFails(setDoc(receiptRef(anonDb()), { deliveredAt: hoursAgo(3), via: 'ble' }, { merge: true }));
    });

    it('★ 公告文件不存在時被擋', async () => {
      await assertFails(deliver());
      await seed();
      await assertFails(setDoc(
        receiptRef(dbFor(ALICE), ALICE, 'ffffffffffffffff'),
        { deliveredAt: hoursAgo(3), via: 'ble' },
        { merge: true },
      ));
    });

    it('★ via 只能是 firestore 或 ble', async () => {
      await seed();
      for (const via of ['wifi', 'mesh', 'BLE', 'Firestore', '', null, 1]) {
        await assertFails(deliver({ via }));
      }
    });

    it('★ 缺 deliveredAt 或 via 被擋', async () => {
      await seed();
      await assertFails(setDoc(receiptRef(dbFor(ALICE)), { via: 'ble' }, { merge: true }));
      await assertFails(setDoc(receiptRef(dbFor(ALICE)), { deliveredAt: hoursAgo(3) }, { merge: true }));
    });

    it('★ 多餘欄位被擋', async () => {
      await seed();
      await assertFails(deliver({ reporterHandle: 'abcdef012345' }));
      await assertFails(deliver({ content: '救援人員約 10 分鐘內抵達' }));
      await assertSucceeds(deliver());
      await assertFails(updateDoc(receiptRef(dbFor(ALICE)), { readAt: hoursAgo(1), uid: ALICE }));
    });

    it('deliveredAt 與 readAt 必須是 timestamp', async () => {
      await seed();
      await assertFails(deliver({ deliveredAt: Date.now() }));
      await assertFails(deliver({ deliveredAt: new Date().toISOString() }));
      await assertFails(deliver({ readAt: Date.now() }));
      await assertFails(deliver({ readAt: null }));
    });

    // 送達那次沒寫成，或同一支手機換帳號後讀到前一個帳號收的公告：已讀只能補在已有的回條上。
    it('★ 沒有送達紀錄時，只有 readAt 的寫入被擋', async () => {
      await seed();
      await assertFails(markRead());
      await assertFails(markRead(BOB));
    });

    // 離線佇列可能隔了很久才送出；手機時鐘也可能快幾分鐘。規則不拿 request.time 比對。
    it('時間用手機時鐘：一天前的送達、比伺服器快的已讀都收', async () => {
      await seed();
      await assertSucceeds(deliver({ deliveredAt: hoursAgo(30) }));
      await assertSucceeds(setDoc(
        receiptRef(dbFor(ALICE)),
        { readAt: Timestamp.fromMillis(Date.now() + 5 * 60_000) },
        { merge: true },
      ));
    });

    it('★ 同一帳號的另一台裝置再寫一次，以最後寫入的為準', async () => {
      await seed();
      await assertSucceeds(deliver({ via: 'ble' }));
      await assertSucceeds(deliver({ via: 'firestore', deliveredAt: hoursAgo(1) }));

      const receipt = await storedReceipt();
      if (receipt.via !== 'firestore') throw new Error(`via 應該是最後寫入的 firestore，卻是 ${receipt.via}`);
    });

    const seedReceipt = async () => {
      await seed();
      await testEnv.withSecurityRulesDisabled(async (ctx) => {
        await setDoc(receiptRef(ctx.firestore()), { deliveredAt: hoursAgo(3), via: 'ble', readAt: hoursAgo(2) });
      });
    };

    it('★ 只有 Administrator 讀得到（單筆與整個 receipts），本人也讀不到', async () => {
      await seedReceipt();
      await assertSucceeds(getDoc(receiptRef(dbFor(ADMIN))));
      const snap = await assertSucceeds(getDocs(collection(dbFor(ADMIN), `admin_notices/${MESSAGE_ID}/receipts`)));
      if (snap.size !== 1) throw new Error(`查到 ${snap.size} 份回條，預期 1 份`);
      for (const db of [dbFor(ALICE), dbFor(BOB), dbFor(RESCUER), anonDb()]) {
        await assertFails(getDoc(receiptRef(db)));
        await assertFails(getDocs(collection(db, `admin_notices/${MESSAGE_ID}/receipts`)));
      }
    });

    it('★ 不能刪除，本人與 Administrator 都不行', async () => {
      await seedReceipt();
      await assertFails(deleteDoc(receiptRef(dbFor(ALICE))));
      await assertFails(deleteDoc(receiptRef(dbFor(ADMIN))));
    });

    // Firestore 刪除文件不會連帶刪掉子集合。
    it('公告文件從後台刪掉後，回條仍讀得到，但不能再寫', async () => {
      await seedReceipt();
      await testEnv.withSecurityRulesDisabled(async (ctx) => {
        await deleteDoc(noticeRef(ctx.firestore()));
      });

      await assertSucceeds(getDoc(receiptRef(dbFor(ADMIN))));
      await assertFails(markRead());
    });
  });

  // admin_notice_records/{messageId}：管理端留存的明文與操作者，欄位見 docs/ADMIN_NOTICE_V1.md「Firestore」。
  describe('admin_notice_records（管理端留存，只給 Administrator）', () => {
    const seedRecord = async () => {
      await testEnv.withSecurityRulesDisabled(async (ctx) => {
        await setDoc(recordRef(ctx.firestore()), { ...record(), createdAt: Timestamp.now() });
      });
    };

    it('★ Administrator 可以建立（與公告成對）與讀取', async () => {
      await assertSucceeds(publishPair());
      await assertSucceeds(getDoc(recordRef(dbFor(ADMIN))));
      await assertSucceeds(getDocs(collection(dbFor(ADMIN), 'admin_notice_records')));
    });

    it('★ 非 Administrator 不能建立，Verified Rescuer 也一樣', async () => {
      for (const uid of [ALICE, CAROL, RESCUER]) {
        await assertFails(publishPair({ uid }));
      }
      await assertFails(publishPair({ uid: ALICE, db: anonDb() }));
    });

    it('★ 非 Administrator 讀不到明文（單筆與整個 collection），Verified Rescuer、未登入也一樣', async () => {
      await seedRecord();
      for (const db of [dbFor(CAROL), dbFor(ALICE), dbFor(RESCUER), anonDb()]) {
        await assertFails(getDoc(recordRef(db)));
        await assertFails(getDocs(collection(db, 'admin_notice_records')));
      }
    });

    it('★ 建立後不能修改或刪除，Administrator 也不行', async () => {
      await seedRecord();
      await assertFails(updateDoc(recordRef(dbFor(ADMIN)), { content: '改過的內容' }));
      await assertFails(setDoc(recordRef(dbFor(ADMIN)), record({ content: '改過的內容' })));
      await assertFails(deleteDoc(recordRef(dbFor(ADMIN))));
      await assertFails(deleteDoc(recordRef(dbFor(CAROL))));
    });

    // 發送工具與管理後台都用一次 batch write 寫入兩份文件（docs/ADMIN_NOTICE_V1.md 介面契約第 4 步）。
    it('★ 實際流程：Administrator 用一次 batch 同時寫入公告與留存，Gateway 讀得到公告', async () => {
      await assertSucceeds(publishPair());
      await assertSucceeds(getDoc(noticeRef(dbFor(CAROL))));
    });

    it('★ 非 Administrator 的 batch 整批被擋，兩份都沒有寫進去', async () => {
      await assertFails(publishPair({ uid: CAROL }));
      const snap = await getDoc(noticeRef(dbFor(ALICE)));
      if (snap.exists()) throw new Error('被擋的 batch 卻寫進了 admin_notices');
    });
  });
});

describe('users（issue #33：個人檔案含 PII，只能讀自己的）', () => {
  it('★ 不可讀取他人的個人檔案', async () => {
    await assertFails(getDoc(doc(dbFor(BOB), `users/${ALICE}`)));
  });

  it('可讀自己的個人檔案（login / setup 流程）', async () => {
    await assertSucceeds(getDoc(doc(dbFor(ALICE), `users/${ALICE}`)));
  });

  it('可寫入自己的個人檔案（verify_email 流程）', async () => {
    await assertSucceeds(setDoc(doc(dbFor(BOB), `users/${BOB}`), { id: BOB, name: 'Bob' }));
  });

  it('不可寫入他人的個人檔案', async () => {
    await assertFails(setDoc(doc(dbFor(BOB), `users/${ALICE}`), { id: ALICE, name: '竄改' }));
  });

  it('未登入不可讀', async () => {
    await assertFails(getDoc(doc(anonDb(), `users/${ALICE}`)));
  });
});

// health_reports 的任務狀態欄位（taskStatus / helperId）。
//
// 這裡的關鍵是：協助者**不是**回報者，卻必須能改動別人的文件才能認領任務——
// 跟 supply_items 認領流程同一類問題。而 health_reports 文件裡有姓名、傷勢、
// 精確座標，所以放寬的範圍必須嚴格限制在那兩個欄位上。
describe('health_reports 互助任務狀態', () => {
  const seedReport = {
    id: 'report-uuid',
    reporterId: ALICE,
    name: 'Alice',
    area: '台北市中正區',
    status: '重傷',
    description: '頭部受傷',
    lat: 25.033,
    lng: 121.5654,
    reportTime: '2026-09-24T10:00:00.000Z',
  };

  const seed = async (extra = {}) => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), `health_reports/${ALICE}`), {
        ...seedReport,
        ...extra,
      });
    });
  };
  const reportRef = (uid) => doc(dbFor(uid), `health_reports/${ALICE}`);

  // Helper 按下的時間（#176）：手機的時鐘，離線按下、之後才寫進來時可以很早。
  const minutesAgo = (m) => Timestamp.fromMillis(Date.now() - m * 60_000);
  const ACCEPTED_AT = minutesAgo(30);
  // App 寫的欄位（mutual_aid_tasks.dart 的 taskStepFields）
  const accept = (helperId, acceptedAt = ACCEPTED_AT) => ({ taskStatus: 'accepted', helperId, acceptedAt, doneAt: null });
  const complete = (helperId, doneAt = minutesAgo(5)) => ({ taskStatus: 'done', helperId, doneAt });
  const release = () => ({ taskStatus: 'waiting', helperId: null, acceptedAt: null, doneAt: null });

  it('未登入不能改任務狀態', async () => {
    await seed();
    await assertFails(updateDoc(doc(anonDb(), `health_reports/${ALICE}`), accept(BOB)));
  });

  it('協助者可以認領別人的回報（含還沒有 taskStatus 欄位的文件）', async () => {
    await seed();
    await assertSucceeds(updateDoc(reportRef(BOB), accept(BOB)));
  });

  it('不能冒名把 helperId 填成第三人', async () => {
    await seed();
    await assertFails(updateDoc(reportRef(BOB), accept(CAROL)));
  });

  it('認領時不得順手竄改傷勢或聯絡資訊', async () => {
    await seed();
    await assertFails(updateDoc(reportRef(BOB), { ...accept(BOB), status: '安全' }));
    await assertFails(updateDoc(reportRef(BOB), { ...accept(BOB), phone: '0900000000' }));
  });

  it('已被接走的任務不能被別人搶走', async () => {
    await seed({ taskStatus: 'accepted', helperId: BOB, acceptedAt: ACCEPTED_AT });
    await assertFails(updateDoc(reportRef(CAROL), accept(CAROL)));
  });

  it('只有當初認領的人能標記完成', async () => {
    await seed({ taskStatus: 'accepted', helperId: BOB, acceptedAt: ACCEPTED_AT });
    await assertFails(updateDoc(reportRef(CAROL), complete(CAROL)));
    await assertSucceeds(updateDoc(reportRef(BOB), complete(BOB)));
  });

  it('認領者可以放棄任務，任務回到等待中', async () => {
    await seed({ taskStatus: 'accepted', helperId: BOB, acceptedAt: ACCEPTED_AT });
    await assertSucceeds(updateDoc(reportRef(BOB), release()));
  });

  it('放棄之後，另一位夥伴可以接手（helperId 明確為 null 的狀態）', async () => {
    await seed({ taskStatus: 'accepted', helperId: BOB, acceptedAt: ACCEPTED_AT });
    await assertSucceeds(updateDoc(reportRef(BOB), release()));
    await assertSucceeds(updateDoc(reportRef(CAROL), accept(CAROL, minutesAgo(1))));
  });

  it('已完成的任務不能被翻回等待中', async () => {
    await seed({ taskStatus: 'done', helperId: BOB, acceptedAt: ACCEPTED_AT, doneAt: minutesAgo(5) });
    await assertFails(updateDoc(reportRef(BOB), release()));
  });

  describe('Helper 按下的時間 acceptedAt／doneAt（#176）', () => {
    it('★ 認領要記下接受的時間：沒有、不是 timestamp 或比伺服器時間晚 10 分鐘以上被擋', async () => {
      await seed();
      await assertFails(updateDoc(reportRef(BOB), { taskStatus: 'accepted', helperId: BOB }));
      await assertFails(updateDoc(reportRef(BOB), accept(BOB, null)));
      await assertFails(updateDoc(reportRef(BOB), accept(BOB, new Date().toISOString())));
      await assertFails(updateDoc(reportRef(BOB), accept(BOB, Timestamp.fromMillis(Date.now() + 11 * 60_000))));
      await assertSucceeds(updateDoc(reportRef(BOB), accept(BOB, Timestamp.fromMillis(Date.now() + 9 * 60_000))));
    });

    it('★ 離線時按下、幾小時後才寫進來的接受時間照收', async () => {
      await seed();
      await assertSucceeds(updateDoc(reportRef(BOB), accept(BOB, minutesAgo(600))));
    });

    it('認領時不能帶完成的時間', async () => {
      await seed();
      await assertFails(updateDoc(reportRef(BOB), { ...accept(BOB), doneAt: minutesAgo(1) }));
    });

    it('★ 完成時要記下完成的時間：沒有、太晚或早於接受的時間被擋', async () => {
      await seed({ taskStatus: 'accepted', helperId: BOB, acceptedAt: ACCEPTED_AT });
      await assertFails(updateDoc(reportRef(BOB), { taskStatus: 'done', helperId: BOB }));
      await assertFails(updateDoc(reportRef(BOB), complete(BOB, null)));
      await assertFails(updateDoc(reportRef(BOB), complete(BOB, Timestamp.fromMillis(Date.now() + 11 * 60_000))));
      await assertFails(updateDoc(reportRef(BOB), complete(BOB, Timestamp.fromMillis(ACCEPTED_AT.toMillis() - 1000))));
      await assertSucceeds(updateDoc(reportRef(BOB), complete(BOB, ACCEPTED_AT)));
    });

    it('★ 完成時不能改接受的時間', async () => {
      await seed({ taskStatus: 'accepted', helperId: BOB, acceptedAt: ACCEPTED_AT });
      await assertFails(updateDoc(reportRef(BOB), { ...complete(BOB), acceptedAt: minutesAgo(60) }));
      await assertFails(updateDoc(reportRef(BOB), { ...complete(BOB), acceptedAt: null }));
    });

    it('沒有接受時間的文件（例如較早的回填）也可以完成', async () => {
      await seed({ taskStatus: 'accepted', helperId: BOB });
      await assertSucceeds(updateDoc(reportRef(BOB), complete(BOB)));
    });

    it('★ 放棄時兩個時間都要清掉', async () => {
      await seed({ taskStatus: 'accepted', helperId: BOB, acceptedAt: ACCEPTED_AT });
      await assertFails(updateDoc(reportRef(BOB), { taskStatus: 'waiting', helperId: null }));
      await assertFails(updateDoc(reportRef(BOB), { ...release(), acceptedAt: ACCEPTED_AT }));
      await assertSucceeds(updateDoc(reportRef(BOB), release()));
    });

    it('★ 合併時補寫（#176）：Rescuer 依序寫入缺少的兩步，等待中 → 已接受 → 已完成', async () => {
      // 回填只帶到 waiting（Rescuer 的進度在回填之後才送到）。
      await seed({ taskStatus: 'waiting', helperId: null });
      const acceptedAt = minutesAgo(120);
      await assertSucceeds(updateDoc(reportRef(BOB), accept(BOB, acceptedAt)));
      await assertSucceeds(updateDoc(reportRef(BOB), complete(BOB, minutesAgo(60))));
      const snap = await readBypassingRules(`health_reports/${ALICE}`);
      assert.equal(snap.taskStatus, 'done');
      assert.equal(snap.helperId, BOB);
      assert.equal(snap.acceptedAt.toMillis(), acceptedAt.toMillis());
    });

    it('★ 合併時補寫：任務已由別人接下時，補寫的第一步就被擋', async () => {
      await seed({ taskStatus: 'accepted', helperId: CAROL, acceptedAt: ACCEPTED_AT });
      await assertFails(updateDoc(reportRef(BOB), accept(BOB, minutesAgo(120))));
    });

    it('★ Reporter 本人送出較新的回報重置任務時，以 merge 清掉兩個時間（sos.dart 的 taskResetFields）', async () => {
      await seed({ taskStatus: 'done', helperId: BOB, acceptedAt: ACCEPTED_AT, doneAt: minutesAgo(5) });
      await assertSucceeds(setDoc(doc(dbFor(ALICE), `health_reports/${ALICE}`), {
        status: '輕傷',
        reportTime: '2026-09-24T11:00:00.000Z',
        taskStatus: 'waiting',
        helperId: null,
        acceptedAt: null,
        doneAt: null,
      }, { merge: true }));
    });

    it('Reporter 本人寫的 acceptedAt／doneAt 也必須是 timestamp 或 null', async () => {
      await seed();
      await assertFails(updateDoc(doc(dbFor(ALICE), `health_reports/${ALICE}`), { acceptedAt: 'yesterday' }));
      await assertFails(setDoc(doc(dbFor(ALICE), `health_reports/${ALICE}`), {
        ...seedReport, doneAt: 123,
      }));
    });
  });

  // Reporter 離線時送出的回報經 Gateway 代傳、管理後台回填之後，有網路的 Helper 接下並完成；
  // Reporter 連回網路時，離線佇列裡那筆寫入才送到。它在送出當下依手機上的舊資料決定重置任務，
  // 不能把 Helper 在同一份回報上的進度蓋回 waiting。
  describe('Reporter 本人晚到的寫入不能重置同一份回報的任務進度', () => {
    // 回填寫的 reportTime 到秒，App 寫的帶毫秒（health_report.dart 的 toIso8601String）。
    const BACKFILLED_AT = '2026-12-06T14:08:47Z';
    const backfilled = (extra = {}) => seed({ reportTime: BACKFILLED_AT, status: '輕傷', ...extra });
    const done = () => ({ taskStatus: 'done', helperId: BOB, acceptedAt: ACCEPTED_AT, doneAt: minutesAgo(5) });
    // 離線時送出的表單（health_report_publisher.dart 的 submitSurvey）：整份 Detail Tier 以 merge 寫入。
    const ownWrite = (reportTime, extra = {}) => setDoc(doc(dbFor(ALICE), `health_reports/${ALICE}`), {
      ...seedReport,
      status: '輕傷',
      reportTime,
      ...extra,
    }, { merge: true });
    const reset = { taskStatus: 'waiting', helperId: null, acceptedAt: null, doneAt: null };

    it('★ 後端已經是同一份回報（回填，比到秒）時，重置任務的寫入被擋，Helper 的進度保留', async () => {
      await backfilled(done());
      await assertFails(ownWrite('2026-12-06T14:08:47.123Z', reset));
      const snap = await readBypassingRules(`health_reports/${ALICE}`);
      assert.equal(snap.taskStatus, 'done');
      assert.equal(snap.helperId, BOB);
    });

    it('★ 後端已經有更新的回報時，較舊回報的重置也被擋', async () => {
      await backfilled({ ...done(), reportTime: '2026-12-06T15:00:00Z' });
      await assertFails(ownWrite('2026-12-06T14:08:47.123Z', reset));
    });

    it('★ 不動任務進度的寫入照常放行，同一份回報也一樣', async () => {
      await backfilled(done());
      await assertSucceeds(ownWrite('2026-12-06T14:08:47.123Z'));
      const snap = await readBypassingRules(`health_reports/${ALICE}`);
      assert.equal(snap.taskStatus, 'done');
    });

    it('重置的欄位與後端相同（回填時還沒有人接下）時照常放行', async () => {
      await backfilled({ taskStatus: 'waiting', helperId: null, acceptedAt: null, doneAt: null });
      await assertSucceeds(ownWrite('2026-12-06T14:08:47.123Z', reset));
    });

    it('後端文件沒有任務欄位時，寫入 waiting 與 null 不算改動', async () => {
      await backfilled();
      await assertSucceeds(ownWrite('2026-12-06T14:08:47.123Z', reset));
    });

    it('★ 比後端新的回報照常重置（Reporter 的狀況變了）', async () => {
      await backfilled(done());
      await assertSucceeds(ownWrite('2026-12-06T14:08:48.000Z', { ...reset, status: '重傷' }));
      const snap = await readBypassingRules(`health_reports/${ALICE}`);
      assert.equal(snap.taskStatus, 'waiting');
      assert.equal(snap.helperId, null);
    });

    it('回報時間不是 ISO-8601 字串時不能重置任務', async () => {
      await backfilled(done());
      await assertFails(ownWrite(null, reset));
      await assertFails(ownWrite('2026-12-06', reset));
    });
  });

  it('回報者本人仍然可以完整更新與刪除自己的回報', async () => {
    await seed();
    const db = dbFor(ALICE);
    await assertSucceeds(updateDoc(doc(db, `health_reports/${ALICE}`), {
      status: '輕傷',
      description: '已包紮',
    }));
    await assertSucceeds(deleteDoc(doc(db, `health_reports/${ALICE}`)));
  });

  it('協助者不能刪除別人的回報', async () => {
    await seed({ taskStatus: 'accepted', helperId: BOB });
    await assertFails(deleteDoc(doc(dbFor(BOB), `health_reports/${ALICE}`)));
  });
});

// 一人一筆：health_reports 的文件 ID 就是回報者的 uid（health_screen.dart 的 _select）。
describe('health_reports 一人一筆', () => {
  const ownReport = (uid) => ({
    id: 'report-uuid',
    reporterId: uid,
    name: 'Alice',
    area: '台北市中正區',
    status: '輕傷',
    description: '割傷',
    lat: null,
    lng: null,
    reportTime: '2026-10-04T10:00:00.000Z',
  });

  it('可以在自己的 uid 底下建立回報', async () => {
    await assertSucceeds(setDoc(doc(dbFor(ALICE), `health_reports/${ALICE}`), ownReport(ALICE)));
  });

  it('★ 不能先搶走別人的文件 ID（即使 reporterId 填自己）', async () => {
    await assertFails(setDoc(doc(dbFor(BOB), `health_reports/${ALICE}`), ownReport(BOB)));
  });

  it('不能用隨機 ID 建立回報（add() 的寫法）', async () => {
    await assertFails(setDoc(doc(dbFor(ALICE), 'health_reports/random-id'), ownReport(ALICE)));
  });

  it('還沒回報過的人可以監聽自己 uid 的文件（文件不存在）', async () => {
    await assertSucceeds(getDoc(doc(dbFor(ALICE), `health_reports/${ALICE}`)));
  });

  it('本人可以覆寫自己的回報', async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), `health_reports/${ALICE}`), ownReport(ALICE));
    });
    await assertSucceeds(setDoc(doc(dbFor(ALICE), `health_reports/${ALICE}`), {
      ...ownReport(ALICE),
      status: '安全',
      description: null,
    }));
  });
});

// SOS 是 Health Report 上的標記（ADR-0004、#83）：寫在 Reporter 自己的 health_reports/{uid}，
// 沿用 Detail Tier 的讀取規則與一人一份；舊的 sos_requests 已移除。
describe('SOS（#83：health_reports 的 sos 欄位，移除 sos_requests）', () => {
  const sosReport = (uid, extra = {}) => ({
    id: 'report-uuid',
    reporterId: uid,
    name: 'Alice',
    area: '台北市中正區',
    status: '未宣告',
    lat: 25.033,
    lng: 121.5654,
    reportTime: '2026-10-22T10:00:00.000Z',
    sos: true,
    ...extra,
  });
  const seed = async (extra = {}) => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), `health_reports/${ALICE}`), sosReport(ALICE, extra));
    });
  };

  it('★ 本人可以建立帶 sos 的回報（Status 未宣告）', async () => {
    await assertSucceeds(setDoc(doc(dbFor(ALICE), `health_reports/${ALICE}`), sosReport(ALICE)));
  });

  it('sos 必須是布林值', async () => {
    await assertFails(setDoc(
      doc(dbFor(ALICE), `health_reports/${ALICE}`),
      sosReport(ALICE, { sos: 'yes' }),
    ));
  });

  it('★ 帶 sos 的回報沿用 Detail Tier 的讀取規則：登入帳號讀得到，未登入讀不到', async () => {
    await seed();
    await assertSucceeds(getDoc(doc(dbFor(BOB), `health_reports/${ALICE}`)));
    await assertFails(getDoc(doc(anonDb(), `health_reports/${ALICE}`)));
  });

  it('★ 互助任務查詢涵蓋「未宣告」', async () => {
    await seed();
    await assertSucceeds(getDocs(query(
      collection(dbFor(BOB), 'health_reports'),
      where('status', 'in', ['輕傷', '重傷', '未宣告']),
    )));
  });

  it('★ Status 不變時本人只改 sos、位置與時間，已接手的任務維持已接手', async () => {
    await seed({ status: '重傷', sos: false, taskStatus: 'accepted', helperId: BOB });
    // sos_screen.dart 以 merge 寫入，等同只改這幾個欄位
    await assertSucceeds(updateDoc(doc(dbFor(ALICE), `health_reports/${ALICE}`), {
      reporterId: ALICE,
      status: '重傷',
      sos: true,
      lat: 25.04,
      lng: 121.57,
      reportTime: '2026-10-22T10:05:00.000Z',
    }));
    const snap = await getDoc(doc(dbFor(BOB), `health_reports/${ALICE}`));
    if (snap.data().taskStatus !== 'accepted' || snap.data().helperId !== BOB) {
      throw new Error(`任務被打回：${JSON.stringify(snap.data())}`);
    }
  });

  it('★ 協助者不能改動 sos', async () => {
    await seed({ status: '重傷', taskStatus: 'accepted', helperId: BOB });
    const ref = doc(dbFor(BOB), `health_reports/${ALICE}`);
    await assertFails(updateDoc(ref, { sos: false }));
    await assertFails(updateDoc(ref, { taskStatus: 'done', helperId: BOB, doneAt: Timestamp.now(), sos: false }));
  });

  // App 還在實驗階段、測試前會清空資料，不保留舊集合的規則：沒有 match 的路徑一律拒絕。
  it('★ 已移除的 sos_requests 與 pledges：任何人都不能讀寫', async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), 'sos_requests/alice'), { userId: ALICE, status: 'active' });
      await setDoc(doc(ctx.firestore(), 'pledges/alice'), { userId: ALICE, itemId: 'water', quantity: 1 });
    });
    for (const path of ['sos_requests', 'pledges']) {
      for (const uid of [ALICE, RESCUER, ADMIN]) {
        await assertFails(getDoc(doc(dbFor(uid), `${path}/alice`)));
        await assertFails(setDoc(doc(dbFor(uid), `${path}/new`), { userId: uid }));
        await assertFails(deleteDoc(doc(dbFor(uid), `${path}/alice`)));
      }
    }
  });
});
