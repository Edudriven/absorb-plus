import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

// ---------------------------------------------------------------------------
// Model
// ---------------------------------------------------------------------------

/// Live peer counts returned by a BEP-15 UDP tracker scrape.
class TorrentScrapeResult {
  const TorrentScrapeResult({
    required this.seeders,
    required this.leechers,
    required this.completed,
  });

  /// Peers that have the complete torrent (100 %).
  final int seeders;

  /// Peers still downloading (partial).
  final int leechers;

  /// Total number of times the torrent was completed.
  final int completed;

  @override
  String toString() =>
      'TorrentScrapeResult(seeders: $seeders, leechers: $leechers, '
      'completed: $completed)';
}

// ---------------------------------------------------------------------------
// BEP-15 constants
// ---------------------------------------------------------------------------

const int _connectAction = 0;
const int _scrapeAction = 2;
const int _errorAction = 3;

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

/// Scrapes [trackerUrl] for the torrent identified by [infoHash].
///
/// [infoHash] must be exactly 20 bytes (raw SHA-1, **not** hex-encoded).
///
/// [timeout] controls each individual UDP round-trip (default 5 s).
///
/// Returns `null` when the tracker is unreachable or returns a protocol
/// error rather than throwing, so callers can try the next tracker without
/// exception handling.
Future<TorrentScrapeResult?> scrapeBep15(
  String trackerUrl,
  Uint8List infoHash, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  if (infoHash.length != 20) {
    throw ArgumentError.value(
      infoHash,
      'infoHash',
      'Must be exactly 20 bytes',
    );
  }

  final uri = Uri.parse(trackerUrl);
  if (uri.scheme != 'udp') {
    throw ArgumentError.value(trackerUrl, 'trackerUrl', 'Only udp:// is supported');
  }

  final host = uri.host;
  final port = uri.port;

  RawDatagramSocket? socket;
  try {
    // -----------------------------------------------------------------------
    // Resolve host
    // -----------------------------------------------------------------------
    final addresses = await InternetAddress.lookup(host)
        .timeout(timeout, onTimeout: () => []);
    if (addresses.isEmpty) return null;

    socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    socket.timeout(timeout);

    final random = Random.secure();
    final transactionId = random.nextInt(0x7FFFFFFF);

    // -----------------------------------------------------------------------
    // Phase 1 — Connect (BEP-15 §)
    // -----------------------------------------------------------------------
    final connectRequest = buildConnectRequest(transactionId);
    socket.send(connectRequest, addresses.first, port);

    final connectResponse = await _receive(socket, timeout);
    if (connectResponse == null || connectResponse.length < 16) return null;

    final connectData = ByteData.sublistView(connectResponse);
    if (connectData.getInt32(0) != _connectAction) return null; // wrong action
    if (connectData.getInt32(4) != transactionId) return null;  // wrong tx id

    // connectionId is a 64-bit value spanning bytes 8-15.
    final connIdHi = connectData.getUint32(8);
    final connIdLo = connectData.getUint32(12);

    // -----------------------------------------------------------------------
    // Phase 2 — Scrape (BEP-15 §)
    // -----------------------------------------------------------------------
    final scrapeRequest = buildScrapeRequest(
      connIdHi,
      connIdLo,
      transactionId,
      infoHash,
    );
    socket.send(scrapeRequest, addresses.first, port);

    final scrapeResponse = await _receive(socket, timeout);
    if (scrapeResponse == null || scrapeResponse.length < 20) return null;

    final scrapeData = ByteData.sublistView(scrapeResponse);
    final action = scrapeData.getInt32(0);
    if (action == _errorAction) return null;
    if (action != _scrapeAction) return null;
    if (scrapeData.getInt32(4) != transactionId) return null;

    // Scrape response body starts at byte 8: seeders (4), completed (4),
    // leechers (4) — one entry per info hash.
    final seeders   = scrapeData.getInt32(8);
    final completed = scrapeData.getInt32(12);
    final leechers  = scrapeData.getInt32(16);

    return TorrentScrapeResult(
      seeders: seeders,
      leechers: leechers,
      completed: completed,
    );
  } on Exception {
    return null;
  } finally {
    socket?.close();
  }
}

