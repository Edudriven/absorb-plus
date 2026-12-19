import 'dart:typed_data';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:cached_network_image_platform_interface/cached_network_image_platform_interface.dart'
    show ImageRenderMethodForWeb;
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/audiobookbay_service.dart';
import '../services/torrent_service.dart';
import '../services/udp_tracker_scrape.dart';
import '../widgets/expressive.dart';

// ---------------------------------------------------------------------------
// Public entry points
// ---------------------------------------------------------------------------

/// Opens [TorrentPreviewSheet] from an [AbbSearchResult].
Future<bool?> showTorrentPreviewFromAbb(
  BuildContext context,
  AbbSearchResult result, {
  AudiobookBayService? abbService,
  void Function(String query)? onSearchQuery,
}) {
  return showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (_) => TorrentPreviewSheet.fromAbb(
      result: result,
      abbService: abbService,
      onSearchQuery: onSearchQuery,
    ),
  );
}

/// Opens [TorrentPreviewSheet] from a raw magnet URI or .torrent file path.
Future<void> showTorrentPreviewFromUri(
  BuildContext context, {
  required String magnetOrPath,
  String? title,
  bool isFile = false,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (_) => TorrentPreviewSheet.fromUri(
      magnetOrPath: magnetOrPath,
      title: title,
      isFile: isFile,
    ),
  );
}

// ---------------------------------------------------------------------------
// Sheet widget
// ---------------------------------------------------------------------------

/// Bottom sheet that probes a magnet/torrent and shows availability, file
/// checklist, and a Download button.
class TorrentPreviewSheet extends StatefulWidget {
  const TorrentPreviewSheet._({
    this.abbResult,
    this.magnetUri,
    this.torrentFilePath,
    this.title,
    this.coverUrl,
    this.abbService,
    this.onSearchQuery,
  });

  factory TorrentPreviewSheet.fromAbb({
    required AbbSearchResult result,
    AudiobookBayService? abbService,
    void Function(String query)? onSearchQuery,
  }) =>
      TorrentPreviewSheet._(
        abbResult: result,
        title: result.title,
        coverUrl: result.coverUrl,
        abbService: abbService,
        onSearchQuery: onSearchQuery,
      );

  factory TorrentPreviewSheet.fromUri({
    required String magnetOrPath,
    String? title,
    bool isFile = false,
  }) =>
      TorrentPreviewSheet._(
        magnetUri: isFile ? null : magnetOrPath,
        torrentFilePath: isFile ? magnetOrPath : null,
        title: title,
      );

  final AbbSearchResult? abbResult;

  /// Pre-resolved magnet URI (or null when resolving from [abbResult]).
  final String? magnetUri;
  final String? torrentFilePath;
  final String? title;
  final String? coverUrl;
  final AudiobookBayService? abbService;
  final void Function(String query)? onSearchQuery;

  @override
  State<TorrentPreviewSheet> createState() => _TorrentPreviewSheetState();
}

class _TorrentPreviewSheetState extends State<TorrentPreviewSheet> {
  // ---- loading state ----
  bool _loadingMagnet = false;
  bool _loadingProbe = false;
  bool _inLocalLibrary = false;
  bool _wishlisted = false;
  String? _error;
  String? _probeError;

  // ---- resolved data ----
  String? _resolvedMagnet;
  String? _resolvedInfoHash;
  AbbMagnetDetails? _details;
  TorrentScrapeResult? _scrapeResult;
  TorrentProbeResult? _probeResult;

