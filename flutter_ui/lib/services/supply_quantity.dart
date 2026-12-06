import '../protocol/supply_exchange_packet.dart';

/// 物資申請／捐贈卡片數量欄位的解析結果。
///
/// 送出前必須先擋下超過 [SupplyExchangePacket.maxCountedQuantity] 的數量：否則個人紀錄
/// 與 mesh 封包仍會送出，但計入型錄總量會被 firestore.rules 的 `supply_counted` 拒絕，
/// `_countOnce` 又把 `permission-denied` 當成已計過，型錄總量就會靜靜少算。
sealed class SupplyQuantityResult {
  const SupplyQuantityResult();
}

final class ValidSupplyQuantity extends SupplyQuantityResult {
  const ValidSupplyQuantity(this.quantity);

  final int quantity;

  @override
  bool operator ==(Object other) =>
      other is ValidSupplyQuantity && other.quantity == quantity;

  @override
  int get hashCode => quantity.hashCode;

  @override
  String toString() => 'ValidSupplyQuantity($quantity)';
}

final class InvalidSupplyQuantity extends SupplyQuantityResult {
  const InvalidSupplyQuantity(this.message);

  final String message;

  @override
  bool operator ==(Object other) =>
      other is InvalidSupplyQuantity && other.message == message;

  @override
  int get hashCode => message.hashCode;

  @override
  String toString() => 'InvalidSupplyQuantity($message)';
}

/// 解析並檢查使用者輸入的物資數量。
///
/// 空白、非十進位整數或 ≤ 0 回傳「請輸入有效數量」；超過
/// [SupplyExchangePacket.maxCountedQuantity] 回傳「單筆最多 9999 {unit}」。
SupplyQuantityResult parseSupplyQuantity(String raw, {required String unit}) {
  final value = BigInt.tryParse(raw.trim(), radix: 10);
  if (value == null || value <= BigInt.zero) {
    return const InvalidSupplyQuantity('請輸入有效數量');
  }
  const max = SupplyExchangePacket.maxCountedQuantity;
  if (value > BigInt.from(max)) {
    final suffix = unit.trim();
    return InvalidSupplyQuantity(
      suffix.isEmpty ? '單筆最多 $max' : '單筆最多 $max $suffix',
    );
  }
  return ValidSupplyQuantity(value.toInt());
}
