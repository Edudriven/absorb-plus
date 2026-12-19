import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../models/podcast_models.dart';
import '../providers/library_provider.dart';
import '../services/podcast_feed_service.dart';
import '../widgets/podcast_preview_screen.dart';
import 'overlay_toast.dart';

/// Shows the search & subscribe bottom sheet for online RSS podcasts.
Future<void> showPodcastSearchSheet(BuildContext context) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (ctx) => const _PodcastSearchSheetBody(),
  );
}

class _PodcastSearchSheetBody extends StatefulWidget {
  const _PodcastSearchSheetBody();

  @override
  State<_PodcastSearchSheetBody> createState() => _PodcastSearchSheetBodyState();
}

class _PodcastSearchSheetBodyState extends State<_PodcastSearchSheetBody> {
  final TextEditingController _queryCtrl = TextEditingController();
  Timer? _debounceTimer;

  bool _isSearching = false;
  String? _subscribingFeedUrl;
  List<PodcastSearchResult> _searchResults = [];
  String? _error;

  @override
  void initState() {
    super.initState();
    _queryCtrl.addListener(_onQueryChanged);
  }

  @override
  void dispose() {
    _debounceTimer?.cancel();
    _queryCtrl.removeListener(_onQueryChanged);
    _queryCtrl.dispose();
    super.dispose();
  }

  void _onQueryChanged() {
    final text = _queryCtrl.text.trim();
    _debounceTimer?.cancel();

    if (text.isEmpty) {
      setState(() {
        _searchResults = [];
        _isSearching = false;
        _error = null;
      });
      return;
    }

    // Check if input is a direct RSS URL
    if (text.startsWith('http://') || text.startsWith('https://')) {
      setState(() {
        _isSearching = false;
        _error = null;
      });
      return;
    }

    _debounceTimer = Timer(const Duration(milliseconds: 350), () {
      _performSearch(text);
    });
  }

  Future<void> _performSearch(String query) async {
    setState(() {
      _isSearching = true;
      _error = null;
    });

    final results = await PodcastFeedService.instance.searchApplePodcasts(query);
    if (!mounted) return;

    setState(() {
      _isSearching = false;
      _searchResults = results;
      if (results.isEmpty) {
        _error = 'No podcasts found for "$query"';
      }
    });
  }

