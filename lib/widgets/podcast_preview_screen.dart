import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/auth_provider.dart';
import '../providers/library_provider.dart';
import '../services/podcast_feed_service.dart';
import '../widgets/desktop_page_body.dart';
import '../widgets/html_description.dart';
import '../widgets/overlay_toast.dart';
import '../widgets/expressive.dart';
import '../l10n/app_localizations.dart';

// ═══════════════════════════════════════════════════════════════
//  Public Podcast Preview / Confirmation Screen
//
//  Supports two modes:
//  a) ABS server mode  — supply [libraryId] + [folderId] + [onAdded].
//     Uses api.getPodcastFeed + api.createPodcast (admin flow).
//  b) RSS standalone mode — supply [rssMode] = true.
//     Uses PodcastFeedService.fetchAndParseRss + subscribe.
//     Optional [onSubscribed] callback runs after a successful subscribe.
//     Shows a "Subscribed" state if the feed is already subscribed.
// ═══════════════════════════════════════════════════════════════

/// Navigate to or push this widget to preview a podcast before adding/subscribing.
///
/// For ABS-server mode supply [libraryId], [folderId] and [onAdded].
/// For RSS-standalone mode pass `rssMode: true`; use [onSubscribed] for
/// a post-subscribe callback.
class PodcastPreviewScreen extends StatefulWidget {
  /// The raw podcast map (from ABS search, iTunes lookup, or Apple RSS chart).
  /// Expected keys: title/trackName/collectionName, artistName/author,
  /// feedUrl, cover/imageUrl/artworkUrl600, description, genres.
  final Map<String, dynamic> podcast;

  // ABS server mode
  final String? libraryId;
  final String? folderId;
  final VoidCallback? onAdded;

  // RSS standalone mode
  final bool rssMode;
  final VoidCallback? onSubscribed;

  const PodcastPreviewScreen({
    super.key,
    required this.podcast,
    // ABS mode
    this.libraryId,
    this.folderId,
    this.onAdded,
    // RSS mode
    this.rssMode = false,
    this.onSubscribed,
  });

  @override
  State<PodcastPreviewScreen> createState() => _PodcastPreviewScreenState();
}

class _PodcastPreviewScreenState extends State<PodcastPreviewScreen> {
  bool _loadingFeed = false;
  bool _busy = false; // adding (ABS) or subscribing (RSS)
  Map<String, dynamic>? _feedData;
  List<dynamic> _feedEpisodes = [];

  Map<String, dynamic> get _pod => widget.podcast;

  String get _title =>
      _pod['title'] as String? ??
      _pod['trackName'] as String? ??
      _pod['collectionName'] as String? ??
      (mounted ? AppLocalizations.of(context)!.adminPodcastsPodcastFallback : 'Podcast');

  String get _author => _pod['artistName'] as String? ?? _pod['author'] as String? ?? '';

  String get _feedUrl => _pod['feedUrl'] as String? ?? '';

  String get _imageUrl =>
      _pod['cover'] as String? ??
      _pod['imageUrl'] as String? ??
      _pod['artworkUrl600'] as String? ??
      '';

  String get _description =>
      _feedData?['metadata']?['description'] as String? ??
      _pod['description'] as String? ??
      '';

  List<dynamic> get _genres => _pod['genres'] as List? ?? [];

  /// Whether this feed is already subscribed via PodcastFeedService.
  bool get _alreadySubscribed =>
      PodcastFeedService.instance.shows.any((s) => s.feedUrl == _feedUrl);

  @override
  void initState() {
    super.initState();
    if (_feedUrl.isNotEmpty) {
      if (widget.rssMode) {
        _loadRssFeedPreview();
      } else {
        _loadAbsFeed();
      }
    }
  }

  // ─── ABS mode: load feed via API ────────────────────────────

  Future<void> _loadAbsFeed() async {
    final api = context.read<AuthProvider>().apiService;
    if (api == null) return;
    setState(() => _loadingFeed = true);
    final result = await api.getPodcastFeed(_feedUrl);
    if (result != null && mounted) {
      setState(() {
        _feedData = result['podcast'] as Map<String, dynamic>? ?? result;
        _feedEpisodes = _feedData?['episodes'] as List? ?? [];
        _loadingFeed = false;
      });
    } else if (mounted) {
      setState(() => _loadingFeed = false);
    }
  }

