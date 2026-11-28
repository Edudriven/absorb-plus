import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// Response from Microsoft OAuth device code endpoint.
class OneDriveDeviceCodeResponse {
  final String deviceCode;
  final String userCode;
  final String verificationUri;
  final int expiresIn;
  final int interval;
  final String message;

  OneDriveDeviceCodeResponse({
    required this.deviceCode,
    required this.userCode,
    required this.verificationUri,
    required this.expiresIn,
    required this.interval,
    required this.message,
  });

  factory OneDriveDeviceCodeResponse.fromJson(Map<String, dynamic> json) =>
      OneDriveDeviceCodeResponse(
        deviceCode: json['device_code'] as String? ?? '',
        userCode: json['user_code'] as String? ?? '',
        verificationUri: json['verification_uri'] as String? ??
            json['verification_url'] as String? ??
            'https://microsoft.com/devicelogin',
        expiresIn: (json['expires_in'] as num?)?.toInt() ?? 900,
        interval: (json['interval'] as num?)?.toInt() ?? 5,
        message: json['message'] as String? ?? '',
      );
}

/// Represents a file or folder in Microsoft OneDrive.
class OneDriveNode {
  final String id;
  final String name;
  final String? parentId;
  final int size;
  final bool isFolder;
  final String? mimeType;
  final String? downloadUrl;
  final DateTime updatedAt;

  OneDriveNode({
    required this.id,
    required this.name,
    this.parentId,
    required this.size,
    required this.isFolder,
    this.mimeType,
    this.downloadUrl,
    required this.updatedAt,
  });

  bool get isAudio {
    if (isFolder) return false;
    final lower = name.toLowerCase();
    return lower.endsWith('.mp3') ||
        lower.endsWith('.m4b') ||
        lower.endsWith('.m4a') ||
        lower.endsWith('.flac') ||
        lower.endsWith('.aac') ||
        lower.endsWith('.ogg') ||
        lower.endsWith('.opus') ||
        lower.endsWith('.wav') ||
        lower.endsWith('.wma');
  }

  bool get isCoverImage {
    if (isFolder) return false;
    final lower = name.toLowerCase();
    return lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.png') ||
        lower.endsWith('.webp');
  }

  factory OneDriveNode.fromJson(Map<String, dynamic> json) {
    final fileObj = json['file'] as Map<String, dynamic>?;
    final folderObj = json['folder'] as Map<String, dynamic>?;
    final parentRef = json['parentReference'] as Map<String, dynamic>?;
    final lastMod = json['lastModifiedDateTime'] as String?;

    return OneDriveNode(
      id: json['id'] as String? ?? '',
      name: json['name'] as String? ?? '',
      parentId: parentRef?['id'] as String?,
      size: (json['size'] as num?)?.toInt() ?? 0,
      isFolder: folderObj != null,
      mimeType: fileObj?['mimeType'] as String?,
      downloadUrl: json['@microsoft.graph.downloadUrl'] as String?,
      updatedAt: lastMod != null
          ? (DateTime.tryParse(lastMod) ?? DateTime.now())
          : DateTime.now(),
    );
  }
}

/// Standalone Microsoft OneDrive client for streaming audiobooks and cloud sync
/// using Microsoft Graph API v1.0.
class OneDriveClient {
  static final OneDriveClient instance = OneDriveClient._();
  OneDriveClient._();

  static const String defaultClientId = '';
  static const String _tokenEndpoint =
      'https://login.microsoftonline.com/common/oauth2/v2.0/token';
  static const String _deviceCodeEndpoint =
      'https://login.microsoftonline.com/common/oauth2/v2.0/devicecode';
  static const String _graphBase = 'https://graph.microsoft.com/v1.0';

  static const String _accessTokenKey = 'onedrive_access_token';
  static const String _refreshTokenKey = 'onedrive_refresh_token';
  static const String _tokenExpiryKey = 'onedrive_token_expiry';
  static const String _userEmailKey = 'onedrive_user_email';
  static const String _userNameKey = 'onedrive_user_name';
  static const String _clientIdKey = 'onedrive_custom_client_id';

  String? lastAuthError;

  String? _accessToken;
  String? _refreshToken;
  DateTime? _tokenExpiry;
  String? _userEmail;
  String? _userName;

  String? get accessToken => _accessToken;
  String? get userEmail => _userEmail;
  String? get userName => _userName;
  bool get isLoggedIn =>
      _accessToken != null &&
      _accessToken!.isNotEmpty &&
      _userEmail != null &&
      _userEmail!.isNotEmpty;

