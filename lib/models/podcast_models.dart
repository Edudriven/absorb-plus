/// Represents a subscribed podcast show from an RSS feed.
class PodcastFeedShow {
  final String id;
  final String title;
  final String author;
  final String description;
  final String coverUrl;
  final String feedUrl;
  final String? link;
  final List<String> genres;
  final DateTime subscribedAt;
  final List<PodcastFeedEpisode> episodes;

  const PodcastFeedShow({
    required this.id,
    required this.title,
    required this.author,
    required this.description,
    required this.coverUrl,
    required this.feedUrl,
    this.link,
    this.genres = const [],
    required this.subscribedAt,
    this.episodes = const [],
  });

  PodcastFeedShow copyWith({
    String? id,
    String? title,
    String? author,
    String? description,
    String? coverUrl,
    String? feedUrl,
    String? link,
    List<String>? genres,
    DateTime? subscribedAt,
    List<PodcastFeedEpisode>? episodes,
  }) {
    return PodcastFeedShow(
      id: id ?? this.id,
      title: title ?? this.title,
      author: author ?? this.author,
      description: description ?? this.description,
      coverUrl: coverUrl ?? this.coverUrl,
      feedUrl: feedUrl ?? this.feedUrl,
      link: link ?? this.link,
      genres: genres ?? this.genres,
      subscribedAt: subscribedAt ?? this.subscribedAt,
      episodes: episodes ?? this.episodes,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'author': author,
        'description': description,
        'coverUrl': coverUrl,
        'feedUrl': feedUrl,
        if (link != null) 'link': link,
        'genres': genres,
        'subscribedAt': subscribedAt.toIso8601String(),
        'episodes': episodes.map((e) => e.toJson()).toList(),
      };

  factory PodcastFeedShow.fromJson(Map<String, dynamic> json) {
    return PodcastFeedShow(
      id: json['id'] as String,
      title: json['title'] as String? ?? 'Untitled Podcast',
      author: json['author'] as String? ?? 'Unknown Author',
      description: json['description'] as String? ?? '',
      coverUrl: json['coverUrl'] as String? ?? '',
      feedUrl: json['feedUrl'] as String? ?? '',
      link: json['link'] as String?,
      genres: (json['genres'] as List<dynamic>?)?.map((e) => e.toString()).toList() ?? const [],
      subscribedAt: json['subscribedAt'] != null
          ? DateTime.tryParse(json['subscribedAt'] as String) ?? DateTime.now()
          : DateTime.now(),
      episodes: (json['episodes'] as List<dynamic>?)
              ?.map((e) => PodcastFeedEpisode.fromJson(Map<String, dynamic>.from(e as Map)))
              .toList() ??
          const [],
    );
  }

  /// Converts this show to an Audiobookshelf-compliant library item map.
  Map<String, dynamic> toAbsItem(String libraryId) {
    return {
      'id': id,
      'ino': id,
      'libraryId': libraryId,
      'mediaType': 'podcast',
      'media': {
        'metadata': {
          'title': title,
          'author': author,
          'authorName': author,
          'description': description,
          'genres': genres,
          'feedUrl': feedUrl,
        },
        'coverPath': coverUrl,
        'numEpisodes': episodes.length,
        'episodes': episodes.map((e) => e.toAbsEpisode(id)).toList(),
      },
      'addedAt': subscribedAt.millisecondsSinceEpoch,
      'updatedAt': DateTime.now().millisecondsSinceEpoch,
    };
  }
}

/// Represents an episode in a podcast RSS feed.
class PodcastFeedEpisode {
  final String id;
  final String podcastId;
  final String title;
  final String description;
  final DateTime pubDate;
  final double duration;
  final String enclosureUrl;
  final int enclosureLength;
  final String enclosureType;
  final String? coverUrl;
  final int? season;
  final int? episode;

  const PodcastFeedEpisode({
    required this.id,
    required this.podcastId,
    required this.title,
    required this.description,
    required this.pubDate,
    required this.duration,
    required this.enclosureUrl,
    this.enclosureLength = 0,
    this.enclosureType = 'audio/mpeg',
    this.coverUrl,
    this.season,
    this.episode,
  });

