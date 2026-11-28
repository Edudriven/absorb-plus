String normalizeServerUrl(String value) {
  var url = value.trim().replaceAll(RegExp(r'\s+'), '');
  if (url.isEmpty) return '';

  // Clean up any accidental http(s):// prepended to gdrive:// or mega://
  if (url.toLowerCase().startsWith('http://gdrive://')) {
    url = url.substring('http://'.length);
  } else if (url.toLowerCase().startsWith('https://gdrive://')) {
    url = url.substring('https://'.length);
  } else if (url.toLowerCase().startsWith('http://mega://')) {
    url = url.substring('http://'.length);
  } else if (url.toLowerCase().startsWith('https://mega://')) {
    url = url.substring('https://'.length);
  }

  // Preserve Google Drive & MEGA Cloud pseudo-protocols
  if (url.toLowerCase().startsWith('gdrive://') || url.toLowerCase().startsWith('mega://')) {
    return url.replaceAll(RegExp(r'/+$'), '');
  }

  if (!RegExp(r'^https?://', caseSensitive: false).hasMatch(url)) {
    url = 'http://$url';
  }

  return url.replaceAll(RegExp(r'/+$'), '');
}

String? serverUrlFromWebOrigin(Uri pageUri) {
  final scheme = pageUri.scheme.toLowerCase();
  if ((scheme != 'http' && scheme != 'https') || pageUri.host.isEmpty) {
    return null;
  }

  return pageUri.origin;
}
