import 'dart:convert';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'mega_crypto.dart';

/// Represents a decrypted filesystem node in MEGA.
class MegaNode {
  final String handle;
  final String? parentHandle;
  final String name;
  final int type; // 0=file, 1=folder, 2=root, 3=inbox, 4=trash
  final int size;
  final DateTime timestamp;
  final Uint8List key; // 16-byte AES key
  final Uint8List iv; // 16-byte CTR base IV (for files)

  MegaNode({
    required this.handle,
    required this.parentHandle,
    required this.name,
    required this.type,
    required this.size,
    required this.timestamp,
    required this.key,
    required this.iv,
  });

  bool get isFile => type == 0;
  bool get isFolder => type == 1;
  bool get isRoot => type == 2;
  bool get isTrash => type == 4;

  bool get isAudio {
    if (!isFile) return false;
    final lower = name.toLowerCase();
    return lower.endsWith('.mp3') ||
        lower.endsWith('.m4b') ||
        lower.endsWith('.m4a') ||
        lower.endsWith('.aac') ||
        lower.endsWith('.flac') ||
        lower.endsWith('.ogg') ||
        lower.endsWith('.opus') ||
        lower.endsWith('.wav') ||
        lower.endsWith('.wma');
  }

  bool get isCoverImage {
    if (!isFile) return false;
    final lower = name.toLowerCase();
    return lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.png') ||
        lower.endsWith('.webp');
  }

  bool get isEbook {
    if (!isFile) return false;
    final lower = name.toLowerCase();
    return lower.endsWith('.epub') ||
        lower.endsWith('.pdf') ||
        lower.endsWith('.cbz') ||
        lower.endsWith('.mobi') ||
        lower.endsWith('.azw3') ||
        lower.endsWith('.azw') ||
        lower.endsWith('.fb2') ||
        lower.endsWith('.kepub');
  }
}

/// Client for communicating with MEGA.nz JSON-RPC API (`https://g.api.mega.co.nz/cs`).
class MegaClient {
  static final MegaClient instance = MegaClient._internal();
  factory MegaClient() => instance;
  MegaClient._internal();

  static const String _apiBase = 'https://g.api.mega.co.nz/cs';
  static const String prefsEmailKey = 'mega_user_email';
  static const String prefsSidKey = 'mega_session_id';
  static const String prefsMasterKey = 'mega_master_key';

  int _seq = Random().nextInt(10000000);
  String? _sid;
  Uint8List? _masterKey;
  String? _userEmail;

  final Map<String, MegaNode> _nodes = {};
  String? _rootHandle;

  String? get sid => _sid;
  String? get userEmail => _userEmail;
  Uint8List? get masterKey => _masterKey;
  bool get isLoggedIn => _sid != null && _masterKey != null;
  Map<String, MegaNode> get nodes => Map.unmodifiable(_nodes);
  String? get rootHandle => _rootHandle;

  // ─── Authentication ───────────────────────────────────────────────

  /// Logs into MEGA using email and password. Supports both v2 and v1 accounts.
  Future<bool> login({required String email, required String password}) async {
    final cleanEmail = email.trim().toLowerCase();
    _userEmail = cleanEmail;

    // Step 1: Query salt for v2 account
    Uint8List passwordAes;
    String userHash;

    final saltResp = await _apiCall([
      {'a': 'us0', 'user': cleanEmail}
    ]);

    if (saltResp is List &&
        saltResp.isNotEmpty &&
        saltResp[0] is Map &&
        saltResp[0]['s'] is String) {
      // v2 account
      final saltStr = saltResp[0]['s'] as String;
      final salt = MegaCrypto.base64UrlDecode(saltStr);
      final (derivedKey, hash) = await MegaCrypto.deriveKeyV2Async(
        password: password,
        salt: salt,
      );
      passwordAes = derivedKey;
      userHash = hash;
    } else {
      // v1 account fallback
      final passwordA32 = MegaCrypto.strToA32(password);
      passwordAes = MegaCrypto.prepareKeyV1(passwordA32);
      userHash = MegaCrypto.stringHashV1(cleanEmail, passwordAes);
    }

    // Step 2: Authenticate user
    final loginResp = await _apiCall([
      {'a': 'us', 'user': cleanEmail, 'uh': userHash}
    ]);

    if (loginResp is! List || loginResp.isEmpty || loginResp[0] is num) {
      final code = (loginResp is List && loginResp.isNotEmpty) ? loginResp[0] : -1;
      debugPrint('[MegaClient] Login failed with response: $code');
      return false;
    }

    final data = loginResp[0] as Map<String, dynamic>;
    final encMasterKeyStr = data['k'] as String?;
    if (encMasterKeyStr == null) return false;

    // Decrypt master key
    final encMasterKey = MegaCrypto.base64UrlDecode(encMasterKeyStr);
    _masterKey = MegaCrypto.decryptAesEcb(encMasterKey, passwordAes);

    // Establish session token
    if (data['tsid'] is String) {
      _sid = data['tsid'] as String;
    } else if (data['csid'] is String && data['privk'] is String) {
      try {
        final encPrivk = MegaCrypto.base64UrlDecode(data['privk'] as String);
        _sid = MegaCrypto.rsaDecryptSid(
          encPrivk: encPrivk,
          masterKey: _masterKey!,
          csidB64: data['csid'] as String,
        );
        debugPrint('[MegaClient] Successfully decrypted RSA csid to active sid');
      } catch (e) {
        debugPrint('[MegaClient] Failed to decrypt csid with privk: $e');
        _sid = data['csid'] as String;
      }
    } else if (data['csid'] is String) {
      // Direct session or challenge fallback
      _sid = data['csid'] as String;
    }

    if (_sid == null) {
      debugPrint('[MegaClient] Failed to obtain valid session ID');
      return false;
    }

    await _saveCredentials();
    debugPrint('[MegaClient] Successfully signed in as $cleanEmail');
    return true;
  }

