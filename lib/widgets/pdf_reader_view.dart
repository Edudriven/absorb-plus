import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;
import 'expressive.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:provider/provider.dart';
import '../l10n/app_localizations.dart';
import '../providers/auth_provider.dart';
import '../providers/library_provider.dart';
import '../services/api_service.dart';
import '../services/ebook_annotation_service.dart';
import '../services/ebook_cache.dart';
import '../services/ebook_history.dart';
import '../services/progress_sync_service.dart';
import '../services/volume_key_service.dart';
import '../utils/app_platform.dart';
import '../utils/devanagari_text.dart';
import 'absorbing_shared.dart' show dateLabel, timeOfDay;
import 'adaptive_modal.dart';
import 'quote_share_sheet.dart';

/// Full-screen PDF reader. PDFs are fixed-layout, so this is deliberately
/// simpler than the EPUB reader (no font/margin/theme reflow): page scrolling,
/// an outline-as-chapters sheet, resume, bookmarks, highlights+notes, and
/// reading history.  The page number is stored as the ebookLocation in the
/// same field the EPUB reader uses for its CFI; highlights use the
/// 'pdf:page:<n>' prefix so they coexist safely with EPUB CFIs.
class PdfReaderView extends StatefulWidget {
  final String itemId;
  final String title;
  final Map<String, dynamic> ebookFile;

  const PdfReaderView({
    super.key,
    required this.itemId,
    required this.title,
    required this.ebookFile,
  });

  @override
  State<PdfReaderView> createState() => _PdfReaderViewState();
}

// Serialisable record of one highlight's draw data, keyed by annotation id.
class _PdfHighlightData {
  final String id;
  final int pageNumber;
  final List<PdfPageTextRange> ranges;
  final HighlightColor color;

  _PdfHighlightData({
    required this.id,
    required this.pageNumber,
    required this.ranges,
    required this.color,
  });
}