  // ---- file checklist ----
  final Map<int, bool> _fileSelected = {};
  bool _showJunk = false;

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    _syncWishlistState();
    if (widget.abbResult != null) {
      await _resolveFromAbb();
    } else {
      _resolvedMagnet = widget.magnetUri ?? widget.torrentFilePath;
      _resolvedInfoHash = _extractInfoHash(_resolvedMagnet ?? '');
      await _checkLocalLibrary();
      _syncWishlistState();
      // Skip swarm probing when the book is already imported locally or the
      // torrent is already queued/downloading/completed/imported.
      if (_inLocalLibrary || _isRedundantExisting(_findExistingEntry())) {
        return;
      }
      await _probe();
    }
  }

  String _resolvedTitle() {
    final t = widget.title?.trim();
    if (t != null && t.isNotEmpty && t != 'Untitled') return t;
    final abbT = widget.abbResult?.title.trim();
    if (abbT != null && abbT.isNotEmpty) return abbT;
    final probeName = _probeResult?.name.trim();
    if (probeName != null && probeName.isNotEmpty) return probeName;
    final dn =
        TorrentService.extractDisplayNameFromMagnet(_resolvedMagnet ?? '');
    if (dn != null && dn.isNotEmpty) return dn;
    return 'Untitled';
  }

  // ---------------------------------------------------------------------------
  // Duplicate / wishlist helpers
  // ---------------------------------------------------------------------------

  TorrentEntry? _findExistingEntry() {
    final uri = _resolvedMagnet ?? widget.magnetUri ?? widget.torrentFilePath;
    if (uri == null) return null;
    return TorrentService.instance.findExisting(
      uri,
      infoHash: _resolvedInfoHash,
    );
  }

  /// Whether [entry] is already queued, downloading, completed, or imported —
  /// in which case swarm probing / scraping is unnecessary.
  static bool _isRedundantExisting(TorrentEntry? entry) =>
      entry != null &&
      (entry.state == TorrentState.queued ||
          entry.state == TorrentState.downloading ||
          entry.state == TorrentState.completed ||
          entry.state == TorrentState.imported);

  void _syncWishlistState() {
    final wished = TorrentService.instance.isWishlisted(
      detailsLink: widget.abbResult?.link,
      magnetUri: _resolvedMagnet ?? widget.magnetUri,
      infoHash: _resolvedInfoHash,
    );
    if (mounted && wished != _wishlisted) {
      setState(() => _wishlisted = wished);
    }
  }

  Future<void> _toggleWishlist() async {
    final wished = await TorrentService.instance.toggleWishlist(
      TorrentWishlistItem(
        id: _resolvedInfoHash ??
            widget.abbResult?.link ??
            _resolvedMagnet ??
            widget.magnetUri ??
            widget.torrentFilePath ??
            '',
        title: _resolvedTitle(),
        author: _details?.author,
        coverUrl: widget.coverUrl ?? widget.abbResult?.coverUrl,
        detailsLink: widget.abbResult?.link,
        magnetUri: _resolvedMagnet ?? widget.magnetUri,
        infoHash: _resolvedInfoHash,
        sizeLabel: widget.abbResult?.fileSize,
        addedAt: DateTime.now(),
      ),
    );
    if (mounted) setState(() => _wishlisted = wished);
  }

  Future<void> _checkLocalLibrary() async {
    if (_inLocalLibrary) return;
    final candidates = <String?>[
      widget.title,
      widget.abbResult?.title,
      _probeResult?.name,
      TorrentService.extractDisplayNameFromMagnet(_resolvedMagnet ?? ''),
    ];
    for (final c in candidates) {
      final t = c?.trim();
      if (t == null || t.isEmpty || t == 'Untitled') continue;
      final found = await TorrentService.instance.isAlreadyInLocalLibrary(
        t,
        magnetOrPath: _resolvedMagnet ?? widget.torrentFilePath,
      );
      if (found) {
        if (mounted && !_inLocalLibrary) {
          setState(() => _inLocalLibrary = true);
        }
        return;
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Resolve magnet from ABB detail page
  // ---------------------------------------------------------------------------

  Future<void> _resolveFromAbb() async {
    if (!mounted) return;
    setState(() => _loadingMagnet = true);

    // Cheap duplicate checks first: if the book is already in Local Books or
    // the torrent is already tracked, skip magnet resolution entirely.
    await _checkLocalLibrary();
    if (_inLocalLibrary || _isRedundantExisting(_findExistingEntry())) {
      if (mounted) setState(() => _loadingMagnet = false);
      return;
    }

    try {
      final svc = widget.abbService ?? AudiobookBayService();
      final details = await svc.extractMagnetDetails(widget.abbResult!.link);
      _details = details;
      _resolvedMagnet = details.magnetUri;
      _resolvedInfoHash = details.infoHash;
      if (mounted) setState(() => _loadingMagnet = false);
      _syncWishlistState();

      // Skip scrape + probe when the resolved torrent is already in Local
      // Books or already queued/downloading/completed/imported.
      await _checkLocalLibrary();
      if (_inLocalLibrary || _isRedundantExisting(_findExistingEntry())) {
        return;
      }

      // Fire local duplicate check, scrape, and probe in parallel.
      await Future.wait([
        _runScrape(details.infoHash, details.trackers),
        _probe(),
      ]);
    } catch (e) {
      if (mounted) {
        setState(() {
          _loadingMagnet = false;
          _error = 'Could not load torrent details: $e';
        });
      }
    }
  }

  // ---------------------------------------------------------------------------
  // UDP tracker scrape
  // ---------------------------------------------------------------------------

  Future<void> _runScrape(String hexHash, List<String> trackerUrls) async {
    try {
      final raw = _hexToBytes(hexHash);
      if (raw == null) return;
      final result = await scrapeFirstResponder(trackerUrls, raw);
      if (mounted) setState(() => _scrapeResult = result);
    } catch (_) {}
  }

  // ---------------------------------------------------------------------------
  // TorrentService.probeMagnet
  // ---------------------------------------------------------------------------

  Future<void> _probe() async {
    final uri = _resolvedMagnet ?? widget.torrentFilePath;
    if (uri == null) return;
    if (!mounted) return;
    // No point probing the swarm for a book already in Local Books or a
    // torrent that is already queued/downloaded.
    if (_inLocalLibrary || _isRedundantExisting(_findExistingEntry())) return;
    setState(() {
      _loadingProbe = true;
      _probeError = null;
    });
    try {
      final result = await TorrentService.instance.probeMagnet(uri);
      if (!mounted) return;
      // Pre-select allowed files, hide junk.
      final selected = <int, bool>{};
      for (final f in result.files) {
        if (f.isAllowedByDefault) selected[f.index] = true;
      }
      setState(() {
        _probeResult = result;
        if ((_resolvedInfoHash == null || _resolvedInfoHash!.isEmpty) &&
            result.infoHash.isNotEmpty) {
          _resolvedInfoHash = result.infoHash;
        }
        _fileSelected.addAll(selected);
        _loadingProbe = false;
      });
      _syncWishlistState();
      if (_scrapeResult == null &&
          result.trackers.isNotEmpty &&
          (_resolvedInfoHash?.isNotEmpty ?? false)) {
        _runScrape(_resolvedInfoHash!, result.trackers);
      }
      await _checkLocalLibrary();
    } catch (_) {
      if (mounted) {
        setState(() {
          _loadingProbe = false;
          _probeError =
              'Could not preview files right now — peers may be slow or offline. You can still tap Download to try.';
        });
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Download
  // ---------------------------------------------------------------------------

  Future<void> _startDownload() async {
    final uri = _resolvedMagnet ?? widget.torrentFilePath;
    if (uri == null) return;

    final title = _resolvedTitle();
    final coverUrl = widget.coverUrl ?? widget.abbResult?.coverUrl;

    // Collect user-selected file indices (null = let TorrentService filter by ext).
    List<int>? selectedIndices;
    if (_probeResult != null) {
      selectedIndices = _fileSelected.entries
          .where((e) => e.value)
          .map((e) => e.key)
          .toList();
      if (selectedIndices.isEmpty) selectedIndices = null;
    }

    try {
      await TorrentService.instance.startDownload(
        title,
        uri,
        coverUrl: coverUrl,
        selectedFileIndices: selectedIndices,
        infoHash: _resolvedInfoHash,
      );
    } catch (_) {
      // Error will appear in the downloads screen.
    }
    if (mounted) Navigator.of(context).pop(true);
  }

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  static String? _extractInfoHash(String magnet) {
    final match = RegExp(r'xt=urn:btih:([a-fA-F0-9]{40})',
        caseSensitive: false).firstMatch(magnet);
    return match?.group(1);
  }

  static Uint8List? _hexToBytes(String hex) {
    if (hex.length != 40) return null;
    try {
      final bytes = Uint8List(20);
      for (var i = 0; i < 20; i++) {
        bytes[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
      }
      return bytes;
    } catch (_) {
      return null;
    }
  }

  // ---------------------------------------------------------------------------
  // Build
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final probe = _probeResult;
    final scrape = _scrapeResult;
    final title = _resolvedTitle();
    final coverUrl = widget.coverUrl ?? widget.abbResult?.coverUrl;
    final abb = widget.abbResult;

    return Container(
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
      ),
      child: DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.75,
        minChildSize: 0.4,
        maxChildSize: 0.95,
        builder: (_, scrollCtrl) => Column(
          children: [
            // ── drag handle ──
            Padding(
              padding: const EdgeInsets.only(top: 12, bottom: 4),
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: cs.onSurfaceVariant.withValues(alpha: 0.3),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),

            // ── header actions: wishlist toggle ──
            SizedBox(
              width: double.infinity,
              child: Align(
                alignment: Alignment.centerRight,
                child: Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: IconButton(
                    tooltip: _wishlisted
                        ? 'Remove from wishlist'
                        : 'Add to wishlist',
                    icon: Icon(
                      _wishlisted
                          ? Icons.favorite_rounded
                          : Icons.favorite_border_rounded,
                      color: _wishlisted ? cs.error : cs.onSurfaceVariant,
                    ),
                    onPressed: _toggleWishlist,
                  ),
                ),
              ),
            ),

            // ── scrollable body ──
            Expanded(
              child: ListView(
                controller: scrollCtrl,
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
                children: [
                  // ── cover + meta ──
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _Cover(coverUrl: coverUrl, cs: cs),
                      const SizedBox(width: 16),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              title,
                              style: tt.titleMedium?.copyWith(
                                  fontWeight: FontWeight.w700),
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                            ),
                            if (abb != null) ...[
                              if (abb.language != 'N/A') ...[
                                const SizedBox(height: 4),
                                Text(abb.language,
                                    style: tt.bodySmall
                                        ?.copyWith(color: cs.onSurfaceVariant)),
                              ],
                              if (abb.format != 'N/A' || abb.bitrate != 'N/A') ...[
                                const SizedBox(height: 2),
                                Text(
                                  [
                                    if (abb.format != 'N/A') abb.format,
                                    if (abb.bitrate != 'N/A') abb.bitrate,
                                  ].join(' · '),
                                  style: tt.bodySmall
                                      ?.copyWith(color: cs.onSurfaceVariant),
                                ),
                              ],
                              if (abb.postDate != 'N/A') ...[
                                const SizedBox(height: 2),
                                Text('Posted ${abb.postDate}',
                                    style: tt.bodySmall
                                        ?.copyWith(color: cs.onSurfaceVariant)),
                              ],
                              if (abb.fileSize != 'N/A') ...[
                                const SizedBox(height: 2),
                                Text(abb.fileSize,
                                    style: tt.bodySmall
                                        ?.copyWith(color: cs.onSurfaceVariant)),
                              ],
                            ],
                          ],
                        ),
                      ),
                    ],
                  ),

                  // ── author, narrator, uploader, abridged chips ──
                  if (_details?.author != null ||
                      _details?.narrators != null ||
                      _details?.abridged != null ||
                      (_details?.uploader ?? abb?.uploader) != null) ...[
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        if (_details?.author != null)
                          ActionChip(
                            avatar: const Icon(Icons.person_outline_rounded, size: 16),
                            label: Text('Author: ${_details!.author}'),
                            visualDensity: VisualDensity.compact,
                            onPressed: widget.onSearchQuery == null
                                ? null
                                : () {
                                    Navigator.pop(context);
                                    widget.onSearchQuery!(_details!.author!);
                                  },
                          ),
                        if (_details?.narrators != null)
                          ActionChip(
                            avatar: const Icon(Icons.mic_none_rounded, size: 16),
                            label: Text('Narrator: ${_details!.narrators}'),
                            visualDensity: VisualDensity.compact,
                            onPressed: widget.onSearchQuery == null
                                ? null
                                : () {
                                    Navigator.pop(context);
                                    widget.onSearchQuery!(_details!.narrators!);
                                  },
                          ),
                        if (_details?.abridged != null)
                          Chip(
                            label: Text(_details!.abridged!),
                            visualDensity: VisualDensity.compact,
                          ),
                        if ((_details?.uploader ?? abb?.uploader) != null)
                          ActionChip(
                            avatar: const Icon(Icons.upload_file_outlined, size: 16),
                            label: Text('Uploader: ${_details?.uploader ?? abb!.uploader}'),
                            visualDensity: VisualDensity.compact,
                            onPressed: (_details?.uploaderUrl ?? abb?.uploaderUrl) == null
                                ? null
                                : () {
                                    final uri = Uri.tryParse(
                                        (_details?.uploaderUrl ?? abb!.uploaderUrl)!);
                                    if (uri != null) {
                                      launchUrl(uri, mode: LaunchMode.externalApplication);
                                    }
                                  },
                          ),
                      ],
                    ),
                  ],

                  const SizedBox(height: 20),

                  // ── loading / error ──
                  if (_error != null)
                    _ErrorBanner(error: _error!, cs: cs, tt: tt)
                  else if (_loadingMagnet)
                    const _SectionLoader(label: 'Fetching torrent info…')
                  else ...[
                    // ── live seeders/leechers row ──
                    _ScrapeRow(scrape: scrape, cs: cs, tt: tt),
                    const SizedBox(height: 12),

                    // ── swarm availability badge ──
                    if (_loadingProbe)
                      const _SectionLoader(label: 'Probing swarm…')
                    else
                      _AvailabilityBadge(
                          probe: probe,
                          probeError: _probeError,
                          cs: cs,
                          tt: tt),

                    // ── file checklist ──
                    if (probe != null) ...[
                      const SizedBox(height: 20),
                      _FileChecklist(
                        probe: probe,
                        fileSelected: _fileSelected,
                        showJunk: _showJunk,
                        cs: cs,
                        tt: tt,
                        onToggle: (idx, val) =>
                            setState(() => _fileSelected[idx] = val),
                        onToggleJunk: () =>
                            setState(() => _showJunk = !_showJunk),
                      ),
                    ],
                  ],

                  const SizedBox(height: 24),

                  // ── download button (with duplicate guard) ──
                  Builder(
                    builder: (_) {
                      final existing = _findExistingEntry();
                      final alreadyActive = existing != null &&
                          (existing.state == TorrentState.queued ||
                              existing.state == TorrentState.downloading);
                      final alreadyDone = _inLocalLibrary ||
                          (existing != null &&
                              (existing.state == TorrentState.completed ||
                                  existing.state == TorrentState.imported));
                      final isPaused = existing != null &&
                          existing.state == TorrentState.paused;

                      final String btnLabel;
                      if (alreadyActive) {
                        btnLabel = 'Already in queue';
                      } else if (_inLocalLibrary) {
                        btnLabel = 'Already in Local Books';
                      } else if (alreadyDone) {
                        btnLabel = 'Already downloaded';
                      } else if (isPaused) {
                        btnLabel = 'Resume download';
                      } else {
                        btnLabel = 'Download';
                      }

                      return SizedBox(
                        width: double.infinity,
                        child: FilledButton.icon(
                          icon: Icon(
                            alreadyActive || alreadyDone
                                ? Icons.check_circle_outline_rounded
                                : (isPaused
                                    ? Icons.play_arrow_rounded
                                    : Icons.download_rounded),
                            size: 20,
                          ),
                          label: Text(btnLabel),
                          onPressed: (_loadingMagnet ||
                                  _error != null ||
                                  alreadyActive ||
                                  alreadyDone)
                              ? null
                              : _startDownload,
                        ),
                      );
                    },
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Sub-widgets
// ---------------------------------------------------------------------------

class _Cover extends StatelessWidget {
  const _Cover({required this.coverUrl, required this.cs});

  final String? coverUrl;
  final ColorScheme cs;

  @override
  Widget build(BuildContext context) {
    final url = coverUrl;
    Widget img;
    if (url != null && url.isNotEmpty) {
      img = CachedNetworkImage(
        imageRenderMethodForWeb: ImageRenderMethodForWeb.HttpGet,
        imageUrl: url,
        fit: BoxFit.cover,
        placeholder: (_, __) => _placeholder(),
        errorWidget: (_, __, ___) => _placeholder(),
      );
    } else {
      img = _placeholder();
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: SizedBox(width: 72, height: 72, child: img),
    );
  }

  Widget _placeholder() => Container(
        color: cs.surfaceContainerHighest,
        child: Center(
          child: Icon(Icons.headphones_rounded,
              size: 32, color: cs.onSurfaceVariant.withValues(alpha: 0.5)),
        ),
      );
}

// ── Live seeders / leechers ──────────────────────────────────────────────────

class _ScrapeRow extends StatelessWidget {
  const _ScrapeRow(
      {required this.scrape, required this.cs, required this.tt});

  final TorrentScrapeResult? scrape;
  final ColorScheme cs;
  final TextTheme tt;

  @override
  Widget build(BuildContext context) {
    if (scrape == null) return const SizedBox.shrink();
    return Row(
      children: [
        _Chip(
          icon: Icons.person_rounded,
          label: '${scrape!.seeders} seeders',
          color: scrape!.seeders > 0 ? Colors.green : cs.error,
          cs: cs,
          tt: tt,
        ),
        const SizedBox(width: 8),
        _Chip(
          icon: Icons.downloading_rounded,
          label: '${scrape!.leechers} leechers',
          color: cs.onSurfaceVariant,
          cs: cs,
          tt: tt,
        ),
      ],
    );
  }
}

class _Chip extends StatelessWidget {
  const _Chip({
    required this.icon,
    required this.label,
    required this.color,
    required this.cs,
    required this.tt,
  });

  final IconData icon;
  final String label;
  final Color color;
  final ColorScheme cs;
  final TextTheme tt;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: color),
          const SizedBox(width: 4),
          Text(label,
              style: tt.labelSmall?.copyWith(
                  color: cs.onSurface, fontWeight: FontWeight.w600)),
        ],
      ),
    );
  }
}

