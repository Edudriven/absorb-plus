import '../metadata_override_service.dart';
import 'onedrive_stream_server.dart';

/// Represents a single audio track in a OneDrive audiobook.
class OneDriveTrack {
  final String id;
  final String filename;
  final String ext;
  final int size;
  final double duration;
  final int? trackNumber;
  final int? discNumber;
  final String? title;

  OneDriveTrack({
    required this.id,
    required this.filename,
    required this.ext,
    required this.size,
    required this.duration,
    this.trackNumber,
    this.discNumber,
    this.title,
  });

  String get contentUrl => OneDriveStreamServer.instance.getStreamUrl(id);

  OneDriveTrack copyWith({
    String? id,
    String? filename,
    String? ext,
    int? size,
    double? duration,
    int? trackNumber,
    int? discNumber,
    String? title,
  }) {
    return OneDriveTrack(
      id: id ?? this.id,
      filename: filename ?? this.filename,
      ext: ext ?? this.ext,
      size: size ?? this.size,
      duration: duration ?? this.duration,
      trackNumber: trackNumber ?? this.trackNumber,
      discNumber: discNumber ?? this.discNumber,
      title: title ?? this.title,
    );
  }

  Map<String, dynamic> toAbsAudioTrack({double startOffset = 0.0}) {
    return {
      'index': trackNumber ?? 1,
      'startOffset': startOffset,
      'duration': duration,
      'title': title ?? filename,
      'contentUrl': contentUrl,
      'mimeType': _mimeType,
      'metadata': {
        'filename': filename,
        'ext': '.$ext',
        'size': size,
      },
    };
  }

  String get _mimeType {
    final lower = ext.toLowerCase();
    if (lower == 'mp3') return 'audio/mpeg';
    if (lower == 'm4b' || lower == 'm4a') return 'audio/mp4';
    if (lower == 'flac') return 'audio/flac';
    if (lower == 'aac') return 'audio/aac';
    if (lower == 'ogg' || lower == 'opus') return 'audio/ogg';
    if (lower == 'wav') return 'audio/wav';
    if (lower == 'wma') return 'audio/x-ms-wma';
    return 'application/octet-stream';
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'filename': filename,
        'ext': ext,
        'size': size,
        'duration': duration,
        'trackNumber': trackNumber,
        'discNumber': discNumber,
        'title': title,
      };

  factory OneDriveTrack.fromJson(Map<String, dynamic> json) => OneDriveTrack(
        id: json['id'] as String,
        filename: json['filename'] as String,
        ext: json['ext'] as String,
        size: (json['size'] as num?)?.toInt() ?? 0,
        duration: (json['duration'] as num?)?.toDouble() ?? 0.0,
        trackNumber: json['trackNumber'] as int?,
        discNumber: json['discNumber'] as int?,
        title: json['title'] as String?,
      );
}

/// Represents an audiobook discovered in a OneDrive library folder.
class OneDriveBook {
  final String id;
  final String folderId;
  final String title;
  final String author;
  final String? narrator;
  final String? description;
  final String? publishedYear;
  final String? publisher;
  final String? series;
  final String? seriesPart;
  final List<String> genres;
  final String? asin;
  final String? coverFileId;
  final List<OneDriveTrack> tracks;
  final List<Map<String, dynamic>> chapters;
  final double duration;
  final DateTime addedAt;

  OneDriveBook({
    required this.id,
    required this.folderId,
    required this.title,
    required this.author,
    this.narrator,
    this.description,
    this.publishedYear,
    this.publisher,
    this.series,
    this.seriesPart,
    this.genres = const [],
    this.asin,
    this.coverFileId,
    required this.tracks,
    this.chapters = const [],
    required this.duration,
    required this.addedAt,
  });

  OneDriveBook copyWith({
    String? id,
    String? folderId,
    String? title,
    String? author,
    String? narrator,
    String? description,
    String? publishedYear,
    String? publisher,
    String? series,
    String? seriesPart,
    List<String>? genres,
    String? asin,
    String? coverFileId,
    List<OneDriveTrack>? tracks,
    List<Map<String, dynamic>>? chapters,
    double? duration,
    DateTime? addedAt,
  }) {
    return OneDriveBook(
      id: id ?? this.id,
      folderId: folderId ?? this.folderId,
      title: title ?? this.title,
      author: author ?? this.author,
      narrator: narrator ?? this.narrator,
      description: description ?? this.description,
      publishedYear: publishedYear ?? this.publishedYear,
      publisher: publisher ?? this.publisher,
      series: series ?? this.series,
      seriesPart: seriesPart ?? this.seriesPart,
      genres: genres ?? this.genres,
      asin: asin ?? this.asin,
      coverFileId: coverFileId ?? this.coverFileId,
      tracks: tracks ?? this.tracks,
      chapters: chapters ?? this.chapters,
      duration: duration ?? this.duration,
      addedAt: addedAt ?? this.addedAt,
    );
  }