  /// Restores session from stored SharedPreferences credentials.
  Future<bool> restoreSession() async {
    final prefs = await SharedPreferences.getInstance();
    final email = prefs.getString(prefsEmailKey);
    final sid = prefs.getString(prefsSidKey);
    final mkB64 = prefs.getString(prefsMasterKey);

    if (email != null && sid != null && mkB64 != null) {
      _userEmail = email;
      _sid = sid;
      _masterKey = MegaCrypto.base64UrlDecode(mkB64);
      return true;
    }
    return false;
  }

  /// Logs out and clears stored session.
  Future<void> logout() async {
    _sid = null;
    _masterKey = null;
    _userEmail = null;
    _nodes.clear();
    _rootHandle = null;
    await signOut();
  }

  /// Static helper to clear stored credentials on logout or account switch.
  static Future<void> signOut() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(prefsEmailKey);
    await prefs.remove(prefsSidKey);
    await prefs.remove(prefsMasterKey);
  }

  Future<void> _saveCredentials() async {
    final prefs = await SharedPreferences.getInstance();
    if (_userEmail != null) await prefs.setString(prefsEmailKey, _userEmail!);
    if (_sid != null) await prefs.setString(prefsSidKey, _sid!);
    if (_masterKey != null) {
      await prefs.setString(prefsMasterKey, MegaCrypto.base64UrlEncode(_masterKey!));
    }
  }

  // ─── Filesystem Node Operations ───────────────────────────────────

  /// Fetches and decrypts the user's filesystem node tree (`{"a": "f", "c": 1, "r": 1}`).
  Future<Map<String, MegaNode>> fetchNodes() async {
    if (!isLoggedIn) return const {};

    final resp = await _apiCall([
      {'a': 'f', 'c': 1, 'r': 1}
    ]);

    if (resp is! List || resp.isEmpty || resp[0] is! Map) {
      if (resp is List && resp.isNotEmpty && resp[0] is num) {
        debugPrint('[MegaClient] fetchNodes failed with error code: ${resp[0]}');
      }
      return _nodes;
    }

    final data = resp[0] as Map<String, dynamic>;
    final rawNodes = (data['f'] as List<dynamic>?) ?? [];

    _nodes.clear();
    for (final raw in rawNodes) {
      if (raw is! Map<String, dynamic>) continue;
      final handle = raw['h'] as String?;
      if (handle == null) continue;

      final type = (raw['t'] as num?)?.toInt() ?? 0;
      final parentHandle = raw['p'] as String?;
      final size = (raw['s'] as num?)?.toInt() ?? 0;
      final ts = (raw['ts'] as num?)?.toInt() ?? 0;
      final timestamp = DateTime.fromMillisecondsSinceEpoch(ts * 1000);

      if (type == 2) {
        _rootHandle = handle;
      }

      // Decrypt node key
      final kStr = raw['k'] as String?;
      Uint8List? nodeKey;
      Uint8List? nodeIv;
      if (kStr != null) {
        // Format: user_handle:base64key or multiple keys separated by /
        final parts = kStr.split('/');
        for (final p in parts) {
          final colonIdx = p.indexOf(':');
          final b64 = colonIdx != -1 ? p.substring(colonIdx + 1) : p;
          try {
            final encKeyBytes = MegaCrypto.base64UrlDecode(b64);
            if (encKeyBytes.length >= 16) {
              final decryptedRaw = MegaCrypto.decryptAesEcb(encKeyBytes, _masterKey!);
              if (decryptedRaw.length >= 32) {
                // File key: key is decrypted[0..16] ^ decrypted[16..32]
                final key = Uint8List(16);
                for (var i = 0; i < 16; i++) {
                  key[i] = decryptedRaw[i] ^ decryptedRaw[i + 16];
                }
                nodeKey = key;
                nodeIv = MegaCrypto.extractFileIv(decryptedRaw);
              } else {
                nodeKey = decryptedRaw.sublist(0, 16);
                nodeIv = Uint8List(16);
              }
              break;
            }
          } catch (_) {}
        }
      }

      nodeKey ??= Uint8List(16);
      nodeIv ??= Uint8List(16);

      // Decrypt attributes (name)
      final aStr = raw['a'] as String?;
      var name = 'Untitled';
      if (aStr != null) {
        final attrs = MegaCrypto.decryptAttributes(aStr, nodeKey);
        if (attrs != null && attrs['n'] is String) {
          name = attrs['n'] as String;
        }
      }

      final node = MegaNode(
        handle: handle,
        parentHandle: parentHandle,
        name: name,
        type: type,
        size: size,
        timestamp: timestamp,
        key: nodeKey,
        iv: nodeIv,
      );

      _nodes[handle] = node;
    }

    return _nodes;
  }

  /// Returns children nodes for a given folder handle.
  List<MegaNode> getChildren(String folderHandle) {
    return _nodes.values.where((n) => n.parentHandle == folderHandle).toList();
  }

  /// Returns all top-level user folders (under root).
  List<MegaNode> getRootFolders() {
    if (_rootHandle == null) return const [];
    return _nodes.values
        .where((n) => n.parentHandle == _rootHandle && n.isFolder)
        .toList();
  }

  // ─── Download Link Retrieval ──────────────────────────────────────

  /// Requests direct streaming URL (`gfs*.mega.co.nz`) for a file node.
  Future<String?> getDownloadUrl(String fileHandle) async {
    if (!isLoggedIn) return null;

    final resp = await _apiCall([
      {'a': 'g', 'g': 1, 'n': fileHandle}
    ]);

    if (resp is List && resp.isNotEmpty && resp[0] is Map) {
      final data = resp[0] as Map<String, dynamic>;
      return data['g'] as String?;
    }
    return null;
  }

  /// Creates a folder in the MEGA drive (e.g. '.myabsorb').
  Future<MegaNode?> createFolder(String name, {String? parentHandle}) async {
    final parent = parentHandle ?? _rootHandle;
    if (parent == null || _masterKey == null) return null;

    final random = Random.secure();
    final folderKey = Uint8List(16);
    for (var i = 0; i < 16; i++) {
      folderKey[i] = random.nextInt(256);
    }

    final encKey = MegaCrypto.encryptAesEcb(folderKey, _masterKey!);
    final k = MegaCrypto.base64UrlEncode(encKey);
    final a = MegaCrypto.encryptAttributes({'n': name}, folderKey);

    final res = await _apiCall([
      {
        'a': 'p',
        't': parent,
        'n': [
          {
            'h': 'xxxxxxxx',
            't': 1,
            'a': a,
            'k': k,
          }
        ]
      }
    ]);

    if (res is List && res.isNotEmpty && res[0] is Map) {
      final fList = res[0]['f'] as List<dynamic>?;
      if (fList != null && fList.isNotEmpty) {
        final nodeData = fList[0] as Map<String, dynamic>;
        final handle = nodeData['h'] as String;
        final node = MegaNode(
          handle: handle,
          parentHandle: parent,
          name: name,
          type: 1,
          size: 0,
          timestamp: DateTime.now(),
          key: folderKey,
          iv: Uint8List(16),
        );
        _nodes[handle] = node;
        return node;
      }
    }
    return null;
  }

  /// Uploads a file (bytes) to a target folder in the MEGA drive.
  Future<MegaNode?> uploadFile({
    required String name,
    required Uint8List content,
    required String parentHandle,
  }) async {
    if (_masterKey == null) {
      debugPrint('[MegaClient] uploadFile failed: masterKey is null');
      return null;
    }

    // 1. Request upload URL
    final uRes = await _apiCall([
      {'a': 'u', 's': content.length}
    ]);
    if (uRes is! List || uRes.isEmpty || uRes[0] is! Map) {
      debugPrint('[MegaClient] uploadFile: "u" action failed: $uRes');
      return null;
    }
    final uploadUrl = uRes[0]['p'] as String?;
    if (uploadUrl == null) {
      debugPrint('[MegaClient] uploadFile: uploadUrl is null in response $uRes');
      return null;
    }

    // 2. Generate random file key (16 bytes) and base IV (8 bytes nonce, 8 bytes counter=0)
    final random = Random.secure();
    final fileKey = Uint8List(16);
    final fileIv = Uint8List(16);
    for (var i = 0; i < 16; i++) {
      fileKey[i] = random.nextInt(256);
    }
    for (var i = 0; i < 8; i++) {
      fileIv[i] = random.nextInt(256);
    }

    // 3. Encrypt file content with AES-128-CTR
    final encrypted = MegaCrypto.encryptCtrChunk(
      plaintext: content,
      key: fileKey,
      baseIv: fileIv,
      byteOffset: 0,
    );

    // 4. POST encrypted data to chunk upload URL (<uploadUrl>/0)
    final chunkUrl = uploadUrl.endsWith('/') ? '${uploadUrl}0' : '$uploadUrl/0';
    final uploadRes = await http.post(
      Uri.parse(chunkUrl),
      headers: {'Content-Type': 'application/octet-stream'},
      body: encrypted,
    );
    if (uploadRes.statusCode != 200) {
      debugPrint('[MegaClient] uploadFile: HTTP post failed (${uploadRes.statusCode}): ${uploadRes.body}');
      return null;
    }
    final completionHandle = uploadRes.body.trim();
    if (completionHandle.isEmpty) {
      debugPrint('[MegaClient] uploadFile: completionHandle is empty');
      return null;
    }

    // 5. Build 32-byte MEGA file key representation:
    // [k[0..8] ^ iv[0..8], k[8..16] ^ mac[0..8], iv[0..8], mac[0..8]]
    // This ensures decrypted[0..16] ^ decrypted[16..32] == fileKey.
    final raw32Key = Uint8List(32);
    final mac = Uint8List(8);
    for (var i = 0; i < 8; i++) {
      mac[i] = random.nextInt(256);
    }
    for (var i = 0; i < 8; i++) {
      raw32Key[i] = fileKey[i] ^ fileIv[i];
      raw32Key[8 + i] = fileKey[8 + i] ^ mac[i];
      raw32Key[16 + i] = fileIv[i];
      raw32Key[24 + i] = mac[i];
    }

    final encKey = MegaCrypto.encryptAesEcb(raw32Key, _masterKey!);
    final k = MegaCrypto.base64UrlEncode(encKey);
    final a = MegaCrypto.encryptAttributes({'n': name}, fileKey);

    // 6. Commit node via 'p' action
    final pRes = await _apiCall([
      {
        'a': 'p',
        't': parentHandle,
        'n': [
          {
            'h': completionHandle,
            't': 0,
            'a': a,
            'k': k,
          }
        ]
      }
    ]);

    if (pRes is List && pRes.isNotEmpty && pRes[0] is Map) {
      final fList = pRes[0]['f'] as List<dynamic>?;
      if (fList != null && fList.isNotEmpty) {
        final nodeData = fList[0] as Map<String, dynamic>;
        final handle = nodeData['h'] as String;
        final node = MegaNode(
          handle: handle,
          parentHandle: parentHandle,
          name: name,
          type: 0,
          size: content.length,
          timestamp: DateTime.now(),
          key: fileKey,
          iv: fileIv,
        );
        _nodes[handle] = node;
        debugPrint('[MegaClient] uploadFile success: handle=$handle name=$name');
        return node;
      }
    }
    debugPrint('[MegaClient] uploadFile "p" action response failed: $pRes');
    return null;
  }

  /// Deletes a node by handle.
  Future<bool> deleteNode(String handle) async {
    try {
      final res = await _apiCall([
        {'a': 'd', 'n': handle}
      ]);
      _nodes.remove(handle);
      return res is List && res.isNotEmpty && res[0] == 0;
    } catch (_) {
      return false;
    }
  }

  /// Downloads and decrypts an entire file by node handle.
  Future<Uint8List?> downloadFile(String handle) async {
    var node = _nodes[handle];
    if (node == null) {
      await fetchNodes();
      node = _nodes[handle];
    }
    if (node == null) return null;
    final url = await getDownloadUrl(handle);
    if (url == null) return null;
    final res = await http.get(Uri.parse(url));
    if (res.statusCode != 200) return null;
    return MegaCrypto.decryptCtrChunk(
      ciphertext: res.bodyBytes,
      key: node.key,
      baseIv: node.iv,
      byteOffset: 0,
    );
  }

  // ─── Internal API Dispatcher ──────────────────────────────────────

  Future<dynamic> _apiCall(List<Map<String, dynamic>> commands) async {
    _seq++;
    var uriStr = '$_apiBase?id=$_seq';
    if (_sid != null) {
      uriStr += '&sid=$_sid';
    }

    try {
      final res = await http.post(
        Uri.parse(uriStr),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode(commands),
      );

      if (res.statusCode == 200) {
        return jsonDecode(res.body);
      }
    } catch (e) {
      debugPrint('[MegaClient] API call error: $e');
    }
    return null;
  }
}