// ── Availability badge ───────────────────────────────────────────────────────

class _AvailabilityBadge extends StatelessWidget {
  const _AvailabilityBadge({
    required this.probe,
    required this.cs,
    required this.tt,
    this.probeError,
  });

  final TorrentProbeResult? probe;
  final String? probeError;
  final ColorScheme cs;
  final TextTheme tt;

  @override
  Widget build(BuildContext context) {
    if (probe == null) {
      if (probeError == null) return const SizedBox.shrink();
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest.withValues(alpha: 0.6),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          children: [
            Icon(Icons.info_outline_rounded, size: 18, color: cs.onSurfaceVariant),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                probeError!,
                style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              ),
            ),
          ],
        ),
      );
    }

    final fullCopies = probe!.distributedFullCopies;
    final seeds = probe!.numSeeds;
    final fraction = probe!.distributedFraction;

    final bool available = fullCopies >= 1 || seeds > 0;
    final color = available ? Colors.green : cs.error;
    final icon = available
        ? Icons.check_circle_outline_rounded
        : Icons.warning_amber_rounded;
    final String label;
    if (available) {
      label = fullCopies >= 1
          ? '100% available · $fullCopies full ${fullCopies == 1 ? 'copy' : 'copies'} in swarm'
          : '100% available · $seeds seeds';
    } else {
      final pct = ((fullCopies + fraction) * 100).round();
      label = 'Partial swarm ($pct% available, $seeds seeds)';
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.3)),
      ),
      child: Row(
        children: [
          Icon(icon, size: 18, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(label,
                style: tt.bodySmall
                    ?.copyWith(color: color, fontWeight: FontWeight.w600)),
          ),
        ],
      ),
    );
  }
}