  final Map<String, OneDriveNode> _cachedNodes = {};
  Map<String, OneDriveNode> get cachedNodes => Map.unmodifiable(_cachedNodes);

  Future<String> _getClientId() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_clientIdKey) ?? defaultClientId;
  }

  Future<String?> getCustomClientId() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_clientIdKey);
  }

  Future<void> setCustomClientId(String? id) async {
    final prefs = await SharedPreferences.getInstance();
    if (id != null && id.trim().isNotEmpty) {
      await prefs.setString(_clientIdKey, id.trim());
    } else {
      await prefs.remove(_clientIdKey);
    }
  }

  /// Restores saved session from SharedPreferences on app startup.
  Future<bool> restoreSession() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _accessToken = prefs.getString(_accessTokenKey);
      _refreshToken = prefs.getString(_refreshTokenKey);
      _userEmail = prefs.getString(_userEmailKey);
      _userName = prefs.getString(_userNameKey);

      final expiryMs = prefs.getInt(_tokenExpiryKey);
      if (expiryMs != null) {
        _tokenExpiry = DateTime.fromMillisecondsSinceEpoch(expiryMs);
      }

      if (_accessToken != null && _accessToken!.isNotEmpty) {
        if (_tokenExpiry != null && DateTime.now().isAfter(_tokenExpiry!)) {
          // Token expired, refresh it
          final refreshed = await refreshAccessToken();
          return refreshed;
        }
        return true;
      }
      return false;
    } catch (e) {
      debugPrint('[OneDriveClient] Error restoring session: $e');
      return false;
    }
  }

  /// Refreshes the access token using the stored refresh token.
  Future<bool> refreshAccessToken() async {
    if (_refreshToken == null || _refreshToken!.isEmpty) return false;
    try {
      final clientId = await _getClientId();
      final res = await http.post(
        Uri.parse(_tokenEndpoint),
        headers: {'Content-Type': 'application/x-www-form-urlencoded'},
        body: {
          'client_id': clientId,
          'grant_type': 'refresh_token',
          'refresh_token': _refreshToken!,
          'scope': 'Files.ReadWrite User.Read offline_access',
        },
      );

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        await _saveTokenData(data);
        debugPrint('[OneDriveClient] Successfully refreshed OneDrive access token.');
        return true;
      } else {
        debugPrint('[OneDriveClient] Refresh token failed (${res.statusCode}): ${res.body}');
        return false;
      }
    } catch (e) {
      debugPrint('[OneDriveClient] Error refreshing token: $e');
      return false;
    }
  }

  /// Initiates Device Code Authorization Flow.
  Future<OneDriveDeviceCodeResponse?> initiateDeviceCode() async {
    lastAuthError = null;
    try {
      final clientId = await _getClientId();
      if (clientId.isEmpty) {
        lastAuthError = 'No Microsoft Application (Client) ID configured.';
        return null;
      }
      final res = await http.post(
        Uri.parse(_deviceCodeEndpoint),
        headers: {'Content-Type': 'application/x-www-form-urlencoded'},
        body: {
          'client_id': clientId,
          'scope': 'Files.ReadWrite User.Read offline_access',
        },
      );

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        return OneDriveDeviceCodeResponse.fromJson(data);
      } else {
        try {
          final errData = jsonDecode(res.body) as Map<String, dynamic>;
          lastAuthError = errData['error_description'] ?? 'HTTP ${res.statusCode}';
        } catch (_) {
          lastAuthError = 'HTTP ${res.statusCode}: ${res.body}';
        }
        debugPrint('[OneDriveClient] initiateDeviceCode error (${res.statusCode}): ${res.body}');
        return null;
      }
    } catch (e) {
      lastAuthError = e.toString();
      debugPrint('[OneDriveClient] Error initiating device code: $e');
      return null;
    }
  }

  /// Polls the token endpoint until the user finishes entering the code or it expires.
  Future<bool> pollDeviceCode(OneDriveDeviceCodeResponse deviceCode) async {
    final clientId = await _getClientId();
    final interval = Duration(seconds: deviceCode.interval.clamp(3, 30));
    final expiryTime = DateTime.now().add(Duration(seconds: deviceCode.expiresIn));

    while (DateTime.now().isBefore(expiryTime)) {
      await Future.delayed(interval);

      try {
        final res = await http.post(
          Uri.parse(_tokenEndpoint),
          headers: {'Content-Type': 'application/x-www-form-urlencoded'},
          body: {
            'client_id': clientId,
            'grant_type': 'urn:ietf:params:oauth:grant-type:device_code',
            'device_code': deviceCode.deviceCode,
          },
        );

        if (res.statusCode == 200) {
          final data = jsonDecode(res.body) as Map<String, dynamic>;
          await _saveTokenData(data);
          await _fetchUserInfo();
          return true;
        }

        final err = jsonDecode(res.body) as Map<String, dynamic>?;
        final error = err?['error'] as String?;
        if (error == 'authorization_pending') {
          continue;
        } else if (error == 'slow_down') {
          await Future.delayed(const Duration(seconds: 5));
          continue;
        } else {
          debugPrint('[OneDriveClient] Device code authorization stopped: $error');
          return false;
        }
      } catch (e) {
        debugPrint('[OneDriveClient] Polling error: $e');
      }
    }
    return false;
  }

  /// Direct token sign-in (for manual token, bearer, or external auth).
  Future<bool> loginWithTokens({
    required String accessToken,
    String? refreshToken,
    int? expiresIn,
  }) async {
    await _saveTokenData({
      'access_token': accessToken,
      if (refreshToken != null) 'refresh_token': refreshToken,
      if (expiresIn != null) 'expires_in': expiresIn,
    });
    return _fetchUserInfo();
  }

  Future<void> _saveTokenData(Map<String, dynamic> data) async {
    final prefs = await SharedPreferences.getInstance();
    _accessToken = data['access_token'] as String?;
    if (data.containsKey('refresh_token')) {
      _refreshToken = data['refresh_token'] as String?;
    }
    final expiresIn = (data['expires_in'] as num?)?.toInt() ?? 3600;
    _tokenExpiry = DateTime.now().add(Duration(seconds: expiresIn - 60));

    if (_accessToken != null) {
      await prefs.setString(_accessTokenKey, _accessToken!);
    }
    if (_refreshToken != null) {
      await prefs.setString(_refreshTokenKey, _refreshToken!);
    }
    if (_tokenExpiry != null) {
      await prefs.setInt(_tokenExpiryKey, _tokenExpiry!.millisecondsSinceEpoch);
    }
  }

  Future<bool> _fetchUserInfo() async {
    try {
      final res = await _graphGet('/me');
      if (res != null && res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        _userEmail = data['userPrincipalName'] as String? ?? data['mail'] as String?;
        _userName = data['displayName'] as String? ?? _userEmail;

        final prefs = await SharedPreferences.getInstance();
        if (_userEmail != null) await prefs.setString(_userEmailKey, _userEmail!);
        if (_userName != null) await prefs.setString(_userNameKey, _userName!);
        return true;
      }
      return false;
    } catch (e) {
      debugPrint('[OneDriveClient] Error fetching user info: $e');
      return false;
    }
  }

  /// Signs out and cleans up saved credentials.
  static Future<void> signOut() async {
    final client = OneDriveClient.instance;
    client._accessToken = null;
    client._refreshToken = null;
    client._userEmail = null;
    client._userName = null;
    client._cachedNodes.clear();

    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_accessTokenKey);
    await prefs.remove(_refreshTokenKey);
    await prefs.remove(_tokenExpiryKey);
    await prefs.remove(_userEmailKey);
    await prefs.remove(_userNameKey);
  }

  Future<http.Response?> _graphGet(String path, {Map<String, String>? headers}) async {
    if (_tokenExpiry != null && DateTime.now().isAfter(_tokenExpiry!)) {
      await refreshAccessToken();
    }
    if (_accessToken == null) return null;

    final url = path.startsWith('http') ? Uri.parse(path) : Uri.parse('$_graphBase$path');
    final combinedHeaders = {
      'Authorization': 'Bearer $_accessToken',
      ...?headers,
    };

    var res = await http.get(url, headers: combinedHeaders);
    if (res.statusCode == 401) {
      final refreshed = await refreshAccessToken();
      if (refreshed) {
        combinedHeaders['Authorization'] = 'Bearer $_accessToken';
        res = await http.get(url, headers: combinedHeaders);
      }
    }
    return res;
  }

  /// Fetches children of a folder in OneDrive.
  Future<List<OneDriveNode>> getChildren(String folderId) async {
    try {
      final path = folderId == 'root'
          ? '/me/drive/root/children?\$top=1000'
          : '/me/drive/items/$folderId/children?\$top=1000';
      final res = await _graphGet(path);
      if (res != null && res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        final values = data['value'] as List<dynamic>? ?? [];
        final nodes = <OneDriveNode>[];
        for (final v in values) {
          if (v is Map<String, dynamic>) {
            final node = OneDriveNode.fromJson(v);
            _cachedNodes[node.id] = node;
            nodes.add(node);
          }
        }
        return nodes;
      }
    } catch (e) {
      debugPrint('[OneDriveClient] Error getting children of $folderId: $e');
    }
    return const [];
  }

  /// Gets node metadata for a specific item.
  Future<OneDriveNode?> getNode(String itemId) async {
    if (_cachedNodes.containsKey(itemId)) return _cachedNodes[itemId];
    try {
      final res = await _graphGet('/me/drive/items/$itemId');
      if (res != null && res.statusCode == 200) {
        final node = OneDriveNode.fromJson(jsonDecode(res.body) as Map<String, dynamic>);
        _cachedNodes[node.id] = node;
        return node;
      }
    } catch (e) {
      debugPrint('[OneDriveClient] Error fetching node $itemId: $e');
    }
    return null;
  }

  /// Creates a folder in OneDrive.
  Future<OneDriveNode?> createFolder(String name, {String parentId = 'root'}) async {
    if (_tokenExpiry != null && DateTime.now().isAfter(_tokenExpiry!)) {
      await refreshAccessToken();
    }
    if (_accessToken == null) return null;

    final path = parentId == 'root'
        ? '/me/drive/root/children'
        : '/me/drive/items/$parentId/children';

    try {
      final res = await http.post(
        Uri.parse('$_graphBase$path'),
        headers: {
          'Authorization': 'Bearer $_accessToken',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'name': name,
          'folder': <String, dynamic>{},
          '@microsoft.graph.conflictBehavior': 'rename',
        }),
      );

      if (res.statusCode == 200 || res.statusCode == 201) {
        final node = OneDriveNode.fromJson(jsonDecode(res.body) as Map<String, dynamic>);
        _cachedNodes[node.id] = node;
        return node;
      }
    } catch (e) {
      debugPrint('[OneDriveClient] Error creating folder $name: $e');
    }
    return null;
  }

  /// Downloads file bytes from OneDrive.
  Future<Uint8List?> downloadFile(String fileId) async {
    try {
      final res = await _graphGet('/me/drive/items/$fileId/content');
      if (res != null && res.statusCode == 200) {
        return res.bodyBytes;
      }
    } catch (e) {
      debugPrint('[OneDriveClient] Error downloading file $fileId: $e');
    }
    return null;
  }

  /// Uploads a file up to 4MB directly to OneDrive.
  Future<OneDriveNode?> uploadFile({
    required String name,
    required Uint8List content,
    String parentId = 'root',
  }) async {
    if (_tokenExpiry != null && DateTime.now().isAfter(_tokenExpiry!)) {
      await refreshAccessToken();
    }
    if (_accessToken == null) return null;

    final path = parentId == 'root'
        ? '/me/drive/root:/$name:/content'
        : '/me/drive/items/$parentId:/$name:/content';

    try {
      final res = await http.put(
        Uri.parse('$_graphBase$path'),
        headers: {
          'Authorization': 'Bearer $_accessToken',
          'Content-Type': 'application/octet-stream',
        },
        body: content,
      );

      if (res.statusCode == 200 || res.statusCode == 201) {
        final node = OneDriveNode.fromJson(jsonDecode(res.body) as Map<String, dynamic>);
        _cachedNodes[node.id] = node;
        return node;
      } else {
        debugPrint('[OneDriveClient] uploadFile failed (${res.statusCode}): ${res.body}');
      }
    } catch (e) {
      debugPrint('[OneDriveClient] Error uploading file $name: $e');
    }
    return null;
  }

  /// Deletes an item from OneDrive.
  Future<bool> deleteNode(String itemId) async {
    if (_tokenExpiry != null && DateTime.now().isAfter(_tokenExpiry!)) {
      await refreshAccessToken();
    }
    if (_accessToken == null) return false;

    try {
      final res = await http.delete(
        Uri.parse('$_graphBase/me/drive/items/$itemId'),
        headers: {'Authorization': 'Bearer $_accessToken'},
      );
      if (res.statusCode == 204 || res.statusCode == 200) {
        _cachedNodes.remove(itemId);
        return true;
      }
    } catch (e) {
      debugPrint('[OneDriveClient] Error deleting node $itemId: $e');
    }
    return false;
  }
}