/// Scrapes the first responding tracker from [trackerUrls] (tried in order).
///
/// Falls back to [publicFallbackTrackers] when [trackerUrls] yields no
/// result. Returns `null` when no tracker responds.
Future<TorrentScrapeResult?> scrapeFirstResponder(
  List<String> trackerUrls,
  Uint8List infoHash, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final allTrackers = [
    ...trackerUrls.where((u) => u.startsWith('udp://')),
    ...publicFallbackTrackers,
  ];

  for (final tracker in allTrackers) {
    final result = await scrapeBep15(tracker, infoHash, timeout: timeout);
    if (result != null) return result;
  }
  return null;
}

/// Well-known public trackers used as a fallback.
const List<String> publicFallbackTrackers = [
  'udp://tracker.openbittorrent.com:80',
  'udp://tracker.opentrackr.org:1337',
  'udp://open.demonii.com:1337',
  'udp://tracker.coppersurfer.tk:6969',
  'udp://tracker.leechers-paradise.org:6969',
];

// ---------------------------------------------------------------------------
// Packet builders (also used directly by unit tests)
// ---------------------------------------------------------------------------

/// Builds a BEP-15 connect request packet (16 bytes).
///
/// ```
/// Offset  Size  Name            Value
///  0       8    connection_id   0x41727101980
///  8       4    action          0 (connect)
/// 12       4    transaction_id  <random>
/// ```
Uint8List buildConnectRequest(int transactionId) {
  final buf = ByteData(16);
  // connection_id: 0x0000041727101980 (big-endian 64-bit)
  buf.setUint32(0, 0x00000417);
  buf.setUint32(4, 0x27101980);
  buf.setInt32(8, _connectAction);
  buf.setInt32(12, transactionId);
  return buf.buffer.asUint8List();
}

/// Builds a BEP-15 scrape request packet (36 bytes for one info hash).
///
/// ```
/// Offset  Size  Name            Value
///  0       8    connection_id   <from connect response>
///  8       4    action          2 (scrape)
/// 12       4    transaction_id  <same as connect>
/// 16      20    info_hash       <SHA-1>
/// ```
Uint8List buildScrapeRequest(
  int connIdHi,
  int connIdLo,
  int transactionId,
  Uint8List infoHash,
) {
  assert(infoHash.length == 20);
  final buf = ByteData(36);
  buf.setUint32(0, connIdHi);
  buf.setUint32(4, connIdLo);
  buf.setInt32(8, _scrapeAction);
  buf.setInt32(12, transactionId);
  for (var i = 0; i < 20; i++) {
    buf.setUint8(16 + i, infoHash[i]);
  }
  return buf.buffer.asUint8List();
}

/// Parses the connection_id high/low halves and transaction_id from a
/// connect response (for testing without a live socket).
///
/// Returns `(connIdHi, connIdLo, txId)` or null when the buffer is too short.
(int connIdHi, int connIdLo, int txId)? parseConnectResponse(
  Uint8List data,
) {
  if (data.length < 16) return null;
  final bd = ByteData.sublistView(data);
  return (bd.getUint32(8), bd.getUint32(12), bd.getInt32(4));
}

/// Parses a BEP-15 scrape response body for one torrent.
///
/// Returns `(seeders, completed, leechers)` or null when the buffer is
/// too short or the action field is unexpected.
(int seeders, int completed, int leechers)? parseScrapeResponse(
  Uint8List data,
) {
  if (data.length < 20) return null;
  final bd = ByteData.sublistView(data);
  if (bd.getInt32(0) != _scrapeAction) return null;
  return (bd.getInt32(8), bd.getInt32(12), bd.getInt32(16));
}

// ---------------------------------------------------------------------------
// Private helpers
// ---------------------------------------------------------------------------

/// Waits up to [timeout] for one datagram on [socket].
Future<Uint8List?> _receive(
  RawDatagramSocket socket,
  Duration timeout,
) async {
  final completer = Completer<Uint8List?>();
  late StreamSubscription<RawSocketEvent> sub;

  final timer = Timer(timeout, () {
    if (!completer.isCompleted) {
      completer.complete(null);
      sub.cancel();
    }
  });

  sub = socket.listen((event) {
    if (event == RawSocketEvent.read) {
      final datagram = socket.receive();
      if (datagram != null && !completer.isCompleted) {
        completer.complete(datagram.data);
        sub.cancel();
        timer.cancel();
      }
    }
  });

  return completer.future;
}