// ── File checklist ───────────────────────────────────────────────────────────

class _FileChecklist extends StatelessWidget {
  const _FileChecklist({
    required this.probe,
    required this.fileSelected,
    required this.showJunk,
    required this.cs,
    required this.tt,
    required this.onToggle,
    required this.onToggleJunk,
  });

  final TorrentProbeResult probe;
  final Map<int, bool> fileSelected;
  final bool showJunk;
  final ColorScheme cs;
  final TextTheme tt;
  final void Function(int idx, bool val) onToggle;
  final VoidCallback onToggleJunk;

  @override
  Widget build(BuildContext context) {
    final allowed = probe.files
        .where((f) => f.isAllowedByDefault)
        .toList();
    final junk = probe.files
        .where((f) => !f.isAllowedByDefault)
        .toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text('Files',
                style: tt.titleSmall
                    ?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(width: 6),
            Text('(${allowed.length} audio/ebook/cover)',
                style: tt.bodySmall
                    ?.copyWith(color: cs.onSurfaceVariant)),
          ],
        ),
        const SizedBox(height: 8),
        for (final f in allowed)
          _FileTile(
            file: f,
            selected: fileSelected[f.index] ?? false,
            cs: cs,
            tt: tt,
            onToggle: (v) => onToggle(f.index, v),
          ),
        if (junk.isNotEmpty) ...[
          const SizedBox(height: 4),
          GestureDetector(
            onTap: onToggleJunk,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: [
                  Icon(
                    showJunk
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 18,
                    color: cs.onSurfaceVariant,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    '${junk.length} other file${junk.length > 1 ? 's' : ''} '
                    '(not downloaded)',
                    style: tt.bodySmall
                        ?.copyWith(color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ),
          if (showJunk)
            for (final f in junk)
              _FileTile(
                file: f,
                selected: false,
                cs: cs,
                tt: tt,
                onToggle: null, // junk files are never selectable
              ),
        ],
      ],
    );
  }
}