  Future<void> _subscribeToRssUrl(String url, {String? defaultTitle, String? defaultAuthor, String? defaultCover}) async {
    final cleanUrl = url.trim();
    if (cleanUrl.isEmpty) return;

    setState(() => _subscribingFeedUrl = cleanUrl);

    try {
      final show = await PodcastFeedService.instance.fetchAndParseRss(
        cleanUrl,
        defaultTitle: defaultTitle,
        defaultAuthor: defaultAuthor,
        defaultCover: defaultCover,
      );

      if (!mounted) return;

      if (show == null) {
        setState(() => _subscribingFeedUrl = null);
        showOverlayToast(
          context,
          'Could not parse podcast RSS feed',
          icon: Icons.error_outline_rounded,
        );
        return;
      }

      await PodcastFeedService.instance.subscribe(show);

      if (!mounted) return;

      final lib = context.read<LibraryProvider>();
      await lib.subscribePodcast(show.id);
      await lib.loadLibraries();
      await lib.selectLibrary(PodcastFeedService.podcastLibraryId);

      Navigator.of(context).pop();

      showOverlayToast(
        context,
        'Subscribed to ${show.title} (${show.episodes.length} episodes)',
        icon: Icons.check_circle_outline_rounded,
      );
    } catch (e) {
      if (mounted) {
        setState(() => _subscribingFeedUrl = null);
        showOverlayToast(
          context,
          'Subscription error: $e',
          icon: Icons.error_outline_rounded,
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    final isDirectUrl = _queryCtrl.text.trim().startsWith('http://') ||
        _queryCtrl.text.trim().startsWith('https://');

    return Container(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.of(context).size.height * 0.85,
      ),
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
      ),
      padding: EdgeInsets.only(bottom: bottomInset),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: 12),
          Center(
            child: Container(
              width: 40,
              height: 4,
              decoration: BoxDecoration(
                color: cs.onSurfaceVariant.withValues(alpha: 0.3),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
          const SizedBox(height: 16),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Row(
              children: [
                Icon(Icons.podcasts_rounded, color: cs.primary, size: 24),
                const SizedBox(width: 10),
                Text(
                  'Add Podcast / RSS Feed',
                  style: tt.titleLarge?.copyWith(fontWeight: FontWeight.w600),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: TextField(
              controller: _queryCtrl,
              autofocus: true,
              textInputAction: TextInputAction.search,
              onSubmitted: (val) {
                if (isDirectUrl) {
                  _subscribeToRssUrl(val);
                } else if (val.trim().isNotEmpty) {
                  _performSearch(val);
                }
              },
              decoration: InputDecoration(
                hintText: 'Search podcasts or paste RSS feed URL...',
                prefixIcon: const Icon(Icons.search_rounded),
                suffixIcon: _queryCtrl.text.isNotEmpty
                    ? IconButton(
                        icon: const Icon(Icons.clear_rounded),
                        onPressed: () => _queryCtrl.clear(),
                      )
                    : null,
                filled: true,
                fillColor: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(16),
                  borderSide: BorderSide.none,
                ),
                contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              ),
            ),
          ),
          const SizedBox(height: 8),
          if (isDirectUrl)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: ElevatedButton.icon(
                onPressed: _subscribingFeedUrl != null
                    ? null
                    : () => _subscribeToRssUrl(_queryCtrl.text.trim()),
                icon: _subscribingFeedUrl != null
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.rss_feed_rounded),
                label: Text(
                  _subscribingFeedUrl != null
                      ? 'Fetching Podcast Feed...'
                      : 'Subscribe via Direct RSS URL',
                ),
                style: ElevatedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
              ),
            ),
          if (_isSearching)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 32),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (_error != null)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 32, horizontal: 24),
              child: Center(
                child: Text(
                  _error!,
                  style: tt.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
                  textAlign: TextAlign.center,
                ),
              ),
            )
          else if (!isDirectUrl && _searchResults.isNotEmpty)
            Flexible(
              child: ListView.separated(
                shrinkWrap: true,
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                itemCount: _searchResults.length,
                separatorBuilder: (_, __) => const Divider(height: 1, indent: 68),
                itemBuilder: (ctx, i) {
                  final item = _searchResults[i];
                  final isSubscribed = PodcastFeedService.instance.shows.any(
                    (s) => s.feedUrl == item.feedUrl,
                  );
                  final isBusy = _subscribingFeedUrl == item.feedUrl;

                  return ListTile(
                    contentPadding: const EdgeInsets.symmetric(vertical: 6, horizontal: 8),
                    onTap: () {
                      // Open full preview screen for this RSS podcast.
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => PodcastPreviewScreen(
                            rssMode: true,
                            podcast: {
                              'title': item.title,
                              'author': item.author,
                              'feedUrl': item.feedUrl,
                              'cover': item.coverUrl,
                              'genres': item.genres,
                            },
                            onSubscribed: () {
                              // Refresh search results so the "Subscribed"
                              // badge appears on the tile we just came back to.
                              if (mounted) setState(() {});
                            },
                          ),
                        ),
                      );
                    },
                    leading: ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: item.coverUrl.isNotEmpty
                          ? Image.network(
                              item.coverUrl,
                              cacheWidth: 600,
                              width: 52,
                              height: 52,
                              fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) => Container(
                                width: 52,
                                height: 52,
                                color: cs.primaryContainer,
                                child: Icon(Icons.podcasts_rounded, color: cs.onPrimaryContainer),
                              ),
                            )
                          : Container(
                              width: 52,
                              height: 52,
                              color: cs.primaryContainer,
                              child: Icon(Icons.podcasts_rounded, color: cs.onPrimaryContainer),
                            ),
                    ),
                    title: Text(
                      item.title,
                      style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          item.author,
                          style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        if (item.genres.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            item.genres.first,
                            style: TextStyle(
                              fontSize: 10,
                              color: cs.primary,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ],
                      ],
                    ),
                    trailing: isSubscribed
                        ? OutlinedButton.icon(
                            onPressed: null,
                            icon: const Icon(Icons.check_rounded, size: 16),
                            label: const Text('Subscribed', style: TextStyle(fontSize: 12)),
                            style: OutlinedButton.styleFrom(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                              visualDensity: VisualDensity.compact,
                            ),
                          )
                        : FilledButton.tonal(
                            onPressed: _subscribingFeedUrl != null
                                ? null
                                : () => _subscribeToRssUrl(
                                      item.feedUrl,
                                      defaultTitle: item.title,
                                      defaultAuthor: item.author,
                                      defaultCover: item.coverUrl,
                                    ),
                            child: isBusy
                                ? const SizedBox(
                                    width: 14,
                                    height: 14,
                                    child: CircularProgressIndicator(strokeWidth: 2),
                                  )
                                : const Text('Subscribe', style: TextStyle(fontSize: 12)),
                          ),
                  );
                },
              ),
            )
          else if (!isDirectUrl && _queryCtrl.text.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 48, horizontal: 32),
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.rss_feed_rounded,
                      size: 48,
                      color: cs.onSurfaceVariant.withValues(alpha: 0.3),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'Search online podcasts by name or paste any direct RSS feed link.',
                      style: tt.bodyMedium?.copyWith(
                        color: cs.onSurfaceVariant.withValues(alpha: 0.7),
                      ),
                      textAlign: TextAlign.center,
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}
