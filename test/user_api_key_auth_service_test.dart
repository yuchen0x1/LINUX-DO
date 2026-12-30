import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:linux_do/net/user_api_key_auth_service.dart';

class _Tlv {
  const _Tlv(this.tag, this.value, this.end);

  final int tag;
  final Uint8List value;
  final int end;
}

_Tlv _readTlv(Uint8List bytes, int offset) {
  final tag = bytes[offset++];
  final firstLength = bytes[offset++];
  var length = 0;
  if (firstLength < 0x80) {
    length = firstLength;
  } else {
    final lengthBytes = firstLength & 0x7f;
    if (lengthBytes == 0 || lengthBytes > 4) {
      throw FormatException('Unsupported DER length');
    }
    for (var i = 0; i < lengthBytes; i++) {
      length = (length << 8) | bytes[offset++];
    }
  }
  final end = offset + length;
  if (end > bytes.length) throw FormatException('Truncated DER value');
  return _Tlv(tag, Uint8List.sublistView(bytes, offset, end), end);
}

void main() {
  test('persists the generated pair before returning a valid SPKI PEM', () async {
    final writes = <String, String>{};
    final writeOrder = <String>[];
    final service = UserApiKeyAuthService.forTesting(
      writeSecureValue: (key, value) async {
        await Future<void>.delayed(Duration.zero);
        writes[key] = value;
        writeOrder.add(key);
      },
    );

    final pem = await service.generateRsaKeyPair();

    expect(pem, startsWith('-----BEGIN PUBLIC KEY-----\n'));
    expect(pem, endsWith('\n-----END PUBLIC KEY-----'));
    expect(
      pem
          .split('\n')
          .where((line) => !line.startsWith('---'))
          .every((line) => line.length <= 64),
      isTrue,
    );
    expect(writeOrder, [
      UserApiKeyAuthService.keyUserPrivateKey,
      UserApiKeyAuthService.keyUserPublicKey,
    ]);
    expect(writes[UserApiKeyAuthService.keyUserPublicKey], pem);

    final encoded = Uint8List.fromList(
      base64.decode(
        pem
            .split('\n')
            .skip(1)
            .takeWhile((line) => !line.startsWith('---'))
            .join(),
      ),
    );
    final outer = _readTlv(encoded, 0);
    expect(outer.tag, 0x30);
    expect(outer.end, encoded.length);

    final algorithm = _readTlv(outer.value, 0);
    expect(algorithm.tag, 0x30);
    final bitString = _readTlv(outer.value, algorithm.end);
    expect(bitString.tag, 0x03);
    expect(bitString.value.first, 0);

    final rsaSequence = _readTlv(
      Uint8List.sublistView(bitString.value, 1),
      0,
    );
    expect(rsaSequence.tag, 0x30);
    expect(rsaSequence.end, bitString.value.length - 1);
    final modulus = _readTlv(rsaSequence.value, 0);
    final exponent = _readTlv(rsaSequence.value, modulus.end);
    expect(modulus.tag, 0x02);
    expect(modulus.value.length, inInclusiveRange(256, 257));
    expect(exponent.tag, 0x02);
    expect(exponent.value, [0x01, 0x00, 0x01]);

    final privateKey = jsonDecode(
      writes[UserApiKeyAuthService.keyUserPrivateKey]!,
    ) as Map<String, dynamic>;
    expect(privateKey['modulus'], isNotEmpty);
    expect(privateKey['privateExponent'], isNotEmpty);
  });
}
