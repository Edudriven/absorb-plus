import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:absorb/services/gdrive_api_service.dart';
import 'package:absorb/services/gdrive_metadata_parser.dart';

void main() {
  group('GDriveTrack Sorting & Bhagvad Gita ordering', () {
    test('Correctly sorts Shree Bhagvad Gita 40 tracks based on ID3 tags', () {
      // Simulate the exact Bhagvad Gita track list:
      // Trailer (trk 1), Mahabharata intro (trk 2),
      // 18 English chapters (trk 3..20, filenames Chapter 01..18),
      // Author intro (trk 21),
      // 18 Hindi chapters (trk 22..39/40, filenames Chapter 01..18 (Hindi))
      final rawTracks = <GDriveTrack>[
        GDriveTrack(
          index: 1,
          fileId: 'f_eng_1',
          filename: 'Chapter 01 - English.mp3',
          mimeType: 'audio/mpeg',
          trackNumber: 3,
        ),
        GDriveTrack(
          index: 2,
          fileId: 'f_hin_1',
          filename: 'Chapter 01 - Hindi.mp3',
          mimeType: 'audio/mpeg',
          trackNumber: 22,
        ),
        GDriveTrack(
          index: 3,
          fileId: 'f_trailer',
          filename: 'Trailer.mp3',
          mimeType: 'audio/mpeg',
          trackNumber: 1,
        ),
        GDriveTrack(
          index: 4,
          fileId: 'f_author_intro',
          filename: 'Author Introduction.mp3',
          mimeType: 'audio/mpeg',
          trackNumber: 21,
        ),
        GDriveTrack(
          index: 5,
          fileId: 'f_maha_intro',
          filename: 'Mahabharata Introduction.mp3',
          mimeType: 'audio/mpeg',
          trackNumber: 2,
        ),
        GDriveTrack(
          index: 6,
          fileId: 'f_eng_18',
          filename: 'Chapter 18 - English.mp3',
          mimeType: 'audio/mpeg',
          trackNumber: 20,
        ),
        GDriveTrack(
          index: 7,
          fileId: 'f_hin_18',
          filename: 'Chapter 18 - Hindi.mp3',
          mimeType: 'audio/mpeg',
          trackNumber: 40,
        ),
      ];

      // Sort tracks
      final sorted = List<GDriveTrack>.from(rawTracks)
        ..sort(GDriveApiService.compareTracksForTesting);

      final trackNumbers = sorted.map((t) => t.trackNumber).toList();
      expect(trackNumbers, equals([1, 2, 3, 20, 21, 22, 40]));
      expect(sorted[0].filename, equals('Trailer.mp3'));
      expect(sorted[1].filename, equals('Mahabharata Introduction.mp3'));
      expect(sorted[2].filename, equals('Chapter 01 - English.mp3'));
      expect(sorted[3].filename, equals('Chapter 18 - English.mp3'));
      expect(sorted[4].filename, equals('Author Introduction.mp3'));
      expect(sorted[5].filename, equals('Chapter 01 - Hindi.mp3'));
      expect(sorted[6].filename, equals('Chapter 18 - Hindi.mp3'));
    });

    test('Falls back to filename disc/track when trackNumber is null', () {
      final tracks = <GDriveTrack>[
        GDriveTrack(
          index: 1,
          fileId: '1',
          filename: 'Part 2 - The Next.mp3',
          mimeType: 'audio/mpeg',
        ),
        GDriveTrack(
          index: 2,
          fileId: '2',
          filename: 'Part 1 - The Start.mp3',
          mimeType: 'audio/mpeg',
        ),
        GDriveTrack(
          index: 3,
          fileId: '3',
          filename: 'Part 10 - Later.mp3',
          mimeType: 'audio/mpeg',
        ),
      ];

      tracks.sort(GDriveApiService.compareTracksForTesting);
      expect(tracks[0].filename, equals('Part 1 - The Start.mp3'));
      expect(tracks[1].filename, equals('Part 2 - The Next.mp3'));
      expect(tracks[2].filename, equals('Part 10 - Later.mp3'));
    });

    test('Correctly sorts multi-disc albums by disc number then track number', () {
      final tracks = <GDriveTrack>[
        GDriveTrack(
          index: 1,
          fileId: 'd2_t1',
          filename: 'Disc 2 - 01 - Song.mp3',
          mimeType: 'audio/mpeg',
          discNumber: 2,
          trackNumber: 1,
        ),
        GDriveTrack(
          index: 2,
          fileId: 'd1_t2',
          filename: 'Disc 1 - 02 - Song.mp3',
          mimeType: 'audio/mpeg',
          discNumber: 1,
          trackNumber: 2,
        ),
        GDriveTrack(
          index: 3,
          fileId: 'd1_t1',
          filename: 'Disc 1 - 01 - Song.mp3',
          mimeType: 'audio/mpeg',
          discNumber: 1,
          trackNumber: 1,
        ),
      ];

      tracks.sort(GDriveApiService.compareTracksForTesting);
      expect(tracks[0].fileId, equals('d1_t1'));
      expect(tracks[1].fileId, equals('d1_t2'));
      expect(tracks[2].fileId, equals('d2_t1'));
    });

    test('Chapter titles: metadata title wins directly without cleaning; falls back to raw filename without extension', () {
      final trackWithTag = GDriveTrack(
        index: 1,
        fileId: 't1',
        filename: '01 - File Name On Disk.mp3',
        mimeType: 'audio/mpeg',
        title: 'Title From Metadata Tag (Clean Unmodified)',
      );
      final trackWithoutTag = GDriveTrack(
        index: 2,
        fileId: 't2',
        filename: '02 - File Name On Disk.mp3',
        mimeType: 'audio/mpeg',
      );
      final trackHindi = GDriveTrack(
        index: 3,
        fileId: 't3',
        filename: 'अध्याय 18 भाग 1 उपसंहार - संन्यास की सिद्धि.mp3',
        mimeType: 'audio/mpeg',
      );

      expect(
        GDriveApiService.trackChapterTitleForTesting(trackWithTag, 0),
        equals('Title From Metadata Tag (Clean Unmodified)'),
      );
      expect(
        GDriveApiService.trackChapterTitleForTesting(trackWithoutTag, 1),
        equals('02 - File Name On Disk'),
      );
      expect(
        GDriveApiService.trackChapterTitleForTesting(trackHindi, 2),
        equals('अध्याय 18 भाग 1 उपसंहार - संन्यास की सिद्धि'),
      );
    });

    test('Fingerprint generation is deterministic based on tracks and size', () {
      final book1 = GDriveBook(
        id: 'book_1',
        folderId: 'folder_1',
        title: 'Project Hail Mary',
        author: 'Andy Weir',
        tracks: [
          GDriveTrack(
            index: 1,
            fileId: 'f1',
            filename: 'part1.mp3',
            mimeType: 'audio/mpeg',
            size: 1000000,
          ),
          GDriveTrack(
            index: 2,
            fileId: 'f2',
            filename: 'part2.mp3',
            mimeType: 'audio/mpeg',
            size: 2000000,
          ),
        ],
        addedAt: DateTime(2026, 11, 21),
      );

      final book2 = GDriveBook(
        id: 'book_1_diff_instance',
        folderId: 'folder_1',
        title: 'Project Hail Mary',
        author: 'Andy Weir',
        tracks: [
          GDriveTrack(
            index: 1,
            fileId: 'f1',
            filename: 'part1.mp3',
            mimeType: 'audio/mpeg',
            size: 1000000,
          ),
          GDriveTrack(
            index: 2,
            fileId: 'f2',
            filename: 'part2.mp3',
            mimeType: 'audio/mpeg',
            size: 2000000,
          ),
        ],
        addedAt: DateTime(2026, 11, 21),
      );

      expect(book1.computeFingerprint(), equals(book2.computeFingerprint()));
      expect(book1.computeFingerprint(), equals('2:f1,f2:3000000'));
    });

    test('Local books and Device Only flags are preserved in toAbsItem', () {
      final localBook = GDriveBook(
        id: 'local_book_1',
        folderId: '/storage/emulated/0/Audiobooks',
        title: 'Local SciFi Book',
        author: 'Local Author',
        tracks: [
          GDriveTrack(
            index: 1,
            fileId: 'local_f1',
            filename: 'book.m4b',
            mimeType: 'audio/mp4',
            size: 50000000,
            isLocal: true,
            localPath: '/storage/emulated/0/Audiobooks/book.m4b',
          ),
        ],
        addedAt: DateTime(2026, 11, 21),
        isLocal: true,
        localPath: '/storage/emulated/0/Audiobooks/book.m4b',
        isDeviceOnly: true,
      );

      final absItem = localBook.toAbsItem('local_lib_1');
      expect(absItem['isLocal'], isTrue);
      expect(absItem['isDeviceOnly'], isTrue);
      expect(absItem['localPath'], equals('/storage/emulated/0/Audiobooks/book.m4b'));

      final track = (absItem['media']['tracks'] as List).first as Map<String, dynamic>;
      expect(track['contentUrl'], equals('/storage/emulated/0/Audiobooks/book.m4b'));
    });

    test('Two-Phase EnrichmentProgress provides accurate display labels', () {
      const idle = EnrichmentProgress.idle;
      expect(idle.isActive, isFalse);
      expect(idle.displayLabel, isEmpty);

      const scanning = EnrichmentProgress(isScanning: true, done: 15);
      expect(scanning.isActive, isTrue);
      expect(scanning.displayLabel, equals('Scanning (15)'));

      const stage1 = EnrichmentProgress(isEnriching: true, stage: 'audio', done: 5, total: 20);
      expect(stage1.isActive, isTrue);
      expect(stage1.isMatching, isFalse);
      expect(stage1.displayLabel, equals('Enriching 5/20'));

      const stage2 = EnrichmentProgress(isEnriching: true, stage: 'audible', done: 12, total: 20);
      expect(stage2.isActive, isTrue);
      expect(stage2.isMatching, isTrue);
      expect(stage2.displayLabel, equals('Matching 12/20'));
    });

    test('GDriveBook rootFolderId and editedByUser roundtrip via JSON', () {
      final book = GDriveBook(
        id: 'book_multi_folder_1',
        folderId: 'subfolder_42',
        rootFolderId: 'root_library_folder_99',
        title: 'Multi-folder Audiobook',
        author: 'Folder Author',
        tracks: [
          GDriveTrack(
            index: 1,
            fileId: 'file_1',
            filename: 'track1.mp3',
            mimeType: 'audio/mpeg',
            size: 1000,
          ),
        ],
        addedAt: DateTime(2026, 11, 21),
        editedByUser: true,
      );

      final json = book.toJson();
      expect(json['rootFolderId'], equals('root_library_folder_99'));
      expect(json['editedByUser'], isTrue);

      final reconstructed = GDriveBook.fromJson(json);
      expect(reconstructed.rootFolderId, equals('root_library_folder_99'));
      expect(reconstructed.editedByUser, isTrue);
      expect(reconstructed.title, equals('Multi-folder Audiobook'));
    });

    test('allLibrariesId constant conforms to unified library specification', () {
      expect(GDriveApiService.allLibrariesId, equals('all_libraries'));
    });

    test('Xing/Info header duration correctly reads frames instead of flags offset', () async {
      final tempDir = await Directory.systemTemp.createTemp('mp3_test');
      final tempFile = File('${tempDir.path}/test_xing.mp3');

      final bytes = BytesBuilder();
      bytes.add([0xFF, 0xFB, 0x90, 0x00]);
      bytes.add(List.filled(32, 0)); // side info
      bytes.add([0x58, 0x69, 0x6E, 0x67]); // 'Xing'
      bytes.add([0x00, 0x00, 0x00, 0x0F]); // flags: 15
      bytes.add([0x00, 0x00, 0x1B, 0x58]); // frames: 7000
      bytes.add([0x00, 0x10, 0x00, 0x00]); // bytes: 1048576 (1 MB)
      bytes.add(List.filled(100, 0)); // TOC
      bytes.add([0x00, 0x00, 0x00, 0x50]); // VBR scale
      bytes.add(List.filled(500000, 0xAA));

      await tempFile.writeAsBytes(bytes.toBytes());

      final meta = await GDriveMetadataParser.parseMetadata(fileUrl: tempFile.path);
      expect(meta, isNotNull);
      // Expected duration: 7000 * 1152 / 44100 = 182.857s
      // The previous bug read flags (15) as frames, giving 15 * 1152 / 44100 = 0.3918s
      expect(meta!.duration, greaterThan(180.0));
      expect(meta.duration, lessThan(185.0));

      await tempDir.delete(recursive: true);
    });
  });
}