class _FileTile extends StatelessWidget {
  const _FileTile({
    required this.file,
    required this.selected,
    required this.cs,
    required this.tt,
    required this.onToggle,
  });

  final TorrentFileInfo file;
  final bool selected;
  final ColorScheme cs;
  final TextTheme tt;
  final void Function(bool)? onToggle;

  @override
  Widget build(BuildContext context) {
    final name = file.path.split('/').last;
    final size = _formatBytes(file.size);
    final enabled = onToggle != null;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          Checkbox(
            value: selected,
            onChanged: enabled ? (v) => onToggle!(v ?? false) : null,
            visualDensity: VisualDensity.compact,
          ),
          const SizedBox(width: 4),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  name,
                  style: tt.bodySmall?.copyWith(
                    color: enabled ? cs.onSurface : cs.onSurfaceVariant,
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                Text(
                  size,
                  style: tt.labelSmall
                      ?.copyWith(color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  static String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}

// ── Minor helper widgets ─────────────────────────────────────────────────────

class _SectionLoader extends StatelessWidget {
  const _SectionLoader({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Row(
      children: [
        const AdaptiveSpinner(strokeWidth: 2),
        const SizedBox(width: 10),
        Text(label,
            style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
      ],
    );
  }
}

class _ErrorBanner extends StatelessWidget {
  const _ErrorBanner(
      {required this.error, required this.cs, required this.tt});

  final String error;
  final ColorScheme cs;
  final TextTheme tt;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.errorContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Icon(Icons.error_outline_rounded, color: cs.onErrorContainer),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              error,
              style: tt.bodySmall?.copyWith(color: cs.onErrorContainer),
            ),
          ),
        ],
      ),
    );
  }
}
