import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:pointycastle/export.dart';

import '../utils/log.dart';
import '../utils/secure_store.dart';

class UserApiKeyAuthService {
  static final UserApiKeyAuthService _instance =
      UserApiKeyAuthService._internal();
  factory UserApiKeyAuthService() => _instance;
  UserApiKeyAuthService._internal() : _writeSecureValue = SecureStore.set;

  @visibleForTesting
  UserApiKeyAuthService.forTesting({
    required Future<void> Function(String key, String value) writeSecureValue,
  }) : _writeSecureValue = writeSecureValue;

  final Future<void> Function(String key, String value) _writeSecureValue;

  static const String keyUserApiKey = 'discourse_user_api_key';
  static const String keyUserPublicKey = 'discourse_user_public_key';
  static const String keyUserPrivateKey = 'discourse_user_private_key';

  /// 需要放进系统密钥库的敏感键。启动时传给 [SecureStore.init]。
  static const List<String> secureKeys = [
    keyUserApiKey,
    keyUserPublicKey,
    keyUserPrivateKey,
  ];

  /// 获取已持久化的 User API Key
  String? get apiKey => SecureStore.get(keyUserApiKey);

  /// 是否已经通过官方 User API Key 授权
  bool get hasApiKey => apiKey != null && apiKey!.isNotEmpty;

  /// 保存 Key
  Future<void> saveApiKey(String key) async {
    await SecureStore.set(keyUserApiKey, key);
  }

  /// 清除 Key
  Future<void> clearApiKey() async {
    await SecureStore.remove(keyUserApiKey);
    await SecureStore.remove(keyUserPublicKey);
    await SecureStore.remove(keyUserPrivateKey);
  }

  /// 生成并持久化 RSA 密钥对，返回供 Discourse 授权使用的 PEM 公钥。
  Future<String> generateRsaKeyPair() async {
    final secureRandom = FortunaRandom();
    final random = Random.secure();
    final seeds = List<int>.generate(32, (_) => random.nextInt(256));
    secureRandom.seed(KeyParameter(Uint8List.fromList(seeds)));

    final keyGen = RSAKeyGenerator()
      ..init(
        ParametersWithRandom(
          RSAKeyGeneratorParameters(BigInt.parse('65537'), 2048, 64),
          secureRandom,
        ),
      );

    final pair = keyGen.generateKeyPair();
    final myPublic = pair.publicKey as RSAPublicKey;
    final myPrivate = pair.privateKey as RSAPrivateKey;

    // 格式化为标准 PEM 公钥
    final pem = _encodePublicKeyToPem(myPublic);
    // 保存私钥参数 (n, d)
    await _writeSecureValue(
      keyUserPrivateKey,
      json.encode({
        'modulus': myPrivate.modulus.toString(),
        'privateExponent': myPrivate.privateExponent.toString(),
      }),
    );
    await _writeSecureValue(keyUserPublicKey, pem);

    return pem;
  }

  /// 生成跳转 Discourse 的 User API Key 授权链接
  String buildAuthUrl({
    required String baseUrl,
    required String applicationName,
    required String clientId,
    required String publicKeyPem,
  }) {
    const scopes = 'read,write,notifications,message_bus';
    final nonce = Random.secure().nextInt(1000000).toString();
    final uri = Uri.parse('$baseUrl/user-api-key/new').replace(
      queryParameters: {
        'application_name': applicationName,
        'client_id': clientId,
        'scopes': scopes,
        'public_key': publicKeyPem,
        'nonce': nonce,
        'auth_redirect': 'linuxdo://auth/callback',
      },
    );
    return uri.toString();
  }

  /// 使用私钥解密服务端传回的加密 payload
  String decryptPayload(String encryptedBase64) {
    try {
      final privJson = SecureStore.get(keyUserPrivateKey);
      if (privJson == null) throw Exception('私钥未找到');

      final data = json.decode(privJson);
      final privateKey = RSAPrivateKey(
        BigInt.parse(data['modulus']),
        BigInt.parse(data['privateExponent']),
        null,
        null,
      );

      final cipher = PKCS1Encoding(RSAEngine())
        ..init(false, PrivateKeyParameter<RSAPrivateKey>(privateKey));
      final encryptedBytes = base64.decode(encryptedBase64);
      final decryptedBytes = cipher.process(encryptedBytes);
      return utf8.decode(decryptedBytes);
    } catch (e) {
      l.e('解密 User API Key payload 失败: $e');
      rethrow;
    }
  }

  String _encodePublicKeyToPem(RSAPublicKey publicKey) {
    // 简易 ASN.1 DER 封装
    final modulus = publicKey.modulus!;
    final exponent = publicKey.exponent!;
    final modulusBytes = _encodeBigInt(modulus);
    final exponentBytes = _encodeBigInt(exponent);

    final rsaSeq = _encodeSequence([
      _encodeTlv(0x02, modulusBytes),
      _encodeTlv(0x02, exponentBytes),
    ]);

    final rsaOid = Uint8List.fromList([
      0x30,
      0x0D,
      0x06,
      0x09,
      0x2A,
      0x86,
      0x48,
      0x86,
      0xF7,
      0x0D,
      0x01,
      0x01,
      0x01,
      0x05,
      0x00,
    ]);

    final bitString = _encodeTlv(0x03, Uint8List.fromList([0x00, ...rsaSeq]));
    final outerSeq = _encodeSequence([rsaOid, bitString]);

    final base64Key = base64.encode(outerSeq);
    final lines = [
      for (var i = 0; i < base64Key.length; i += 64)
        base64Key.substring(i, min(i + 64, base64Key.length)),
    ];
    return '-----BEGIN PUBLIC KEY-----\n${lines.join('\n')}\n-----END PUBLIC KEY-----';
  }

  Uint8List _encodeSequence(List<Uint8List> elements) {
    final body = <int>[];
    for (var elem in elements) {
      body.addAll(elem);
    }
    return _encodeTlv(0x30, Uint8List.fromList(body));
  }

  Uint8List _encodeTlv(int tag, Uint8List value) {
    final length = _encodeLength(value.length);
    return Uint8List.fromList([tag, ...length, ...value]);
  }

  Uint8List _encodeLength(int length) {
    if (length < 0x80) return Uint8List.fromList([length]);

    final bytes = <int>[];
    var remaining = length;
    while (remaining > 0) {
      bytes.insert(0, remaining & 0xff);
      remaining >>= 8;
    }
    return Uint8List.fromList([0x80 | bytes.length, ...bytes]);
  }

  List<int> _encodeBigInt(BigInt number) {
    int bytes = (number.bitLength + 7) >> 3;
    var b256 = BigInt.from(256);
    var result = Uint8List(bytes);
    for (int i = 0; i < bytes; i++) {
      result[bytes - 1 - i] = number.remainder(b256).toInt();
      number = number >> 8;
    }
    if (result.isNotEmpty && result[0] >= 128) {
      return [0x00, ...result];
    }
    return result;
  }
}
