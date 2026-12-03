import 'package:flutter_test/flutter_test.dart';
import 'package:absorb/models/podcast_models.dart';
import 'package:absorb/services/podcast_feed_service.dart';
import 'package:xml/xml.dart';

void main() {
  group('PodcastFeed Models & ABS Mappings', () {
    test('PodcastFeedShow & Episode JSON serialization roundtrip', () {
      final now = DateTime(2026, 11, 21, 12, 0, 0);
      final episode = PodcastFeedEpisode(
        id: 'ep_1',
        podcastId: 'pod_1',
        title: 'Episode 1: The Beginning',
        description: '<p>Welcome to <b>episode 1</b>!</p>',
        pubDate: now,
        duration: 3600.0,
        enclosureUrl: 'https://example.com/ep1.mp3',
        enclosureLength: 1234567,
        enclosureType: 'audio/mpeg',
        coverUrl: 'https://example.com/ep1_cover.jpg',
        season: 1,
        episode: 1,
      );

      final show = PodcastFeedShow(
        id: 'pod_1',
        title: 'Tech Talks',
        author: 'Jane Doe',
        description: 'A podcast about technology.',
        coverUrl: 'https://example.com/cover.jpg',
        feedUrl: 'https://example.com/feed.xml',
        genres: ['Technology', 'Software'],
        subscribedAt: now,
        episodes: [episode],
      );

      final json = show.toJson();
      final reconstituted = PodcastFeedShow.fromJson(json);

      expect(reconstituted.id, 'pod_1');
      expect(reconstituted.title, 'Tech Talks');
      expect(reconstituted.author, 'Jane Doe');
      expect(reconstituted.description, 'A podcast about technology.');
      expect(reconstituted.coverUrl, 'https://example.com/cover.jpg');
      expect(reconstituted.feedUrl, 'https://example.com/feed.xml');
      expect(reconstituted.genres, ['Technology', 'Software']);
      expect(reconstituted.episodes.length, 1);

      final ep = reconstituted.episodes.first;
      expect(ep.id, 'ep_1');
      expect(ep.podcastId, 'pod_1');
      expect(ep.title, 'Episode 1: The Beginning');
      expect(ep.duration, 3600.0);
      expect(ep.enclosureUrl, 'https://example.com/ep1.mp3');
      expect(ep.season, 1);
      expect(ep.episode, 1);
    });

    test('toAbsItem and toAbsEpisode conform to Audiobookshelf specifications', () {
      final now = DateTime(2026, 11, 21, 12, 0, 0);
      final episode = PodcastFeedEpisode(
        id: 'ep_1',
        podcastId: 'pod_1',
        title: 'Episode 1',
        description: '<p>HTML <i>description</i> with tags</p>',
        pubDate: now,
        duration: 1800.0,
        enclosureUrl: 'https://example.com/ep1.mp3',
        enclosureType: 'audio/mpeg',
      );

      final show = PodcastFeedShow(
        id: 'pod_1',
        title: 'Daily News',
        author: 'News Team',
        description: 'Daily news briefing',
        coverUrl: 'https://example.com/daily.jpg',
        feedUrl: 'https://example.com/rss',
        subscribedAt: now,
        episodes: [episode],
      );

      final absShow = show.toAbsItem('podcast_lib_web');
      expect(absShow['id'], 'pod_1');
      expect(absShow['libraryId'], 'podcast_lib_web');
      expect(absShow['mediaType'], 'podcast');

      final media = absShow['media'] as Map<String, dynamic>;
      expect(media['numEpisodes'], 1);
      expect(media['coverPath'], 'https://example.com/daily.jpg');

      final metadata = media['metadata'] as Map<String, dynamic>;
      expect(metadata['title'], 'Daily News');
      expect(metadata['author'], 'News Team');

      final absEpisodes = media['episodes'] as List<dynamic>;
      expect(absEpisodes.length, 1);

      final absEp = absEpisodes.first as Map<String, dynamic>;
      expect(absEp['id'], 'ep_1');
      expect(absEp['libraryItemId'], 'pod_1');
      expect(absEp['title'], 'Episode 1');
      expect(absEp['description'], 'HTML description with tags');
      expect(absEp['audioFile']['contentUrl'], 'https://example.com/ep1.mp3');
      expect(absEp['audioTrack']['contentUrl'], 'https://example.com/ep1.mp3');
      expect(absEp['enclosureUrl'], 'https://example.com/ep1.mp3');
      expect(absEp['enclosure']['url'], 'https://example.com/ep1.mp3');
    });

    test('RSS XML Parsing handles channels, items, and iTunes tags', () {
      const sampleRss = '''<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
  <channel>
    <title>Sample Podcast</title>
    <itunes:author>Podcast Host</itunes:author>
    <description>A test RSS feed.</description>
    <itunes:image href="https://example.com/itunes_cover.jpg"/>
    <itunes:category text="Technology"/>
    <item>
      <title>Episode 100</title>
      <description>&lt;p&gt;Century episode!&lt;/p&gt;</description>
      <pubDate>Fri, 20 Nov 2026 15:00:00 GMT</pubDate>
      <itunes:duration>01:15:30</itunes:duration>
      <enclosure url="https://cdn.example.com/ep100.mp3" length="50000000" type="audio/mpeg"/>
      <guid isPermaLink="false">guid-ep-100</guid>
    </item>
  </channel>
</rss>''';

      final doc = XmlDocument.parse(sampleRss);
      final channel = doc.findAllElements('channel').first;

      final title = channel.findElements('title').first.innerText;
      final author = channel.findElements('itunes:author').first.innerText;
      final cover = channel.findElements('itunes:image').first.getAttribute('href');

      expect(title, 'Sample Podcast');
      expect(author, 'Podcast Host');
      expect(cover, 'https://example.com/itunes_cover.jpg');

      final item = channel.findElements('item').first;
      final epTitle = item.findElements('title').first.innerText;
      final encUrl = item.findElements('enclosure').first.getAttribute('url');
      final durationStr = item.findElements('itunes:duration').first.innerText;

      expect(epTitle, 'Episode 100');
      expect(encUrl, 'https://cdn.example.com/ep100.mp3');

      // Check duration calculation (01:15:30 = 1*3600 + 15*60 + 30 = 4530)
      final parts = durationStr.split(':').map((p) => double.parse(p)).toList();
      final totalSeconds = parts[0] * 3600 + parts[1] * 60 + parts[2];
      expect(totalSeconds, 4530.0);
    });

    test('deterministicShowUuid produces 36-char UUID format', () {
      final uuid1 = PodcastFeedService.deterministicShowUuid('https://example.com/feed.xml');
      final uuid2 = PodcastFeedService.deterministicShowUuid('https://example.com/feed.xml');
      final uuid3 = PodcastFeedService.deterministicShowUuid('https://example.com/other.xml');

      expect(uuid1.length, 36);
      expect(uuid1, uuid2);
      expect(uuid1, isNot(uuid3));
      expect(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$').hasMatch(uuid1), isTrue);
    });

    test('fixMojibake restores UTF-8 Devanagari Hindi text from Latin-1 decode', () {
      // Sample mojibake: UTF-8 encoded Devanagari decoded as Latin-1
      const sampleMojibake = 'à¤¤à¥€à¤¨ à¤¤à¤¾à¤²';
      final restored = PodcastFeedService.fixMojibake(sampleMojibake);
      expect(restored, 'तीन ताल');

      // Clean ASCII string should be unaffected
      expect(PodcastFeedService.fixMojibake('The Daily'), 'The Daily');
    });
  });
}