  Future<void> _addPodcast() async {
    final l = AppLocalizations.of(context)!;
    if (_feedUrl.isEmpty) {
      _toast(l.adminPodcastsNoFeedFound);
      return;
    }
    final api = context.read<AuthProvider>().apiService;
    if (api == null) return;
    setState(() => _busy = true);
    final result = await api.createPodcast(
      libraryId: widget.libraryId!,
      folderId: widget.folderId!,
      feedUrl: _feedUrl,
      podcastData: _pod,
    );
    if (mounted) {
      final l2 = AppLocalizations.of(context)!;
      setState(() => _busy = false);
      if (result != null) {
        widget.onAdded?.call();
        _toast(l2.adminPodcastsAddedToLibrary(_title),
            icon: Icons.check_circle_outline_rounded);
        Navigator.pop(context);
      } else {
        _toast(l2.adminPodcastsFailedToAdd(_title),
            icon: Icons.error_outline_rounded);
      }
    }
  }

  // ─── RSS mode: load preview via PodcastFeedService ──────────

  Future<void> _loadRssFeedPreview() async {
    setState(() => _loadingFeed = true);
    try {
      final show = await PodcastFeedService.instance.fetchAndParseRss(
        _feedUrl,
        defaultTitle: _pod['title'] as String? ?? _pod['trackName'] as String?,
        defaultAuthor: _pod['artistName'] as String? ?? _pod['author'] as String?,
        defaultCover: _imageUrl.isNotEmpty ? _imageUrl : null,
      );
      if (show != null && mounted) {
        // Populate preview episodes from the parsed RSS show
        final episodes = show.episodes
            .map((e) => <String, dynamic>{'title': e.title})
            .toList();
        setState(() {
          _feedEpisodes = episodes;
          _loadingFeed = false;
        });
      } else if (mounted) {
        setState(() => _loadingFeed = false);
      }
    } catch (_) {
      if (mounted) setState(() => _loadingFeed = false);
    }
  }

  Future<void> _subscribe() async {
    if (_feedUrl.isEmpty) {
      _toast('No RSS feed URL found', icon: Icons.error_outline_rounded);
      return;
    }
    setState(() => _busy = true);
    try {
      final show = await PodcastFeedService.instance.fetchAndParseRss(
        _feedUrl,
        defaultTitle: _pod['title'] as String? ?? _pod['trackName'] as String?,
        defaultAuthor: _pod['artistName'] as String? ?? _pod['author'] as String?,
        defaultCover: _imageUrl.isNotEmpty ? _imageUrl : null,
      );
      if (!mounted) return;
      if (show == null) {
        setState(() => _busy = false);
        _toast('Could not parse podcast RSS feed',
            icon: Icons.error_outline_rounded);
        return;
      }
      await PodcastFeedService.instance.subscribe(show);
      if (!mounted) return;
      final lib = context.read<LibraryProvider>();
      await lib.subscribePodcast(show.id);
      await lib.loadLibraries();
      await lib.selectLibrary(PodcastFeedService.podcastLibraryId);
      if (!mounted) return;
      setState(() => _busy = false);
      _toast(
        'Subscribed to ${show.title} (${show.episodes.length} episodes)',
        icon: Icons.check_circle_outline_rounded,
      );
      widget.onSubscribed?.call();
      Navigator.pop(context);
    } catch (e) {
      if (mounted) {
        setState(() => _busy = false);
        _toast('Subscription error: $e', icon: Icons.error_outline_rounded);
      }
    }
  }

  // ─── Build ───────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final l = AppLocalizations.of(context)!;

    final alreadySubscribed = widget.rssMode && _alreadySubscribed;

    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: DesktopPageBody(
        maxWidth: 1040,
        child: SafeArea(
          child: Column(
            children: [
              // Header
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 4, 8, 0),
                child: Row(
                  children: [
                    IconButton(
                      icon: Icon(Icons.arrow_back_rounded,
                          color: cs.onSurface.withValues(alpha: 0.54)),
                      onPressed: () => Navigator.pop(context),
                    ),
                    const Spacer(),
                  ],
                ),
              ),

              Expanded(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 100),
                  children: [
                    // Cover + title
                    Center(
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(16),
                        child: _imageUrl.isNotEmpty
                            ? Image.network(
                                _imageUrl,
                                cacheWidth: 600,
                                width: 160,
                                height: 160,
                                fit: BoxFit.cover,
                                errorBuilder: (_, __, ___) =>
                                    _coverPlaceholder(cs),
                              )
                            : _coverPlaceholder(cs),
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      _title,
                      style: tt.titleLarge?.copyWith(
                          fontWeight: FontWeight.w700, color: cs.onSurface),
                      textAlign: TextAlign.center,
                    ),
                    if (_author.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        _author,
                        style: tt.bodyMedium?.copyWith(
                            color: cs.onSurfaceVariant.withValues(alpha: 0.6)),
                        textAlign: TextAlign.center,
                      ),
                    ],
                    const SizedBox(height: 12),

                    // Genres
                    if (_genres.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: Wrap(
                          alignment: WrapAlignment.center,
                          spacing: 6,
                          runSpacing: 4,
                          children: _genres
                              .map((g) => Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 10, vertical: 4),
                                    decoration: BoxDecoration(
                                      color: cs.surfaceContainerHighest,
                                      borderRadius: BorderRadius.circular(12),
                                    ),
                                    child: Text(
                                      g.toString(),
                                      style: tt.labelSmall?.copyWith(
                                          color: cs.onSurfaceVariant,
                                          fontSize: 11),
                                    ),
                                  ))
                              .toList(),
                        ),
                      ),

