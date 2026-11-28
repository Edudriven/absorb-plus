import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../main.dart' show einkModeNotifier, flatNotifier;
import '../providers/library_provider.dart';
import '../services/audio_player_service.dart';
import '../services/chromecast_service.dart';
import '../utils/absorbing_list.dart';
import 'absorbing_card.dart';
import 'book_card.dart';
import 'cover_glow.dart';

/// The real card of the book playing (or the first one on the Absorbing
/// page) beside a live Library BookCard, shrunk to sit at the top of the
/// Appearance and Absorbing Cards settings so both player and library changes
/// show as they will really look.
class AbsorbingCardPreview extends StatefulWidget {
  static const double height = 300;

  const AbsorbingCardPreview({super.key});

  @override
  State<AbsorbingCardPreview> createState() => _AbsorbingCardPreviewState();
}

class _AbsorbingCardPreviewState extends State<AbsorbingCardPreview> {
  bool _rectangleCovers = false;
  String _coverSize = 'medium';

  @override
  void initState() {
    super.initState();
    _loadLibraryAppearance();
    PlayerSettings.settingsChanged.addListener(_loadLibraryAppearance);
  }

  @override
  void dispose() {
    PlayerSettings.settingsChanged.removeListener(_loadLibraryAppearance);
    super.dispose();
  }

  Future<void> _loadLibraryAppearance() async {
    final rect = await PlayerSettings.getRectangleCovers();
    final size = await PlayerSettings.getCoverSize();
    if (!mounted) return;
    if (rect != _rectangleCovers || size != _coverSize) {
      setState(() {
        _rectangleCovers = rect;
        _coverSize = size;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final lib = context.watch<LibraryProvider>();
    final player = AudioPlayerService();
    final books = buildAbsorbingList(
      lib,
      player: player,
      cast: ChromecastService(),
      mergeLibraries: true,
    );
    final screen = MediaQuery.sizeOf(context);
    final cardWidth = math.min(screen.width, 440.0) - 40;
    final cardHeight = math.min(cardWidth * 1.8, math.max(screen.height * 0.74, 420.0));
    final libTileWidth = switch (_coverSize) {
      'small' => 98.0,
      'large' => 130.0,
      _ => 114.0,
    };

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
      child: Container(
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: Theme.of(context).scaffoldBackgroundColor,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.5)),
        ),
        child: Stack(
          fit: StackFit.expand,
          children: [
            ListenableBuilder(
              listenable: Listenable.merge([flatNotifier, einkModeNotifier]),
              builder: (_, __) => flatNotifier.value || einkModeNotifier.value
                  ? const SizedBox.shrink()
                  : const CoverGlow(height: AbsorbingCardPreview.height - 18),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: books.isEmpty
                  ? Center(child: Icon(Icons.headphones_rounded, size: 40, color: cs.onSurfaceVariant))
                  : Row(
                      children: [
                        Expanded(
                          flex: 3,
                          child: FittedBox(
                            fit: BoxFit.contain,
                            child: SizedBox(
                              width: cardWidth,
                              height: cardHeight,
                              child: IgnorePointer(
                                child: ExcludeSemantics(
                                  child: AbsorbingCard(
                                    key: ValueKey('preview-${absorbingKeyOf(books.first)}'),
                                    item: books.first,
                                    player: player,
                                    preview: true,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          flex: 2,
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Flexible(
                                child: FittedBox(
                                  fit: BoxFit.contain,
                                  child: SizedBox(
                                    width: libTileWidth,
                                    child: IgnorePointer(
                                      child: ExcludeSemantics(
                                        child: BookCard(
                                          item: books.first,
                                          showProgress: true,
                                          showSubtitle: true,
                                          coverAspectRatio: _rectangleCovers ? 2 / 3 : 1.0,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                'Library',
                                style: tt.labelSmall?.copyWith(
                                  color: cs.onSurfaceVariant.withValues(alpha: 0.7),
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ],
                          ),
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