  PodcastFeedEpisode copyWith({
    String? id,
    String? podcastId,
    String? title,
    String? description,
    DateTime? pubDate,
    double? duration,
    String? enclosureUrl,
    int? enclosureLength,
    String? enclosureType,
    String? coverUrl,
    int? season,
    int? episode,
  }) {
    return PodcastFeedEpisode(
      id: id ?? this.id,
      podcastId: podcastId ?? this.podcastId,
      title: title ?? this.title,
      description: description ?? this.description,
      pubDate: pubDate ?? this.pubDate,
      duration: duration ?? this.duration,
      enclosureUrl: enclosureUrl ?? this.enclosureUrl,
      enclosureLength: enclosureLength ?? this.enclosureLength,
      enclosureType: enclosureType ?? this.enclosureType,
      coverUrl: coverUrl ?? this.coverUrl,
      season: season ?? this.season,
      episode: episode ?? this.episode,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'podcastId': podcastId,
        'title': title,
        'description': description,
        'pubDate': pubDate.toIso8601String(),
        'duration': duration,
        'enclosureUrl': enclosureUrl,
        'enclosureLength': enclosureLength,
        'enclosureType': enclosureType,
        if (coverUrl != null) 'coverUrl': coverUrl,
        if (season != null) 'season': season,
        if (episode != null) 'episode': episode,
      };

  factory PodcastFeedEpisode.fromJson(Map<String, dynamic> json) {
    return PodcastFeedEpisode(
      id: json['id'] as String,
      podcastId: json['podcastId'] as String? ?? '',
      title: json['title'] as String? ?? 'Untitled Episode',
      description: json['description'] as String? ?? '',
      pubDate: json['pubDate'] != null
          ? DateTime.tryParse(json['pubDate'] as String) ?? DateTime.now()
          : DateTime.now(),
      duration: (json['duration'] as num?)?.toDouble() ?? 0.0,
      enclosureUrl: json['enclosureUrl'] as String? ?? '',
      enclosureLength: (json['enclosureLength'] as num?)?.toInt() ?? 0,
      enclosureType: json['enclosureType'] as String? ?? 'audio/mpeg',
      coverUrl: json['coverUrl'] as String?,
      season: (json['season'] as num?)?.toInt(),
      episode: (json['episode'] as num?)?.toInt(),
    );
  }

  /// Converts this episode to an Audiobookshelf-compliant episode map.
  Map<String, dynamic> toAbsEpisode(String showId) {
    final cleanDesc = _stripHtml(description);
    return {
      'id': id,
      'libraryItemId': showId,
      'title': title,
      'subtitle': cleanDesc.isNotEmpty
          ? (cleanDesc.length > 200 ? '${cleanDesc.substring(0, 197)}...' : cleanDesc)
          : null,
      'description': cleanDesc,
      'publishedAt': pubDate.millisecondsSinceEpoch,
      'duration': duration,
      'audioFile': {
        'index': 1,
        'metadata': {
          'filename': '$title.mp3',
          'ext': '.mp3',
          'path': enclosureUrl,
        },
        'duration': duration,
        'contentUrl': enclosureUrl,
        'mimeType': enclosureType,
      },
      'audioTrack': {
        'index': 1,
        'startOffset': 0.0,
        'duration': duration,
        'title': title,
        'contentUrl': enclosureUrl,
        'mimeType': enclosureType,
      },
      'enclosureUrl': enclosureUrl,
      'enclosure': {
        'url': enclosureUrl,
        'type': enclosureType,
        'length': enclosureLength,
      },
      if (season != null) 'season': season.toString(),
      if (episode != null) 'episode': episode.toString(),
    };
  }

  static String _stripHtml(String raw) {
    return raw
        .replaceAll(RegExp(r'<[^>]*>|&[^;]+;'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }
}

/// Search result model from Apple Podcasts Search API.
class PodcastSearchResult {
  final int collectionId;
  final String title;
  final String author;
  final String feedUrl;
  final String coverUrl;
  final List<String> genres;
  final int trackCount;

  const PodcastSearchResult({
    required this.collectionId,
    required this.title,
    required this.author,
    required this.feedUrl,
    required this.coverUrl,
    this.genres = const [],
    this.trackCount = 0,
  });

  factory PodcastSearchResult.fromJson(Map<String, dynamic> json) {
    return PodcastSearchResult(
      collectionId: (json['collectionId'] as num?)?.toInt() ?? 0,
      title: json['collectionName'] as String? ?? 'Unknown Podcast',
      author: json['artistName'] as String? ?? 'Unknown Artist',
      feedUrl: json['feedUrl'] as String? ?? '',
      coverUrl: json['artworkUrl600'] as String? ?? json['artworkUrl100'] as String? ?? '',
      genres: (json['genres'] as List<dynamic>?)?.map((e) => e.toString()).toList() ?? const [],
      trackCount: (json['trackCount'] as num?)?.toInt() ?? 0,
    );
  }
}
