import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_ui/protocol/supply_exchange_packet.dart';
import 'package:flutter_ui/services/supply_quantity.dart';

void main() {
  group('parseSupplyQuantity', () {
    test('accepts positive integers up to maxCountedQuantity', () {
      expect(parseSupplyQuantity('1', unit: '瓶'), const ValidSupplyQuantity(1));
      expect(parseSupplyQuantity('42', unit: '瓶'), const ValidSupplyQuantity(42));
      expect(parseSupplyQuantity(' 9999 ', unit: '瓶'), const ValidSupplyQuantity(9999));
      expect(parseSupplyQuantity('0007', unit: '瓶'), const ValidSupplyQuantity(7));
    });

    test('rejects blank, non-numeric, and non-positive input with 請輸入有效數量', () {
      for (final raw in [
        '',
        '   ',
        'abc',
        '12.5',
        '1,000',
        '0x10',
        '0',
        '0000',
        '-1',
        '-10000',
      ]) {
        expect(
          parseSupplyQuantity(raw, unit: '瓶'),
          const InvalidSupplyQuantity('請輸入有效數量'),
          reason: 'raw="$raw"',
        );
      }
    });

    test('rejects quantities above maxCountedQuantity with unit in message', () {
      final over = (SupplyExchangePacket.maxCountedQuantity + 1).toString();
      expect(
        parseSupplyQuantity(over, unit: '瓶'),
        const InvalidSupplyQuantity('單筆最多 9999 瓶'),
      );
      expect(
        parseSupplyQuantity('50000', unit: '包'),
        const InvalidSupplyQuantity('單筆最多 9999 包'),
      );
      // 超過 64-bit 整數的極大數字也應被擋成超過上限，而非落成格式錯誤。
      expect(
        parseSupplyQuantity('99999999999999999999999999', unit: '瓶'),
        const InvalidSupplyQuantity('單筆最多 9999 瓶'),
      );
    });

    test('omits trailing space when unit is blank', () {
      expect(
        parseSupplyQuantity('10000', unit: '  '),
        const InvalidSupplyQuantity('單筆最多 9999'),
      );
    });
  });
}