class _PdfReaderViewState extends State<PdfReaderView>
    with WidgetsBindingObserver {
  final _controller = PdfViewerController();
  ApiService? _api;
  LibraryProvider? _lib;
  File? _file;
  String? _error;
  bool _loading = true;

  int _initialPage = 1;
  int _pageCount = 0;
  List<PdfOutlineNode> _outline = [];

  // ValueNotifiers let the HUD widgets rebuild independently of PdfViewer.
  final _pageNotifier = ValueNotifier<int>(1);
  final _showControlsNotifier = ValueNotifier<bool>(true);

  // PDF text search — created lazily when the search icon is first tapped.
  PdfTextSearcher? _searcher;
  // Whether the search bar is currently visible.
  final _searchBarVisibleNotifier = ValueNotifier<bool>(false);

  // Bookmarks — the set of page numbers that have a bookmark.
  final _annotationService = EbookAnnotationService();
  List<EbookAnnotation> _annotations = [];
  // Page -> highlight paint data, rebuilt whenever annotations change.
  final Map<int, List<_PdfHighlightData>> _highlightsByPage = {};
  // A single selection that is live right now (between long-press and action).
  List<PdfPageTextRange>? _pendingSelection;
  // Track whether a text selection is active, to show/hide the action bar.
  final _selectionActiveNotifier = ValueNotifier<bool>(false);
  // The in-progress selection (for the action bar to read selected text).
  PdfTextSelection? _currentTextSelection;

  // Debounced progress saving — fires at most once per 10 s, always on
  // dispose/background.
  Timer? _progressTimer;
  int? _pendingPage;
  int _lastSyncedPage = -1;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _setFullscreen(true);
    _api = context.read<AuthProvider>().apiService;
    _lib = context.read<LibraryProvider>();
    _lib?.setReaderQuiet(true);
    _loadInitialPage();
    _open();
    _volumeNav.attach();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) _flushProgress();
  }

  late final EreaderVolumeNav _volumeNav = EreaderVolumeNav(
    onPrev: () {
      final p = _pageNotifier.value;
      if (p > 1) _controller.goToPage(pageNumber: p - 1);
    },
    onNext: () {
      final p = _pageNotifier.value;
      if (_pageCount <= 0 || p < _pageCount) {
        _controller.goToPage(pageNumber: p + 1);
      }
    },
  );

  @override
  void dispose() {
    _lib?.setReaderQuiet(false);
    WidgetsBinding.instance.removeObserver(this);
    _volumeNav.detach();
    _setFullscreen(false);
    _progressTimer?.cancel();
    _flushProgress();
    // Record where the user was when they left the reader.
    final page = _pageNotifier.value;
    final frac = _pageCount > 0 ? (page / _pageCount).clamp(0.0, 1.0) : null;
    unawaited(EbookHistory.instance.record(
      widget.itemId,
      cfi: _pageCfi(page),
      reason: EbookSpotReason.closed,
      progress: frac,
      chapter: _outlineTitleForPage(page),
    ));
    _searcher?.dispose();
    _searchBarVisibleNotifier.dispose();
    _pageNotifier.dispose();
    _showControlsNotifier.dispose();
    _selectionActiveNotifier.dispose();
    super.dispose();
  }

  void _setFullscreen(bool fullscreen) {
    if (fullscreen) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
      SystemChrome.setEnabledSystemUIMode(
        SystemUiMode.manual,
        overlays: SystemUiOverlay.values,
      );
    }
  }

  void _loadInitialPage() {
    final lib = context.read<LibraryProvider>();
    final loc =
        lib.getProgressData(widget.itemId)?['ebookLocation'] as String?;
    final p = int.tryParse(loc?.trim() ?? '');
    if (p != null && p >= 1) {
      _initialPage = p;
      _pageNotifier.value = p;
    }
  }

  Future<void> _open() async {
    try {
      final api = _api;
      if (api == null) {
        setState(() {
          _error = 'Not connected to server';
          _loading = false;
        });
        return;
      }
      final f = await fetchEbookToCache(
          api, widget.itemId, widget.ebookFile, widget.title);
      if (mounted) setState(() { _file = f; _loading = false; });
    } catch (e) {
      if (mounted) setState(() { _error = '$e'; _loading = false; });
    }
  }

  // ── Annotations ────────────────────────────────────────────────────────────

  Future<void> _loadAnnotations() async {
    final list = await _annotationService.getAnnotations(widget.itemId);
    if (!mounted) return;
    setState(() {
      _annotations = list;
      _rebuildHighlightMap();
    });
  }

  void _rebuildHighlightMap() {
    _highlightsByPage.clear();
    // Ranges are already stored in the annotation; they were captured at
    // selection time.  We re-parse them from the stored page+range JSON
    // in _PdfHighlightData when we can, but for simplicity we keep the
    // ranges in memory only.  On cold open the paint map starts empty and
    // fills as new highlights are added this session.
    // (Existing highlights from previous sessions are shown via stored rects
    // painted directly — see _paintHighlights.)
  }

  // The CFI-equivalent key for page n in a PDF.
  static String _pageCfi(int page) => 'pdf:page:$page';

  bool _hasBookmarkOnPage(int page) {
    final cfi = _pageCfi(page);
    return _annotations.any(
        (a) => a.type == AnnotationType.bookmark && a.cfi == cfi);
  }

  Future<void> _toggleBookmark() async {
    final page = _pageNotifier.value;
    final cfi = _pageCfi(page);
    final existing = _annotations.firstWhere(
      (a) => a.type == AnnotationType.bookmark && a.cfi == cfi,
      orElse: () => EbookAnnotation(
          id: '', type: AnnotationType.bookmark, cfi: ''),
    );
    if (existing.id.isNotEmpty) {
      await _annotationService.delete(
          itemId: widget.itemId, annotationId: existing.id);
    } else {
      await _annotationService.addBookmark(
          itemId: widget.itemId,
          cfi: cfi,
          chapter: _outlineTitleForPage(page));
    }
    await _loadAnnotations();
  }

  String? _outlineTitleForPage(int page) {
    // Walk the flat outline to find the last entry whose dest page <= page.
    String? title;
    void walk(List<PdfOutlineNode> nodes) {
      for (final n in nodes) {
        final pn = n.dest?.pageNumber;
        if (pn != null && pn <= page) {
          title = n.title.trim().isEmpty ? null : n.title.trim();
        }
        walk(n.children);
      }
    }
    walk(_outline);
    return title;
  }

  // ── Text-selection-based highlights ────────────────────────────────────────

  static final _noSpaceBeforeRegex = RegExp(
    r'^[\u0900-\u0903\u093A-\u093E\u0940-\u094F\u0951-\u0957\u0962-\u0963\u1B45\u1C6D\u1C76-\u1C79\u1C82-\u1C88\u1C90\u1CF1,.\?!;:\)\]\-\u0964\u0965]$',
  );
  static final _noSpaceAfterRegex = RegExp(
    r'^[\u093F\u094D\u1B43\u1B4D-\u1B6F\u1CF0\u1CF2\u1CF4\u1CF6\(\[\-]$',
  );
  static final _combiningMarkRegex = RegExp(
    r'^[\u0900-\u0903\u093A-\u094F\u0951-\u0957\u0962-\u0963\u1B45\u1C6D\u1C76-\u1C79\u1C82-\u1C88\u1C90\u1CF0-\u1CF6]$',
  );

  static final _wordCharRegex = RegExp(
    r'^[\u0900-\u097F\u1B40-\u1CFFa-zA-Z0-9]$',
  );

  bool _hasVisualWordGap(
      PdfRect prevRect, PdfRect rect, String prevCh, String ch) {
    if (_noSpaceBeforeRegex.hasMatch(ch) ||
        _noSpaceAfterRegex.hasMatch(prevCh)) {
      return false;
    }
    final lh = (rect.top - rect.bottom).abs().clamp(4.0, 100.0);
    final sameLine =
        (rect.top > prevRect.bottom) && (prevRect.top > rect.bottom);
    if (sameLine) {
      return (rect.left - prevRect.right) > lh * 0.19;
    }
    return rect.top <= prevRect.bottom - lh * 0.25;
  }

  /// Snaps the start of the first range backward and the end of the last range
  /// forward to full word boundaries so edge selections never start on a matra
  /// or cut a word in half.
  List<PdfPageTextRange> _snapRangesToWordBoundaries(
      List<PdfPageTextRange> sel) {
    if (sel.isEmpty) return sel;
    final out = List<PdfPageTextRange>.from(sel);

    final first = out.first;
    final firstFull = first.pageText.fullText;
    final firstRects = first.pageText.charRects;
    var s = first.start.clamp(0, firstFull.length);
    final firstEnd = first.end.clamp(s, firstFull.length);
    if (s < firstEnd && _wordCharRegex.hasMatch(firstFull[s])) {
      while (s > 0 && _wordCharRegex.hasMatch(firstFull[s - 1])) {
        if (firstRects.length >= firstFull.length &&
            _hasVisualWordGap(firstRects[s - 1], firstRects[s],
                firstFull[s - 1], firstFull[s])) {
          break;
        }
        s--;
      }
    }
    if (s != first.start) {
      out[0] = PdfPageTextRange(
          pageText: first.pageText, start: s, end: first.end);
    }

    final lastIdx = out.length - 1;
    final last = out[lastIdx];
    final lastFull = last.pageText.fullText;
    final lastRects = last.pageText.charRects;
    var e = last.end.clamp(0, lastFull.length);
    final lastStart = last.start.clamp(0, e);
    if (e > lastStart && _wordCharRegex.hasMatch(lastFull[e - 1])) {
      while (e < lastFull.length && _wordCharRegex.hasMatch(lastFull[e])) {
        if (lastRects.length >= lastFull.length &&
            _hasVisualWordGap(lastRects[e - 1], lastRects[e],
                lastFull[e - 1], lastFull[e])) {
          break;
        }
        e++;
      }
    }
    if (e != last.end) {
      out[lastIdx] = PdfPageTextRange(
          pageText: last.pageText, start: last.start, end: e);
    }
    return out;
  }

  /// Extracts text from a [PdfPageTextRange] while inserting spaces where
  /// tightly-kerned PDFs (e.g. Hindi books) omit a `' '` character despite a
  /// visible horizontal gap between consecutive character rects.
  String _extractRangeTextWithWordGaps(PdfPageTextRange range) {
    final full = range.pageText.fullText;
    final rects = range.pageText.charRects;
    final start = range.start.clamp(0, full.length);
    final end = range.end.clamp(start, full.length);
    if (start >= end) return '';
    if (rects.length < end) return full.substring(start, end);

    final buf = StringBuffer();
    PdfRect? prevRect;
    String? prevCh;
    for (var i = start; i < end; i++) {
      final ch = full[i];
      final rect = rects[i];
      if (prevRect != null &&
          prevCh != null &&
          ch.trim().isNotEmpty &&
          prevCh.trim().isNotEmpty &&
          _hasVisualWordGap(prevRect, rect, prevCh, ch)) {
        buf.write(' ');
      }
      buf.write(ch);
      // Never shrink the right edge when a narrow combining mark (`ै`, `ु`, `ँ`)
      // sits above/below the base consonant, while still advancing it for
      // spacing matras to the right (`ा`, `ी`, `ो`).
      if (prevRect != null && _combiningMarkRegex.hasMatch(ch)) {
        final maxRight =
            rect.right > prevRect.right ? rect.right : prevRect.right;
        prevRect = PdfRect(
            prevRect.left, prevRect.top, maxRight, prevRect.bottom);
      } else {
        prevRect = rect;
      }
      prevCh = ch;
    }
    return buf.toString();
  }

  Future<void> _addHighlightFromSelection(HighlightColor color) async {
    final rawSel = _pendingSelection;
    if (rawSel == null || rawSel.isEmpty) return;
    final sel = _snapRangesToWordBoundaries(rawSel);

    final rawSelected = sel
        .map(_extractRangeTextWithWordGaps)
        .join(' ')
        .replaceAll(RegExp(r' {2,}'), ' ')
        .trim();
    final selectedText = normalizeHighlightText(rawSelected);
    final firstRange = sel.first;
    final page = firstRange.pageNumber;
    final cfi = _pageCfi(page);

    // Collect bounding rects now while we still hold the PdfPageTextRange
    // objects. These are stored on the annotation so highlights survive
    // across app restarts without re-scanning PDF text.
    final rects = <List<double>>[];
    for (final range in sel) {
      if (range.pageNumber != page) continue;
      for (final frag in range.enumerateFragmentBoundingRects()) {
        final b = frag.bounds;
        rects.add([b.left, b.top, b.right, b.bottom]);
      }
    }

    final annotation = await _annotationService.addHighlight(
      itemId: widget.itemId,
      cfi: cfi,
      selectedText: selectedText,
      color: color,
      chapter: _outlineTitleForPage(page),
      rects: rects.isEmpty ? null : rects,
    );

    // Record the ranges so the paint callback can draw them this session.
    _highlightRangesBySid[annotation.id] = sel;
    _highlightColorBySid[annotation.id] = color;
    _highlightPageBySid[annotation.id] = page;

    // Record a history spot before the selection is committed.
    final frac = _pageCount > 0 ? (page / _pageCount) : null;
    await EbookHistory.instance.record(
      widget.itemId,
      cfi: cfi,
      reason: EbookSpotReason.beforeJump,
      progress: frac,
      chapter: _outlineTitleForPage(page),
    );

    _pendingSelection = null;
    _selectionActiveNotifier.value = false;
    // Clear the viewer's selection.
    _controller.textSelectionDelegate.clearTextSelection();
    await _loadAnnotations();
  }

  // Per-annotation id: the PdfPageTextRanges captured at selection time.
  final Map<String, List<PdfPageTextRange>> _highlightRangesBySid = {};
  final Map<String, HighlightColor> _highlightColorBySid = {};
  final Map<String, int> _highlightPageBySid = {};
  // Document-coordinate highlight rects updated during paint for tap hit-testing.
  final Map<String, List<Rect>> _paintedDocRectsById = {};

  Future<void> _deleteHighlight(EbookAnnotation a) async {
    _highlightRangesBySid.remove(a.id);
    _highlightColorBySid.remove(a.id);
    _highlightPageBySid.remove(a.id);
    _paintedDocRectsById.remove(a.id);
    await _annotationService.delete(
        itemId: widget.itemId, annotationId: a.id);
    await _loadAnnotations();
  }

  Future<void> _changeHighlightColor(
      EbookAnnotation a, HighlightColor color) async {
    if (a.color == color) return;
    await _annotationService.updateColor(
      itemId: widget.itemId,
      annotationId: a.id,
      color: color,
    );
    a.color = color;
    if (_highlightColorBySid.containsKey(a.id)) {
      _highlightColorBySid[a.id] = color;
    }
    if (mounted) setState(() {});
  }

  Future<void> _shareHighlight(EbookAnnotation a) async {
    final text = normalizeHighlightText(a.selectedText ?? '');
    if (text.isEmpty) return;
    await showQuoteShareSheet(
      context,
      itemId: widget.itemId,
      quote: text,
      bookTitle: widget.title,
      chapter: a.chapter,
    );
  }

  EbookAnnotation? _findHighlightAtDocumentPos(Offset docPos) {
    for (final entry in _paintedDocRectsById.entries) {
      for (final r in entry.value) {
        if (r.inflate(4).contains(docPos)) {
          for (final a in _annotations) {
            if (a.id == entry.key && a.type == AnnotationType.highlight) {
              return a;
            }
          }
        }
      }
    }
    return null;
  }

  Future<void> _showHighlightMenu(EbookAnnotation annotation) async {
    final l = AppLocalizations.of(context)!;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        final tt = Theme.of(ctx).textTheme;
        return SafeArea(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 14),
              child: Builder(builder: (context) {
                final quote =
                    normalizeHighlightText(annotation.selectedText ?? '');
                return Text('"$quote"',
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: devanagariTextStyle(
                        tt.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
                        quote));
              }),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Wrap(
                alignment: WrapAlignment.center,
                spacing: 12,
                runSpacing: 12,
                children: [
                  for (final c in HighlightColor.values)
                    GestureDetector(
                      onTap: () {
                        Navigator.pop(ctx);
                        _changeHighlightColor(annotation, c);
                      },
                      child: Container(
                        width: 34,
                        height: 34,
                        decoration: BoxDecoration(
                          color: Color(int.parse('FF${c.hex.substring(1)}',
                              radix: 16)),
                          shape: BoxShape.circle,
                          border: annotation.color == c
                              ? Border.all(color: cs.onSurface, width: 2.5)
                              : null,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            ListTile(
              leading:
                  Icon(Icons.edit_note_rounded, color: cs.onSurfaceVariant),
              title: Text(
                  annotation.note?.isNotEmpty == true ? l.editNote : l.newNote),
              onTap: () {
                Navigator.pop(ctx);
                _addNote(annotation);
              },
            ),
            ListTile(
              leading:
                  Icon(Icons.ios_share_rounded, color: cs.onSurfaceVariant),
              title: Text(l.quoteShareAction),
              onTap: () {
                Navigator.pop(ctx);
                _shareHighlight(annotation);
              },
            ),
            ListTile(
              leading: Icon(Icons.delete_outline_rounded, color: cs.error),
              title: Text(l.remove, style: TextStyle(color: cs.error)),
              onTap: () {
                Navigator.pop(ctx);
                _deleteHighlight(annotation);
              },
            ),
            const SizedBox(height: 8),
          ]),
        );
      },
    );
  }

  Future<void> _deleteBookmark(EbookAnnotation a) async {
    await _annotationService.delete(
        itemId: widget.itemId, annotationId: a.id);
    await _loadAnnotations();
  }

  Future<void> _addNote(EbookAnnotation a) async {
    final controller = TextEditingController(text: a.note ?? '');
    final saved = await showDialog<String>(
      context: context,
      builder: (ctx) {
        final l = AppLocalizations.of(ctx)!;
        return AlertDialog(
          title: Text(l.readerNoteTitle),
          content: TextField(
            controller: controller,
            autofocus: true,
            maxLines: 4,
            decoration: InputDecoration(hintText: l.readerNoteHint),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(l.cancel)),
            TextButton(
                onPressed: () =>
                    Navigator.pop(ctx, controller.text),
                child: Text(l.save)),
          ],
        );
      },
    );
    if (saved != null) {
      await _annotationService.updateNote(
          itemId: widget.itemId,
          annotationId: a.id,
          note: saved.trim().isEmpty ? null : saved.trim());
      await _loadAnnotations();
    }
  }

  // ── Painting ────────────────────────────────────────────────────────────────

  /// Merges overlapping or adjacent fragment rects on the same text line so
  /// semi-transparent highlight paint never compounds into darker bands.
  List<Rect> _mergeLineRects(List<Rect> rects) {
    if (rects.length <= 1) return rects;
    final sorted = List<Rect>.from(rects)
      ..sort((a, b) {
        final dy = a.top.compareTo(b.top);
        return dy != 0 ? dy : a.left.compareTo(b.left);
      });
    final merged = <Rect>[];
    for (final r in sorted) {
      var joined = false;
      for (var i = 0; i < merged.length; i++) {
        final m = merged[i];
        final overlapY =
            (r.bottom < m.bottom ? r.bottom : m.bottom) -
            (r.top > m.top ? r.top : m.top);
        final minH = (r.height < m.height ? r.height : m.height);
        final sameLine = minH > 0 && overlapY > minH * 0.45;
        final touchesX = r.left <= m.right + 2.0 && r.right >= m.left - 2.0;
        if (sameLine && touchesX) {
          merged[i] = m.expandToInclude(r);
          joined = true;
          break;
        }
      }
      if (!joined) merged.add(r);
    }
    return merged;
  }

  void _paintMergedHighlight(
      ui.Canvas canvas, String id, List<Rect> rawRects, HighlightColor color) {
    if (rawRects.isEmpty) return;
    final merged = _mergeLineRects(rawRects);
    _paintedDocRectsById[id] = merged;
    final paint = Paint()
      ..color = Color(int.parse('FF${color.hex.substring(1)}', radix: 16))
          .withValues(alpha: 0.35)
      ..blendMode = BlendMode.multiply;
    final path = Path()..fillType = PathFillType.nonZero;
    for (final rect in merged) {
      path.addRect(rect);
    }
    canvas.drawPath(path, paint);
  }

  void _paintHighlights(ui.Canvas canvas, Rect pageRect, PdfPage page) {
    // ── In-memory ranges (current session) ─────────────────────────────────
    for (final entry in _highlightRangesBySid.entries) {
      final id = entry.key;
      final ranges = entry.value;
      if (_highlightPageBySid[id] != page.pageNumber) continue;
      final color = _highlightColorBySid[id] ?? HighlightColor.yellow;
      final rawRects = <Rect>[];
      for (final range in ranges) {
        if (range.pageNumber != page.pageNumber) continue;
        for (final frag in range.enumerateFragmentBoundingRects()) {
          rawRects.add(
              frag.bounds.toRectInDocument(page: page, pageRect: pageRect));
        }
      }
      _paintMergedHighlight(canvas, id, rawRects, color);
    }

    // ── Persisted rects (cold open — no text search needed) ────────────────
    for (final h in _annotations) {
      if (h.type != AnnotationType.highlight) continue;
      if (h.cfi != _pageCfi(page.pageNumber)) continue;
      // Skip if already painted above from in-memory ranges this session.
      if (_highlightRangesBySid.containsKey(h.id)) continue;
      final stored = h.rects;
      if (stored == null || stored.isEmpty) continue;
      final color = h.color ?? HighlightColor.yellow;
      final rawRects = <Rect>[];
      for (final r in stored) {
        if (r.length < 4) continue;
        rawRects.add(PdfRect(r[0], r[1], r[2], r[3])
            .toRectInDocument(page: page, pageRect: pageRect));
      }
      _paintMergedHighlight(canvas, h.id, rawRects, color);
    }
  }

  // ── Progress ────────────────────────────────────────────────────────────────

  void _onPageChanged(int? page) {
    if (page == null || !mounted) return;
    _pageNotifier.value = page;
    _pendingPage = page;
    _progressTimer?.cancel();
    _progressTimer =
        Timer(const Duration(seconds: 10), _flushProgress);
  }

  void _flushProgress() {
    final page = _pendingPage;
    final api = _api;
    if (page == null ||
        api == null ||
        _pageCount <= 0 ||
        page == _lastSyncedPage) return;
    final frac = (page / _pageCount).clamp(0.0, 1.0);
    ProgressSyncService().pushEbookProgress(api, widget.itemId,
        location: '$page', progress: frac);
    _lib?.applyLocalEbookProgress(widget.itemId,
        location: '$page', progress: frac);
    _lastSyncedPage = page;
    _pendingPage = null;
  }

  void _toggleControls() =>
      _showControlsNotifier.value = !_showControlsNotifier.value;

  // ── Outline sheet ───────────────────────────────────────────────────────────

  void _showOutline() {
    final cs = Theme.of(context).colorScheme;
    Widget header(BuildContext ctx, {required bool showClose}) => Padding(
          padding: showClose
              ? const EdgeInsets.fromLTRB(16, 8, 8, 8)
              : const EdgeInsets.all(16),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  AppLocalizations.of(ctx)!.readerChapters,
                  style: Theme.of(ctx).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: cs.onSurface,
                      ),
                ),
              ),
              if (showClose)
                IconButton(
                  tooltip: MaterialLocalizations.of(ctx).closeButtonTooltip,
                  onPressed: () => Navigator.pop(ctx),
                  icon: const Icon(Icons.close_rounded),
                ),
            ],
          ),
        );

    showAdaptiveActionMenu<void>(
      context: context,
      backgroundColor: cs.surface,
      desktopWidth: 520,
      desktopScrollWrap: false,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        if (!ModalSurface.isDesktopOf(ctx)) {
          return SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                header(ctx, showClose: false),
                Flexible(
                  child: ListView(
                    shrinkWrap: true,
                    children: _outlineTiles(_outline, ctx, 0),
                  ),
                ),
              ],
            ),
          );
        }
        return AdaptiveDraggableScrollableSheet(
          expand: false,
          builder: (_, scrollController) => SafeArea(
            child: Column(
              children: [
                header(ctx, showClose: true),
                Expanded(
                  child: ListView(
                    controller: scrollController,
                    children: _outlineTiles(_outline, ctx, 0),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  List<Widget> _outlineTiles(
      List<PdfOutlineNode> nodes, BuildContext ctx, int depth) {
    final cs = Theme.of(ctx).colorScheme;
    final out = <Widget>[];
    for (final n in nodes) {
      final title = n.title.trim();
      if (title.isNotEmpty) {
        out.add(ListTile(
          dense: true,
          contentPadding:
              EdgeInsets.only(left: 16.0 + depth * 16, right: 16),
          title: Text(title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: cs.onSurface)),
          onTap: () {
            Navigator.pop(ctx);
            if (n.dest != null) {
              final page = _pageNotifier.value;
              final frac =
                  _pageCount > 0 ? (page / _pageCount).clamp(0.0, 1.0) : null;
              unawaited(EbookHistory.instance.record(
                widget.itemId,
                cfi: _pageCfi(page),
                reason: EbookSpotReason.beforeJump,
                progress: frac,
                chapter: _outlineTitleForPage(page),
              ));
              _controller.goToDest(n.dest);
            }
          },
        ));
      }
      if (n.children.isNotEmpty) {
        out.addAll(_outlineTiles(n.children, ctx, depth + 1));
      }
    }
    return out;
  }

  // ── Annotations + History sheet ─────────────────────────────────────────────

  void _showAnnotationsSheet() {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final highlights = _annotations
        .where((a) => a.type == AnnotationType.highlight)
        .toList();
    final bookmarks = _annotations
        .where((a) => a.type == AnnotationType.bookmark)
        .toList();
    final l = AppLocalizations.of(context)!;

    showAdaptiveActionMenu(
      context: context,
      backgroundColor: cs.surface,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      desktopScrollWrap: false,
      builder: (ctx) => AdaptiveDraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.6,
        maxChildSize: 0.9,
        minChildSize: 0.3,
        builder: (ctx, scrollController) => DefaultTabController(
          length: 3,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                child: Row(
                  children: [
                    Text(l.readerAnnotations,
                        style: tt.titleMedium
                            ?.copyWith(fontWeight: FontWeight.w600)),
                    const Spacer(),
                    Text('${_annotations.length}',
                        style: tt.bodySmall
                            ?.copyWith(color: cs.onSurfaceVariant)),
                    if (ModalSurface.isDesktopOf(ctx)) ...[
                      const SizedBox(width: 4),
                      IconButton(
                        tooltip:
                            MaterialLocalizations.of(ctx).closeButtonTooltip,
                        onPressed: () => Navigator.pop(ctx),
                        icon: const Icon(Icons.close_rounded),
                      ),
                    ],
                  ],
                ),
              ),
              TabBar(
                tabs: [
                  Tab(text: l.readerHighlights(highlights.length)),
                  Tab(text: l.readerBookmarks(bookmarks.length)),
                  Tab(text: l.readerHistory),
                ],
                labelColor: cs.primary,
                unselectedLabelColor: cs.onSurfaceVariant,
                indicatorColor: cs.primary,
              ),
              Expanded(
                child: TabBarView(
                  children: [
                    // ── Highlights tab ──────────────────────────────────
                    highlights.isEmpty
                        ? Center(
                            child: Text(l.readerNoHighlights,
                                style: TextStyle(
                                    color: cs.onSurfaceVariant)))
                        : ListView.builder(
                            controller: scrollController,
                            padding:
                                const EdgeInsets.symmetric(vertical: 8),
                            itemCount: highlights.length,
                            itemBuilder: (ctx, i) {
                              final h = highlights[i];
                              final colorHex =
                                  h.color?.hex ?? HighlightColor.yellow.hex;
                              final colorValue = Color(int.parse(
                                  'FF${colorHex.substring(1)}',
                                  radix: 16));
                              final pageNum = int.tryParse(
                                      h.cfi.replaceAll(
                                          'pdf:page:', '')) ??
                                  0;
                              return Dismissible(
                                key: ValueKey(h.id),
                                direction: DismissDirection.endToStart,
                                background: Container(
                                  alignment: Alignment.centerRight,
                                  padding:
                                      const EdgeInsets.only(right: 16),
                                  color: cs.error,
                                  child: Icon(Icons.delete_rounded,
                                      color: cs.onError),
                                ),
                                onDismissed: (_) =>
                                    _deleteHighlight(h),
                                child: ListTile(
                                  leading: Container(
                                    width: 4,
                                    height: 40,
                                    decoration: BoxDecoration(
                                      color: colorValue,
                                      borderRadius:
                                          BorderRadius.circular(2),
                                    ),
                                  ),
                                  title: Builder(builder: (context) {
                                    final hlText = normalizeHighlightText(
                                        h.selectedText ?? '');
                                    return Text(
                                      hlText,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: devanagariTextStyle(
                                          tt.bodyMedium, hlText),
                                    );
                                  }),
                                  subtitle: h.note != null &&
                                          h.note!.isNotEmpty
                                      ? Text(h.note!,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: tt.bodySmall?.copyWith(
                                              color:
                                                  cs.onSurfaceVariant))
                                      : pageNum > 0
                                          ? Text('Page $pageNum',
                                              style: tt.bodySmall?.copyWith(
                                                  color:
                                                      cs.onSurfaceVariant))
                                          : null,
                                  trailing: AppPlatform.isTv
                                      ? null
                                      : IconButton(
                                          icon: const Icon(
                                              Icons.ios_share_rounded,
                                              size: 18),
                                          tooltip: l.quoteShareTitle,
                                          color: cs.onSurfaceVariant,
                                          onPressed: () {
                                            Navigator.pop(ctx);
                                            _shareHighlight(h);
                                          },
                                        ),
                                  dense: true,
                                  onTap: () {
                                    Navigator.pop(ctx);
                                    if (pageNum > 0) {
                                      final cur = _pageNotifier.value;
                                      final frac = _pageCount > 0
                                          ? (cur / _pageCount).clamp(0.0, 1.0)
                                          : null;
                                      unawaited(EbookHistory.instance.record(
                                        widget.itemId,
                                        cfi: _pageCfi(cur),
                                        reason: EbookSpotReason.beforeJump,
                                        progress: frac,
                                        chapter: _outlineTitleForPage(cur),
                                      ));
                                      _controller.goToPage(
                                          pageNumber: pageNum);
                                    }
                                  },
                                  onLongPress: () => _addNote(h),
                                ),
                              );
                            },
                          ),

                    // ── Bookmarks tab ───────────────────────────────────
                    bookmarks.isEmpty
                        ? Center(
                            child: Text(l.readerNoBookmarks,
                                style: TextStyle(
                                    color: cs.onSurfaceVariant)))
                        : ListView.builder(
                            controller: scrollController,
                            padding:
                                const EdgeInsets.symmetric(vertical: 8),
                            itemCount: bookmarks.length,
                            itemBuilder: (ctx, i) {
                              final bm = bookmarks[i];
                              final pageNum = int.tryParse(
                                      bm.cfi.replaceAll(
                                          'pdf:page:', '')) ??
                                  0;
                              final date =
                                  '${bm.createdAt.month}/${bm.createdAt.day}/${bm.createdAt.year}';
                              return Dismissible(
                                key: ValueKey(bm.id),
                                direction: DismissDirection.endToStart,
                                background: Container(
                                  alignment: Alignment.centerRight,
                                  padding:
                                      const EdgeInsets.only(right: 16),
                                  color: cs.error,
                                  child: Icon(Icons.delete_rounded,
                                      color: cs.onError),
                                ),
                                onDismissed: (_) => _deleteBookmark(bm),
                                child: ListTile(
                                  leading: Icon(Icons.bookmark_rounded,
                                      color: cs.primary),
                                  title: Text(
                                    bm.chapter ??
                                        (pageNum > 0
                                            ? 'Page $pageNum'
                                            : l.readerBookmarkDefault),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: tt.bodyMedium,
                                  ),
                                  subtitle: Text(date,
                                      style: tt.bodySmall?.copyWith(
                                          color: cs.onSurfaceVariant)),
                                  dense: true,
                                  onTap: () {
                                    Navigator.pop(ctx);
                                    if (pageNum > 0) {
                                      final cur = _pageNotifier.value;
                                      final frac = _pageCount > 0
                                          ? (cur / _pageCount).clamp(0.0, 1.0)
                                          : null;
                                      unawaited(EbookHistory.instance.record(
                                        widget.itemId,
                                        cfi: _pageCfi(cur),
                                        reason: EbookSpotReason.beforeJump,
                                        progress: frac,
                                        chapter: _outlineTitleForPage(cur),
                                      ));
                                      _controller.goToPage(
                                          pageNumber: pageNum);
                                    }
                                  },
                                  onLongPress: () => _addNote(bm),
                                ),
                              );
                            },
                          ),

                    // ── History tab ─────────────────────────────────────
                    _historyTab(ctx, scrollController),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _historyTab(
      BuildContext ctx, ScrollController scrollController) {
    final l = AppLocalizations.of(ctx)!;
    final cs = Theme.of(ctx).colorScheme;
    return FutureBuilder<List<EbookSpot>>(
      future: EbookHistory.instance.spots(widget.itemId),
      builder: (ctx, snap) {
        if (snap.connectionState != ConnectionState.done) {
          return const Center(child: AdaptiveSpinner(strokeWidth: 2));
        }
        final spots = snap.data ?? const <EbookSpot>[];
        if (spots.isEmpty) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(l.readerHistoryEmpty,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: cs.onSurfaceVariant)),
            ),
          );
        }
        return ListView.builder(
          controller: scrollController,
          padding: const EdgeInsets.symmetric(vertical: 8),
          itemCount: spots.length,
          itemBuilder: (ctx, i) {
            final s = spots[i];
            final pct = s.progress == null
                ? null
                : '${(s.progress! * 100).round()}%';
            // Extract page from 'pdf:page:<n>' CFI.
            final pageNum = s.cfi.startsWith('pdf:page:')
                ? int.tryParse(s.cfi.substring('pdf:page:'.length))
                : null;
            final why = switch (s.reason) {
              EbookSpotReason.closed => l.readerHistoryClosed,
              EbookSpotReason.beforeJump => l.readerHistoryBeforeJump,
              EbookSpotReason.beforeSync => l.readerHistoryBeforeSync,
            };
            return ListTile(
              dense: true,
              leading: Icon(
                switch (s.reason) {
                  EbookSpotReason.closed => Icons.menu_book_rounded,
                  EbookSpotReason.beforeJump => Icons.undo_rounded,
                  EbookSpotReason.beforeSync => Icons.headphones_rounded,
                },
                color: cs.onSurfaceVariant,
              ),
              title: Text(
                s.chapter ??
                    (pageNum != null ? 'Page $pageNum' : pct ?? ''),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                '$why · ${dateLabel(s.at, l)} ${timeOfDay(s.at, l)}',
                style:
                    TextStyle(color: cs.onSurfaceVariant),
              ),
              trailing: s.chapter != null && pct != null
                  ? Text(pct,
                      style:
                          TextStyle(color: cs.onSurfaceVariant))
                  : null,
              onTap: () {
                Navigator.pop(ctx);
                if (pageNum != null) {
                  final cur = _pageNotifier.value;
                  final frac =
                      _pageCount > 0 ? (cur / _pageCount).clamp(0.0, 1.0) : null;
                  unawaited(EbookHistory.instance.record(
                    widget.itemId,
                    cfi: _pageCfi(cur),
                    reason: EbookSpotReason.beforeJump,
                    progress: frac,
                    chapter: _outlineTitleForPage(cur),
                  ));
                  _controller.goToPage(pageNumber: pageNum);
                }
              },
            );
          },
        );
      },
    );
  }

  // ── Highlight/note action bar (shown after text selection) ──────────────────

  void _onTextSelectionChange(PdfTextSelection sel) {
    _currentTextSelection = sel;
    final has = sel.hasSelectedText;
    if (_selectionActiveNotifier.value != has) {
      _selectionActiveNotifier.value = has;
    }
    if (!has) {
      _pendingSelection = null;
    }
  }

  Future<void> _captureSelectionAndHighlight(HighlightColor color) async {
    final sel = _currentTextSelection;
    if (sel == null || !sel.hasSelectedText) return;
    final ranges = await sel.getSelectedTextRanges();
    if (ranges.isEmpty) return;
    _pendingSelection = ranges;
    await _addHighlightFromSelection(color);
  }

  // The last buildContextMenu params — kept so the outer Stack overlay can
  // dismiss the selection and copy when the user taps those buttons.
  PdfViewerContextMenuBuilderParams? _contextMenuParams;

  /// Suppress the default context-menu widget; the pill overlay in the Stack
  /// handles all actions so nothing else covers the page.
  Widget _buildTextSelectionActionBar(
      BuildContext context, PdfViewerContextMenuBuilderParams params) {
    _contextMenuParams = params;
    return const SizedBox.shrink();
  }

  // ── PDF Text Search ─────────────────────────────────────────────────────────

  PdfTextSearcher _getOrCreateSearcher() {
    _searcher ??= PdfTextSearcher(_controller);
    return _searcher!;
  }

  void _openSearch() {
    _getOrCreateSearcher(); // ensure created before bar is shown
    _searchBarVisibleNotifier.value = true;
    _showControlsNotifier.value = true;
  }

  void _closeSearch() {
    _searcher?.resetTextSearch();
    _searchBarVisibleNotifier.value = false;
  }

  // ── Build ───────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final l = AppLocalizations.of(context)!;

    Widget body;
    if (_loading) {
      body = const Center(child: AdaptiveSpinner());
    } else if (_error != null || _file == null) {
      body = Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(_error ?? l.noEbookFileFound,
              textAlign: TextAlign.center,
              style: TextStyle(color: cs.onSurfaceVariant)),
        ),
      );
    } else {
      body = Stack(
        children: [
          Positioned.fill(
            child: PdfViewer.file(
              _file!.path,
              controller: _controller,
              initialPageNumber: _initialPage,
              params: PdfViewerParams(
                backgroundColor: cs.surface,
                pageDropShadow: null,

                // ── Scroll performance ──────────────────────────────────
                // The Physics delegate uses exponential-decay animations,
                // giving fast, flick-able touch scrolling.  Lower panFriction
                // means more inertia (longer glide); higher means snappier
                // stop.  8.0 is lighter than the default 12.0 — feels fast
                // without being uncontrollable.
                interactionDelegateProvider:
                    const PdfViewerScrollInteractionDelegateProviderPhysics(
                  panFriction: 8.0,
                  zoomFriction: 10.0,
                ),

                // Keep rendering cache within reason so fast scrolling does
                // not exhaust memory and cause frame drops.
                limitRenderingCache: true,
                maxImageBytesCachedOnMemory: 150 * 1024 * 1024,

                // One extra viewport on each side — renders ahead without
                // over-committing memory.
                verticalCacheExtent: 1.5,
                horizontalCacheExtent: 1.0,

                // ── Text selection / highlights ─────────────────────────
                textSelectionParams: PdfTextSelectionParams(
                  enableSelectionHandles: true,
                  showContextMenuAutomatically: true,
                  onTextSelectionChange: _onTextSelectionChange,
                ),
                buildContextMenu: _buildTextSelectionActionBar,

                // ── Highlight paint ─────────────────────────────────────
                pagePaintCallbacks: [
                  _paintHighlights,
                  (canvas, pageRect, page) {
                    _searcher?.pageTextMatchPaintCallback(
                        canvas, pageRect, page);
                  },
                ],

                // No link overlays needed.
                linkHandlerParams: null,

                onViewerReady: (document, controller) async {
                  _pageCount = controller.pageCount;
                  try {
                    final o = await document.loadOutline();
                    if (mounted) setState(() => _outline = o);
                  } catch (_) {}
                  // Load saved annotations after the document is ready.
                  await _loadAnnotations();
                  // Record a "closed" history spot so going back here is
                  // visible in the history sheet.
                  final page = _pageNotifier.value;
                  final frac = _pageCount > 0
                      ? (page / _pageCount).clamp(0.0, 1.0)
                      : null;
                  await EbookHistory.instance.record(
                    widget.itemId,
                    cfi: _pageCfi(page),
                    reason: EbookSpotReason.closed,
                    progress: frac,
                    chapter: _outlineTitleForPage(page),
                  );
                  if (mounted) setState(() {});
                },

                onPageChanged: _onPageChanged,

                onGeneralTap: (ctx, controller, details) {
                  if (details.type == PdfViewerGeneralTapType.tap) {
                    final hit =
                        _findHighlightAtDocumentPos(details.documentPosition);
                    if (hit != null) {
                      _showHighlightMenu(hit);
                      return true;
                    }
                    _toggleControls();
                  }
                  return false;
                },
              ),
            ),
          ),

          // ── Top bar ──────────────────────────────────────────────────
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: ValueListenableBuilder<bool>(
              valueListenable: _showControlsNotifier,
              builder: (_, show, __) => AnimatedOpacity(
                opacity: show ? 1 : 0,
                duration: const Duration(milliseconds: 200),
                child: IgnorePointer(
                  ignoring: !show,
                  child: ValueListenableBuilder<bool>(
                    valueListenable: _searchBarVisibleNotifier,
                    builder: (ctx, searchVisible, __) {
                      return Container(
                        decoration: BoxDecoration(
                          gradient: searchVisible
                              ? null
                              : LinearGradient(
                                  begin: Alignment.topCenter,
                                  end: Alignment.bottomCenter,
                                  colors: [
                                    cs.surface.withValues(alpha: 1.0),
                                    cs.surface.withValues(alpha: 1.0),
                                    cs.surface.withValues(alpha: 0.0),
                                  ],
                                  stops: const [0.0, 0.86, 1.0],
                                ),
                          color: searchVisible ? cs.surface : null,
                        ),
                        child: SafeArea(
                          bottom: false,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 4, vertical: 4),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                // ── Title row ─────────────────────────
                                Row(children: [
                                  SizedBox(
                                    width: 40,
                                    height: 36,
                                    child: IconButton(
                                      padding: EdgeInsets.zero,
                                      iconSize: 22,
                                      tooltip: MaterialLocalizations.of(context)
                                          .backButtonTooltip,
                                      icon: Icon(Icons.arrow_back_rounded,
                                          color: cs.onSurface),
                                      onPressed: () =>
                                          Navigator.pop(context),
                                    ),
                                  ),
                                  Expanded(
                                    child: Text(
                                      widget.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        color: cs.onSurface,
                                        fontWeight: FontWeight.w600,
                                        fontSize: 16,
                                      ),
                                    ),
                                  ),
                                  SizedBox(
                                    width: 40,
                                    height: 36,
                                    child: IconButton(
                                      padding: EdgeInsets.zero,
                                      iconSize: 22,
                                      tooltip: l.readerTooltipSearch,
                                      icon: Icon(
                                        searchVisible
                                            ? Icons.search_off_rounded
                                            : Icons.search_rounded,
                                        color: searchVisible
                                            ? cs.primary
                                            : cs.onSurface,
                                      ),
                                      onPressed: searchVisible
                                          ? _closeSearch
                                          : _openSearch,
                                    ),
                                  ),
                                ]),
                                // ── Progress row ──────────────────────
                                const SizedBox(height: 2),
                                Padding(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 12),
                                  child: ValueListenableBuilder<int>(
                                    valueListenable: _pageNotifier,
                                    builder: (_, page, __) {
                                      final pct = _pageCount > 0
                                          ? ((page / _pageCount) * 100)
                                              .round()
                                          : 0;
                                      final progress = _pageCount > 0
                                          ? (page / _pageCount)
                                              .clamp(0.0, 1.0)
                                          : 0.0;
                                      return Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          LinearProgressIndicator(
                                            value: progress,
                                            minHeight: 3,
                                            backgroundColor: cs
                                                .onSurface
                                                .withValues(alpha: 0.15),
                                            valueColor:
                                                AlwaysStoppedAnimation<
                                                    Color>(cs.primary),
                                            borderRadius:
                                                BorderRadius.circular(2),
                                          ),
                                          const SizedBox(height: 4),
                                          Row(children: [
                                            Text(
                                              '$page / ${_pageCount > 0 ? _pageCount : '-'}',
                                              style: TextStyle(
                                                  color: cs
                                                      .onSurfaceVariant,
                                                  fontSize: 11),
                                            ),
                                            const Spacer(),
                                            Text(
                                              '$pct%',
                                              style: TextStyle(
                                                  color: cs
                                                      .onSurfaceVariant,
                                                  fontSize: 11),
                                            ),
                                          ]),
                                        ],
                                      );
                                    },
                                  ),
                                ),
                                if (searchVisible) ...[
                                  const SizedBox(height: 4),
                                  _PdfSearchBar(
                                    searcher: _getOrCreateSearcher(),
                                    pageNotifier: _pageNotifier,
                                    pageCount: _pageCount,
                                    onClose: _closeSearch,
                                    fg: cs.onSurface,
                                    fgDim: cs.onSurfaceVariant,
                                    cs: cs,
                                    onBeforeNavigate: () {
                                      final page = _pageNotifier.value;
                                      final frac = _pageCount > 0
                                          ? (page / _pageCount).clamp(0.0, 1.0)
                                          : null;
                                      unawaited(EbookHistory.instance.record(
                                        widget.itemId,
                                        cfi: _pageCfi(page),
                                        reason: EbookSpotReason.beforeJump,
                                        progress: frac,
                                        chapter: _outlineTitleForPage(page),
                                      ));
                                    },
                                  ),
                                ],
                                const SizedBox(height: 4),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          ),

          // ── Bottom bar ───────────────────────────────────────────────
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: ValueListenableBuilder<bool>(
              valueListenable: _showControlsNotifier,
              builder: (_, show, __) => AnimatedOpacity(
                opacity: show ? 1 : 0,
                duration: const Duration(milliseconds: 200),
                child: IgnorePointer(
                  ignoring: !show,
                  child: Container(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.bottomCenter,
                        end: Alignment.topCenter,
                        colors: [
                          cs.surface.withValues(alpha: 1.0),
                          cs.surface.withValues(alpha: 1.0),
                          cs.surface.withValues(alpha: 0.0),
                        ],
                        stops: const [0.0, 0.86, 1.0],
                      ),
                    ),
                    child: SafeArea(
                      top: false,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(4, 6, 4, 2),
                        child: Row(
                          children: [
                            // Bookmark toggle.
                            Expanded(
                              child: ValueListenableBuilder<int>(
                                valueListenable: _pageNotifier,
                                builder: (_, page, __) {
                                  final has = _hasBookmarkOnPage(page);
                                  return IconButton(
                                    icon: Icon(
                                      has
                                          ? Icons.bookmark_rounded
                                          : Icons.bookmark_border_rounded,
                                      color:
                                          has ? cs.primary : cs.onSurface,
                                    ),
                                    tooltip: l.bookmark,
                                    onPressed: _toggleBookmark,
                                  );
                                },
                              ),
                            ),
                            // Annotations / highlights / bookmarks / history sheet.
                            Expanded(
                              child: IconButton(
                                icon: Icon(Icons.sticky_note_2_outlined,
                                    color: cs.onSurface),
                                tooltip: l.readerAnnotations,
                                onPressed: _showAnnotationsSheet,
                              ),
                            ),
                            // Chapters / TOC — only shown when outline exists.
                            if (_outline.isNotEmpty)
                              Expanded(
                                child: IconButton(
                                  icon: Icon(Icons.list_rounded,
                                      color: cs.onSurface),
                                  tooltip: l.readerChapters,
                                  onPressed: _showOutline,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),

          // ── Text-selection pill ──────────────────────────────────────
          // Shown over the page when the user has text selected. Modelled
          // after EbookReaderView: a compact Material pill anchored to the
          // bottom of the screen, never expanding to fill it.
          Positioned.fill(
            child: ValueListenableBuilder<bool>(
              valueListenable: _selectionActiveNotifier,
              builder: (_, active, __) {
                if (!active) return const SizedBox.shrink();
                return Align(
                  alignment: Alignment.bottomCenter,
                  child: Padding(
                    padding: EdgeInsets.only(
                      left: 12,
                      right: 12,
                      bottom: MediaQuery.of(context).padding.bottom + 16,
                    ),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 520),
                      child: Material(
                        elevation: 8,
                        borderRadius: BorderRadius.circular(28),
                        color: cs.surfaceContainer,
                        child: Padding(
                          padding:
                              const EdgeInsets.fromLTRB(10, 12, 10, 4),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              // Highlight colour swatches row.
                              SingleChildScrollView(
                                scrollDirection: Axis.horizontal,
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    for (final c in HighlightColor.values)
                                      _PdfHighlightColorButton(
                                        color: Color(int.parse(
                                            'FF${c.hex.substring(1)}',
                                            radix: 16)),
                                        onTap: () {
                                          _contextMenuParams
                                              ?.dismissContextMenu();
                                          _captureSelectionAndHighlight(c);
                                        },
                                      ),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 4),
                              // Action icons row.
                              Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceEvenly,
                                children: [
                                  // Add note (highlight yellow + open note dialog).
                                  IconButton(
                                    icon: Icon(Icons.note_add_outlined,
                                        color: cs.onSurfaceVariant),
                                    tooltip:
                                        AppLocalizations.of(context)!
                                            .readerNoteTitle,
                                    onPressed: () async {
                                      _contextMenuParams
                                          ?.dismissContextMenu();
                                      await _captureSelectionAndHighlight(
                                          HighlightColor.yellow);
                                      final newA = _annotations.firstWhere(
                                        (a) =>
                                            a.type ==
                                                AnnotationType.highlight &&
                                            a.selectedText != null,
                                        orElse: () => EbookAnnotation(
                                            id: '',
                                            type: AnnotationType.highlight,
                                            cfi: ''),
                                      );
                                      if (newA.id.isNotEmpty) {
                                        await _addNote(newA);
                                      }
                                    },
                                  ),
                                  // Copy.
                                  IconButton(
                                    icon: Icon(Icons.copy_rounded,
                                        color: cs.onSurfaceVariant),
                                    tooltip: AppLocalizations.of(context)!
                                        .readerTooltipCopy,
                                    onPressed: () {
                                      _contextMenuParams
                                          ?.textSelectionDelegate
                                          .copyTextSelection();
                                      _contextMenuParams
                                          ?.dismissContextMenu();
                                      _selectionActiveNotifier.value =
                                          false;
                                    },
                                  ),
                                  // Dismiss.
                                  IconButton(
                                    icon: Icon(Icons.close_rounded,
                                        color: cs.onSurfaceVariant),
                                    onPressed: () {
                                      _contextMenuParams
                                          ?.dismissContextMenu();
                                      _controller.textSelectionDelegate
                                          .clearTextSelection();
                                      _selectionActiveNotifier.value =
                                          false;
                                    },
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      );
    }

    return Scaffold(backgroundColor: cs.surface, body: body);
  }
}

/// Search bar shown in the top bar when the user taps the search icon.
/// It is a StatefulWidget so it can own the TextEditingController and
/// listen to the PdfTextSearcher independently of the outer state.
class _PdfSearchBar extends StatefulWidget {
  final PdfTextSearcher searcher;
  final ValueNotifier<int> pageNotifier;
  final int pageCount;
  final VoidCallback onClose;
  final Color fg;
  final Color fgDim;
  final ColorScheme cs;
  /// Called right before the searcher jumps to a match, so the caller can
  /// record a beforeJump history spot.
  final VoidCallback? onBeforeNavigate;

  const _PdfSearchBar({
    required this.searcher,
    required this.pageNotifier,
    required this.pageCount,
    required this.onClose,
    required this.fg,
    required this.fgDim,
    required this.cs,
    this.onBeforeNavigate,
  });

  @override
  State<_PdfSearchBar> createState() => _PdfSearchBarState();
}

class _PdfSearchBarState extends State<_PdfSearchBar> {
  final _textCtrl = TextEditingController();
  late final VoidCallback _searchListener;

  @override
  void initState() {
    super.initState();
    _searchListener = () {
      if (mounted) setState(() {});
    };
    widget.searcher.addListener(_searchListener);
  }

  @override
  void dispose() {
    widget.searcher.removeListener(_searchListener);
    _textCtrl.dispose();
    super.dispose();
  }

  void _onTextChanged(String text) {
    if (text.isEmpty) {
      widget.searcher.resetTextSearch();
    } else {
      widget.searcher.startTextSearch(
        text,
        caseInsensitive: true,
        goToFirstMatch: true,
        searchImmediately: false,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final searcher = widget.searcher;
    final cs = widget.cs;
    final matchCount = searcher.matches.length;
    final currentIdx = searcher.currentIndex;
    final hasMatches = matchCount > 0;

    final countLabel = searcher.isSearching
        ? '…'
        : hasMatches
            ? '${(currentIdx ?? 0) + 1} / $matchCount'
            : (_textCtrl.text.isEmpty ? '' : '0');

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      child: Row(children: [
        // Close button.
        SizedBox(
          width: 36,
          height: 36,
          child: IconButton(
            padding: EdgeInsets.zero,
            iconSize: 20,
            icon: Icon(Icons.arrow_back_rounded, color: widget.fg),
            onPressed: widget.onClose,
          ),
        ),
        const SizedBox(width: 4),
        // Search field.
        Expanded(
          child: Container(
            height: 36,
            decoration: BoxDecoration(
              color: cs.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(8),
            ),
            child: TextField(
              controller: _textCtrl,
              autofocus: true,
              textAlignVertical: TextAlignVertical.center,
              style: TextStyle(color: cs.onSurface, fontSize: 14),
              decoration: InputDecoration(
                isDense: true,
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                border: InputBorder.none,
                hintText: 'Search in PDF…',
                hintStyle: TextStyle(color: cs.onSurfaceVariant, fontSize: 14),
                suffixIcon: countLabel.isNotEmpty
                    ? Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: Text(
                          countLabel,
                          style: TextStyle(
                              color: cs.onSurfaceVariant, fontSize: 12),
                        ),
                      )
                    : null,
                suffixIconConstraints: const BoxConstraints(minWidth: 0),
              ),
              onChanged: _onTextChanged,
            ),
          ),
        ),
        const SizedBox(width: 4),
        // Previous match.
        SizedBox(
          width: 36,
          height: 36,
          child: IconButton(
            padding: EdgeInsets.zero,
            iconSize: 20,
            icon: Icon(Icons.keyboard_arrow_up_rounded,
                color: hasMatches ? widget.fg : widget.fgDim),
            onPressed: hasMatches
                ? () {
                    widget.onBeforeNavigate?.call();
                    searcher.goToPrevMatch();
                  }
                : null,
          ),
        ),
        // Next match.
        SizedBox(
          width: 36,
          height: 36,
          child: IconButton(
            padding: EdgeInsets.zero,
            iconSize: 20,
            icon: Icon(Icons.keyboard_arrow_down_rounded,
                color: hasMatches ? widget.fg : widget.fgDim),
            onPressed: hasMatches
                ? () {
                    widget.onBeforeNavigate?.call();
                    searcher.goToNextMatch();
                  }
                : null,
          ),
        ),
      ]),
    );
  }
}

/// A circular colour swatch used in the PDF text-selection pill.
class _PdfHighlightColorButton extends StatelessWidget {
  final Color color;
  final VoidCallback onTap;

  const _PdfHighlightColorButton({
    required this.color,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 28,
        height: 28,
        margin: const EdgeInsets.symmetric(horizontal: 4),
        decoration: BoxDecoration(
          color: color,
          shape: BoxShape.circle,
        ),
      ),
    );
  }
}