                    // Feed URL
                    if (_feedUrl.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(Icons.rss_feed_rounded,
                                size: 14,
                                color: cs.onSurface.withValues(alpha: 0.25)),
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                _feedUrl,
                                style: tt.labelSmall?.copyWith(
                                    color:
                                        cs.onSurface.withValues(alpha: 0.25),
                                    fontSize: 10),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      ),

                    // Description
                    if (_description.isNotEmpty) ...[
                      HtmlDescription(
                        html: _description,
                        maxLines: 6,
                        style: tt.bodySmall?.copyWith(
                            color: cs.onSurface.withValues(alpha: 0.5),
                            height: 1.5),
                        linkColor: cs.primary,
                      ),
                      const SizedBox(height: 16),
                    ],

                    // Episode preview
                    if (_loadingFeed)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 20),
                        child: Center(
                            child: AdaptiveSpinner(strokeWidth: 2)),
                      )
                    else if (_feedEpisodes.isNotEmpty) ...[
                      Text(
                        l.adminPodcastsEpisodesInFeed(_feedEpisodes.length),
                        style: tt.labelMedium?.copyWith(
                            color: cs.onSurfaceVariant.withValues(alpha: 0.6),
                            fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 8),
                      ...(_feedEpisodes.take(5).map((ep) {
                        final epMap = ep as Map<String, dynamic>;
                        final epTitle = epMap['title'] as String? ??
                            l.adminPodcastsEpisodeFallback;
                        return Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 8),
                            decoration: BoxDecoration(
                              color: cs.surfaceContainerHigh,
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Text(
                              epTitle,
                              style: tt.bodySmall?.copyWith(
                                  color: cs.onSurface.withValues(alpha: 0.54)),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        );
                      })),
                      if (_feedEpisodes.length > 5)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(
                            l.adminPodcastsMoreEpisodes(
                                _feedEpisodes.length - 5),
                            style: tt.labelSmall?.copyWith(
                                color: cs.onSurface.withValues(alpha: 0.24)),
                            textAlign: TextAlign.center,
                          ),
                        ),
                    ],
                  ],
                ),
              ),

              // Action button
              Padding(
                padding: EdgeInsets.fromLTRB(
                    20,
                    8,
                    20,
                    MediaQuery.of(context).padding.bottom + 12),
                child: SizedBox(
                  width: double.infinity,
                  height: 48,
                  child: alreadySubscribed
                      ? OutlinedButton.icon(
                          onPressed: null,
                          icon: const Icon(Icons.check_rounded),
                          label: const Text(
                            'Subscribed',
                            style: TextStyle(fontWeight: FontWeight.w700),
                          ),
                        )
                      : FilledButton.icon(
                          onPressed: _busy
                              ? null
                              : (widget.rssMode ? _subscribe : _addPodcast),
                          icon: _busy
                              ? SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: AdaptiveSpinner(
                                      strokeWidth: 2,
                                      color: cs.onSurface),
                                )
                              : Icon(widget.rssMode
                                  ? Icons.rss_feed_rounded
                                  : Icons.add_rounded),
                          label: Text(
                            _busy
                                ? (widget.rssMode
                                    ? 'Subscribing…'
                                    : l.adminPodcastsAdding)
                                : (widget.rssMode
                                    ? 'Subscribe'
                                    : l.adminPodcastsAddToLibrary),
                            style:
                                const TextStyle(fontWeight: FontWeight.w700),
                          ),
                          style: FilledButton.styleFrom(
                            backgroundColor: cs.primary,
                            shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(14)),
                          ),
                        ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _coverPlaceholder(ColorScheme cs) => Container(
        width: 160,
        height: 160,
        decoration: BoxDecoration(
            color: cs.onSurface.withValues(alpha: 0.06),
            borderRadius: BorderRadius.circular(16)),
        child: Icon(Icons.podcasts_rounded,
            color: cs.onSurfaceVariant.withValues(alpha: 0.5), size: 48),
      );

  void _toast(String s, {IconData? icon}) =>
      showOverlayToast(context, s, icon: icon);
}
