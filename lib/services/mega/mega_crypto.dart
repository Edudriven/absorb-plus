import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:pointycastle/export.dart';

/// Cryptographic utilities for MEGA.nz End-to-End Encryption (E2EE) protocol.
/// Implements MEGA v1 and v2 key derivation, node key decryption, attribute
/// decryption (AES-CBC), and seekable chunk decryption (AES-CTR).
class MegaCrypto {
  MegaCrypto._();

  // ─── Base64URL Helpers ───────────────────────────────────────────

  /// Decodes unpadded Base64Url string to bytes.
  static Uint8List base64UrlDecode(String str) {
    var normalized = str.replaceAll('-', '+').replaceAll('_', '/');
    while (normalized.length % 4 != 0) {
      normalized += '=';
    }
    return Uint8List.fromList(base64.decode(normalized));
  }

  /// Encodes bytes to unpadded Base64Url string.
  static String base64UrlEncode(List<int> bytes) {
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  // ─── Word (a32) & Byte Conversions ───────────────────────────────

  /// Converts a byte array to a list of big-endian 32-bit unsigned integers.
  static List<int> bytesToA32(List<int> bytes) {
    final len = (bytes.length + 3) ~/ 4;
    final a32 = List<int>.filled(len, 0);
    for (var i = 0; i < bytes.length; i++) {
      a32[i >> 2] |= (bytes[i] & 0xFF) << ((3 - (i & 3)) * 8);
    }
    return a32;
  }

  /// Converts a string (UTF-8) to a list of big-endian 32-bit unsigned integers.
  static List<int> strToA32(String str) {
    return bytesToA32(utf8.encode(str));
  }

  /// Converts a list of 32-bit unsigned integers to bytes.
  static Uint8List a32ToBytes(List<int> a32) {
    final bytes = Uint8List(a32.length * 4);
    for (var i = 0; i < a32.length; i++) {
      final val = a32[i];
      final offset = i * 4;
      bytes[offset] = (val >> 24) & 0xFF;
      bytes[offset + 1] = (val >> 16) & 0xFF;
      bytes[offset + 2] = (val >> 8) & 0xFF;
      bytes[offset + 3] = val & 0xFF;
    }
    return bytes;
  }

  /// Decodes an unpadded base64url string to an a32 array.
  static List<int> base64ToA32(String str) {
    return bytesToA32(base64UrlDecode(str));
  }

  /// Encodes an a32 array to an unpadded base64url string.
  static String a32ToBase64(List<int> a32) {
    return base64UrlEncode(a32ToBytes(a32));
  }

  // ─── Key Derivation (v1 & v2) ────────────────────────────────────

  /// Derives password AES key and user hash for MEGA v2 accounts using PBKDF2-HMAC-SHA512.
  /// Returns `(passwordAesKeyBytes, userHashBase64)`.
  static (Uint8List, String) deriveKeyV2({
    required String password,
    required Uint8List salt,
    int iterations = 100000,
  }) {
    final generator = PBKDF2KeyDerivator(HMac(SHA512Digest(), 128))
      ..init(Pbkdf2Parameters(salt, iterations, 32));
    final derived = generator.process(Uint8List.fromList(utf8.encode(password)));
    final passwordAes = derived.sublist(0, 16);
    final userHashBytes = derived.sublist(16, 32);
    final userHash = base64UrlEncode(userHashBytes);
    return (passwordAes, userHash);
  }

  static Map<String, dynamic> _deriveKeyV2Worker(Map<String, dynamic> params) {
    final password = params['password'] as String;
    final salt = params['salt'] as Uint8List;
    final iterations = params['iterations'] as int? ?? 100000;
    final (key, hash) = deriveKeyV2(
      password: password,
      salt: salt,
      iterations: iterations,
    );
    return {'key': key, 'hash': hash};
  }

  /// Asynchronously derives password AES key and user hash on a background isolate
  /// using Flutter's [compute] to prevent locking the main UI thread during PBKDF2 calculation.
  static Future<(Uint8List, String)> deriveKeyV2Async({
    required String password,
    required Uint8List salt,
    int iterations = 100000,
  }) async {
    final res = await compute(
      _deriveKeyV2Worker,
      {
        'password': password,
        'salt': salt,
        'iterations': iterations,
      },
    );
    return (res['key'] as Uint8List, res['hash'] as String);
  }

  /// Derives password AES key for legacy MEGA v1 accounts.
  static Uint8List prepareKeyV1(List<int> passwordA32) {
    var pkey = [0x93C467E3, 0x7DB0C7A4, 0xD1BE3F81, 0x0152CB56];
    final keyBytes = a32ToBytes(passwordA32);
    // Pad key to 16 bytes if shorter
    final paddedKey = Uint8List(16);
    for (var i = 0; i < 16 && i < keyBytes.length; i++) {
      paddedKey[i] = keyBytes[i];
    }

    final cipher = ECBBlockCipher(AESEngine());
    for (var r = 0; r < 65536; r++) {
      for (var j = 0; j < passwordA32.length; j += 4) {
        final block = Uint8List(16);
        for (var k = 0; k < 4; k++) {
          final idx = j + k;
          final val = idx < passwordA32.length ? passwordA32[idx] : 0;
          block[k * 4] = (val >> 24) & 0xFF;
          block[k * 4 + 1] = (val >> 16) & 0xFF;
          block[k * 4 + 2] = (val >> 8) & 0xFF;
          block[k * 4 + 3] = val & 0xFF;
        }
        cipher.init(true, KeyParameter(block));
        final pkeyBytes = a32ToBytes(pkey);
        final out = Uint8List(16);
        cipher.processBlock(pkeyBytes, 0, out, 0);
        pkey = bytesToA32(out);
      }
    }
    return a32ToBytes(pkey);
  }

  /// Derives user hash for legacy MEGA v1 accounts.
  static String stringHashV1(String email, Uint8List passwordAes) {
    final emailA32 = strToA32(email);
    final h32 = [0, 0, 0, 0];
    for (var i = 0; i < emailA32.length; i++) {
      h32[i & 3] ^= emailA32[i];
    }

    final cipher = ECBBlockCipher(AESEngine())
      ..init(true, KeyParameter(passwordAes));
    var current = a32ToBytes(h32);
    final out = Uint8List(16);
    for (var i = 0; i < 16384; i++) {
      cipher.processBlock(current, 0, out, 0);
      current = out;
    }
    return a32ToBase64([bytesToA32(out)[0], bytesToA32(out)[2]]);
  }

  // ─── AES ECB Key Decryption / Encryption ─────────────────────────

  /// Decrypts an AES-128-ECB encrypted key block (e.g. master key k or node keys).
  static Uint8List decryptAesEcb(Uint8List data, Uint8List key) {
    final cipher = ECBBlockCipher(AESEngine())
      ..init(false, KeyParameter(key));
    final blockCount = data.length ~/ 16;
    final out = Uint8List(blockCount * 16);
    for (var i = 0; i < blockCount * 16; i += 16) {
      cipher.processBlock(data, i, out, i);
    }
    return out;
  }

  /// Encrypts an AES-128-ECB key block.
  static Uint8List encryptAesEcb(Uint8List data, Uint8List key) {
    final cipher = ECBBlockCipher(AESEngine())
      ..init(true, KeyParameter(key));
    final blockCount = data.length ~/ 16;
    final out = Uint8List(blockCount * 16);
    for (var i = 0; i < blockCount * 16; i += 16) {
      cipher.processBlock(data, i, out, i);
    }
    return out;
  }

  /// Decrypts a master user key `k` from a32 representation.
  static Uint8List decryptMasterKey(List<int> encryptedMasterKeyA32, Uint8List passwordAes) {
    final encBytes = a32ToBytes(encryptedMasterKeyA32);
    return decryptAesEcb(encBytes, passwordAes);
  }

  // ─── RSA Private Key & Session ID Decryption ─────────────────────

  /// Reads a Multi-Precision Integer (MPI) from [bytes] starting at [offset].
  /// In MEGA, MPIs are prefixed with a 2-byte big-endian bit length header.
  /// Returns `(value, nextOffset)`.
  static (BigInt, int) readMpi(Uint8List bytes, int offset) {
    if (offset + 2 > bytes.length) return (BigInt.zero, offset);
    final bitLength = (bytes[offset] << 8) | bytes[offset + 1];
    final byteLength = (bitLength + 7) ~/ 8;
    final start = offset + 2;
    final end = (start + byteLength).clamp(0, bytes.length);
    var val = BigInt.zero;
    for (var i = start; i < end; i++) {
      val = (val << 8) | BigInt.from(bytes[i]);
    }
    return (val, start + byteLength);
  }

  /// Decrypts the RSA-encrypted session ID (`csid`) from MEGA API using the encrypted
  /// RSA private key (`privk`) and user's [masterKey].
  ///
  /// In the MEGA protocol:
  /// - `privk` is decrypted with `masterKey` using AES-128-ECB.
  /// - The decrypted `privk` contains 4 Multi-Precision Integers (MPIs):
  ///   `p` (prime 1), `q` (prime 2), `d` (private exponent), `u` (CRT coeff).
  /// - Modulus `n = p * q`.
  /// - `csid` is decoded from base64url and parsed from MPI format to `encSid`.
  /// - `decryptedInt = encSid.modPow(d, n)`.
  /// - The decrypted BigInt is converted to big-endian bytes, and the first 43 bytes
  ///   are encoded into unpadded Base64Url to produce the active session ID (`sid`).
  static String rsaDecryptSid({
    required Uint8List encPrivk,
    required Uint8List masterKey,
    required String csidB64,
  }) {
    // 1. Decrypt private key blob with masterKey using AES-128-ECB
    final privkBytes = decryptAesEcb(encPrivk, masterKey);

    // 2. Parse 4 MPIs: p, q, d, u
    var offset = 0;
    final rsaInts = <BigInt>[];
    for (var i = 0; i < 4; i++) {
      if (offset + 2 > privkBytes.length) break;
      final (val, nextOffset) = readMpi(privkBytes, offset);
      rsaInts.add(val);
      offset = nextOffset;
    }

    if (rsaInts.length < 3) {
      throw StateError('Invalid MEGA RSA private key in privk (found ${rsaInts.length} MPIs)');
    }

    final p = rsaInts[0];
    final q = rsaInts[1];
    final d = rsaInts[2];
    final n = p * q;

    // 3. Parse encrypted session ID (csid)
    final csidBytes = base64UrlDecode(csidB64);
    BigInt encSid;
    if (csidBytes.length > 2) {
      final bitLength = (csidBytes[0] << 8) | csidBytes[1];
      final byteLength = (bitLength + 7) ~/ 8;
      if (byteLength <= csidBytes.length - 2 && byteLength > 0) {
        var val = BigInt.zero;
        for (var i = 2; i < 2 + byteLength; i++) {
          val = (val << 8) | BigInt.from(csidBytes[i]);
        }
        encSid = val;
      } else {
        var val = BigInt.zero;
        for (final b in csidBytes) {
          val = (val << 8) | BigInt.from(b);
        }
        encSid = val;
      }
    } else {
      var val = BigInt.zero;
      for (final b in csidBytes) {
        val = (val << 8) | BigInt.from(b);
      }
      encSid = val;
    }

    // 4. Textbook RSA decryption: encSid ^ d mod n
    final decryptedInt = encSid.modPow(d, n);

    // 5. Convert to big-endian bytes
    var hex = decryptedInt.toRadixString(16);
    if (hex.length.isOdd) {
      hex = '0$hex';
    }
    final sidBytes = Uint8List(hex.length ~/ 2);
    for (var i = 0; i < hex.length; i += 2) {
      sidBytes[i ~/ 2] = int.parse(hex.substring(i, i + 2), radix: 16);
    }

    // 6. Truncate to first 43 bytes and base64url encode
    final sidLen = sidBytes.length < 43 ? sidBytes.length : 43;
    final truncated = sidBytes.sublist(0, sidLen);
    return base64UrlEncode(truncated);
  }

  // ─── Node Key Parsing & Attribute Decryption ─────────────────────

  /// Decrypts a node key (which can be a 16-byte folder key or a 32-byte file key).
  /// For 32-byte file keys: `key = keyParts[0..16] ^ keyParts[16..32]`.
  static Uint8List decryptNodeKey(Uint8List encryptedKey, Uint8List masterKey) {
    final decrypted = decryptAesEcb(encryptedKey, masterKey);
    if (decrypted.length == 32) {
      // 32-byte file key: first 16 bytes XOR second 16 bytes gives the 128-bit AES key
      final key = Uint8List(16);
      for (var i = 0; i < 16; i++) {
        key[i] = decrypted[i] ^ decrypted[i + 16];
      }
      return key;
    }
    return decrypted;
  }

  /// Extracts the 12-byte IV nonce from a decrypted 32-byte file key for AES-128-CTR.
  /// In MEGA:
  /// - `decryptedKey[16..24]` is IV high (8 bytes)
  /// - `decryptedKey[24..32]` is meta MAC (not used for streaming counter)
  static Uint8List extractFileIv(Uint8List decrypted32ByteKey) {
    if (decrypted32ByteKey.length != 32) {
      return Uint8List(16); // zero IV fallback
    }
    final iv = Uint8List(16);
    // Copy the 8-byte IV nonce into iv[0..8]
    for (var i = 0; i < 8; i++) {
      iv[i] = decrypted32ByteKey[16 + i];
    }
    // iv[8..16] is the 64-bit block counter starting at 0
    return iv;
  }

  /// Decrypts node attributes (`a` field) using AES-128-CBC with IV=0.
  /// Node attributes format: "MEGA{"n":"Filename.ext", ...}"
  static Map<String, dynamic>? decryptAttributes(String attrBase64, Uint8List nodeKey) {
    try {
      final encryptedBytes = base64UrlDecode(attrBase64);
      if (encryptedBytes.isEmpty || encryptedBytes.length % 16 != 0) return null;

      final iv = Uint8List(16); // IV is 16 zero bytes
      final cipher = CBCBlockCipher(AESEngine())
        ..init(false, ParametersWithIV(KeyParameter(nodeKey.sublist(0, 16)), iv));

      final decrypted = Uint8List(encryptedBytes.length);
      for (var i = 0; i < encryptedBytes.length; i += 16) {
        cipher.processBlock(encryptedBytes, i, decrypted, i);
      }

      var text = utf8.decode(decrypted, allowMalformed: true).trim();
      // Remove trailing null padding
      final nullIdx = text.indexOf('\x00');
      if (nullIdx != -1) text = text.substring(0, nullIdx);

      if (text.startsWith('MEGA{')) {
        final jsonStr = text.substring(4);
        return jsonDecode(jsonStr) as Map<String, dynamic>;
      }
    } catch (_) {}
    return null;
  }

  /// Encrypts node attributes (`a` field) using AES-128-CBC with IV=0.
  /// Node attributes format: "MEGA{"n":"Filename.ext", ...}"
  static String encryptAttributes(Map<String, dynamic> attrs, Uint8List nodeKey) {
    final jsonPayload = 'MEGA${jsonEncode(attrs)}';
    final payloadBytes = utf8.encode(jsonPayload);
    final paddedLen = ((payloadBytes.length + 15) ~/ 16) * 16;
    final padded = Uint8List(paddedLen);
    for (var i = 0; i < payloadBytes.length; i++) {
      padded[i] = payloadBytes[i];
    }

    final iv = Uint8List(16);
    final cipher = CBCBlockCipher(AESEngine())
      ..init(true, ParametersWithIV(KeyParameter(nodeKey.sublist(0, 16)), iv));

    final encrypted = Uint8List(paddedLen);
    for (var i = 0; i < paddedLen; i += 16) {
      cipher.processBlock(padded, i, encrypted, i);
    }
    return base64UrlEncode(encrypted);
  }

  // ─── Seekable AES-128-CTR Stream Chunk Decryption ───────────────

  /// Decrypts a slice of ciphertext at arbitrary byte offset [offset] using AES-128-CTR.
  /// [key] is the 16-byte file key.
  /// [baseIv] is the 16-byte initial IV vector (first 8 bytes nonce, last 8 bytes counter).
  static Uint8List decryptCtrChunk({
    required Uint8List ciphertext,
    required Uint8List key,
    required Uint8List baseIv,
    required int byteOffset,
  }) {
    if (ciphertext.isEmpty) return Uint8List(0);

    // AES-128 block size is 16 bytes
    final blockIndex = byteOffset ~/ 16;
    final blockOffset = byteOffset % 16;

    // Calculate counter state at blockIndex
    final currentIv = Uint8List.fromList(baseIv);
    // Add blockIndex to the 64-bit big-endian counter at currentIv[8..16]
    var carry = blockIndex;
    for (var i = 15; i >= 8; i--) {
      final sum = (currentIv[i] & 0xFF) + (carry & 0xFF);
      currentIv[i] = sum & 0xFF;
      carry = (sum >> 8) + (carry >> 8);
    }

    // Encrypt counter blocks to form the keystream
    final totalBytes = blockOffset + ciphertext.length;
    final totalBlocks = (totalBytes + 15) ~/ 16;
    final keystream = Uint8List(totalBlocks * 16);

    final ecbCipher = ECBBlockCipher(AESEngine())
      ..init(true, KeyParameter(key));

    final counterBlock = Uint8List.fromList(currentIv);
    for (var b = 0; b < totalBlocks; b++) {
      ecbCipher.processBlock(counterBlock, 0, keystream, b * 16);
      // Increment 64-bit counter
      for (var i = 15; i >= 8; i--) {
        counterBlock[i] = (counterBlock[i] + 1) & 0xFF;
        if (counterBlock[i] != 0) break;
      }
    }

    // XOR ciphertext with keystream
    final plaintext = Uint8List(ciphertext.length);
    for (var i = 0; i < ciphertext.length; i++) {
      plaintext[i] = ciphertext[i] ^ keystream[blockOffset + i];
    }
    return plaintext;
  }

  /// Encrypts a chunk using AES-128-CTR. (XOR with keystream is symmetric to decryption).
  static Uint8List encryptCtrChunk({
    required Uint8List plaintext,
    required Uint8List key,
    required Uint8List baseIv,
    required int byteOffset,
  }) =>
      decryptCtrChunk(
        ciphertext: plaintext,
        key: key,
        baseIv: baseIv,
        byteOffset: byteOffset,
      );
}