  Map<String, dynamic> toAbsItem(String libraryId) {
    var offset = 0.0;
    final audioTracks = <Map<String, dynamic>>[];
    for (final t in tracks) {
      audioTracks.add(t.toAbsAudioTrack(startOffset: offset));
      offset += t.duration;
    }

    final effectiveChapters = <Map<String, dynamic>>[];
    if (chapters.isNotEmpty) {
      effectiveChapters.addAll(chapters);
    } else if (tracks.length > 1) {
      var chOffset = 0.0;
      for (int i = 0; i < tracks.length; i++) {
        final trk = tracks[i];
        final chEnd = chOffset + trk.duration;
        effectiveChapters.add({
          'id': i,
          'start': chOffset,
          'end': chEnd,
          'title': trk.title ?? trk.filename,
        });
        chOffset = chEnd;
      }
    }

    final totalSize = tracks.fold<int>(0, (sum, t) => sum + t.size);
    final overrideCover = MetadataOverrideService().coverUrlFor(id);

    final seriesList = <Map<String, dynamic>>[];
    if (series != null && series!.isNotEmpty) {
      seriesList.add({
        'id': 'series_${series.hashCode.abs()}',
        'name': series!,
        'sequence': seriesPart ?? '1',
      });
    }

    final defaultCover = coverFileId != null
        ? OneDriveStreamServer.instance.getCoverUrl(coverFileId!)
        : (tracks.isNotEmpty
            ? OneDriveStreamServer.instance.getCoverUrl(tracks.first.id)
            : null);
    final coverPath = overrideCover ?? defaultCover;

    return {
      'id': id,
      'ino': id,
      'libraryId': libraryId,
      'folderId': folderId,
      'mediaType': 'book',
      'media': {
        'metadata': {
          'title': title,
          'subtitle': null,
          'authorName': author,
          'narratorName': narrator,
          'series': seriesList,
          'seriesName': series,
          'genres': genres,
          'publishedYear': publishedYear,
          'publishedDate': null,
          'publisher': publisher,
          'description': description,
          'isbn': null,
          'asin': asin,
          'language': null,
          'explicit': false,
          'abridged': false,
        },
        'coverPath': coverPath,
        'tags': <String>[],
        'audioFiles': audioTracks,
        'chapters': effectiveChapters,
        'duration': duration,
        'size': totalSize,
        'numTracks': tracks.length,
        'numAudioFiles': tracks.length,
        'numChapters': effectiveChapters.length,
      },
      'addedAt': addedAt.millisecondsSinceEpoch,
      'updatedAt': addedAt.millisecondsSinceEpoch,
    };
  }

  Map<String, dynamic> toLibraryItem() {
    return {
      'id': id,
      'folderId': folderId,
      'title': title,
      'author': author,
      'duration': duration,
      'numTracks': tracks.length,
      'addedAt': addedAt.millisecondsSinceEpoch,
    };
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'folderId': folderId,
        'title': title,
        'author': author,
        'narrator': narrator,
        'description': description,
        'publishedYear': publishedYear,
        'publisher': publisher,
        'series': series,
        'seriesPart': seriesPart,
        'genres': genres,
        'asin': asin,
        'coverFileId': coverFileId,
        'tracks': tracks.map((t) => t.toJson()).toList(),
        'chapters': chapters,
        'duration': duration,
        'addedAt': addedAt.toIso8601String(),
      };

  factory OneDriveBook.fromJson(Map<String, dynamic> json) => OneDriveBook(
        id: json['id'] as String,
        folderId: json['folderId'] as String,
        title: json['title'] as String,
        author: json['author'] as String,
        narrator: json['narrator'] as String?,
        description: json['description'] as String?,
        publishedYear: json['publishedYear'] as String?,
        publisher: json['publisher'] as String?,
        series: json['series'] as String?,
        seriesPart: json['seriesPart'] as String?,
        genres: (json['genres'] as List<dynamic>?)?.map((e) => e.toString()).toList() ?? const [],
        asin: json['asin'] as String?,
        coverFileId: json['coverFileId'] as String?,
        tracks: (json['tracks'] as List<dynamic>?)
                ?.map((t) => OneDriveTrack.fromJson(t as Map<String, dynamic>))
                .toList() ??
            const [],
        chapters: (json['chapters'] as List<dynamic>?)
                ?.map((c) => Map<String, dynamic>.from(c as Map))
                .toList() ??
            const [],
        duration: (json['duration'] as num?)?.toDouble() ?? 0.0,
        addedAt: json['addedAt'] != null
            ? (DateTime.tryParse(json['addedAt'] as String) ?? DateTime.now())
            : DateTime.now(),
      );
}
