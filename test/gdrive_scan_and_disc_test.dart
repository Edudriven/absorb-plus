import 'package:flutter_test/flutter_test.dart';
import 'package:absorb/services/gdrive_api_service.dart';

void main() {
  group('GDrive Disc & Chapter Folder Recognition', () {
    test('matches standard disc, cd, and disk naming patterns', () {
      expect(GDriveApiService.isDiscFolderForTest('CD 1'), isTrue);
      expect(GDriveApiService.isDiscFolderForTest('cd1'), isTrue);
      expect(GDriveApiService.isDiscFolderForTest('CD 01'), isTrue);
      expect(GDriveApiService.isDiscFolderForTest('Disc 1'), isTrue);
      expect(GDriveApiService.isDiscFolderForTest('disc-2'), isTrue);
      expect(GDriveApiService.isDiscFolderForTest('Disc 1 of 2'), isTrue);
      expect(GDriveApiService.isDiscFolderForTest('disk 3'), isTrue);
    });

    test('matches part, vol, volume, pt naming patterns', () {
      expect(GDriveApiService.isDiscFolderForTest('Part 1'), isTrue);
      expect(GDriveApiService.isDiscFolderForTest('part 01'), isTrue);
      expect(GDriveApiService.isDiscFolderForTest('Part 1 of 2'), isTrue);
      expect(GDriveApiService.isDiscFolderForTest('pt 2'), isTrue);
      expect(GDriveApiService.isDiscFolderForTest('vol 1'), isTrue);
      expect(GDriveApiService.isDiscFolderForTest('Volume 2'), isTrue);
      expect(GDriveApiService.isDiscFolderForTest('Part I'), isTrue);
    });

    test('matches chapter naming patterns with numbers, words, and ranges', () {
      expect(GDriveApiService.isDiscFolderForTest('Chapter 1'), isTrue);
      expect(GDriveApiService.isDiscFolderForTest('ch 01'), isTrue);
      expect(GDriveApiService.isDiscFolderForTest('Chapter Two - A Peck of Owls'), isTrue);
      expect(GDriveApiService.isDiscFolderForTest('Chapter Twelve - Professor Umbridge'), isTrue);
      expect(GDriveApiService.isDiscFolderForTest('Chapters 1-10'), isTrue);
      expect(GDriveApiService.isDiscFolderForTest('Chapter 34 - The Flaw in the Plan'), isTrue);
    });

    test('matches side, act, session, and audio container subfolders', () {
      expect(GDriveApiService.isDiscFolderForTest('Side A'), isTrue);
      expect(GDriveApiService.isDiscFolderForTest('Act 1'), isTrue);
      expect(GDriveApiService.isDiscFolderForTest('Session 2'), isTrue);
      expect(GDriveApiService.isDiscFolderForTest('audio'), isTrue);
      expect(GDriveApiService.isDiscFolderForTest('Audio Files'), isTrue);
      expect(GDriveApiService.isDiscFolderForTest('mp3'), isTrue);
      expect(GDriveApiService.isDiscFolderForTest('tracks'), isTrue);
    });

    test('does NOT match book titles, authors, series, or general folders', () {
      expect(GDriveApiService.isDiscFolderForTest('Harry Potter'), isFalse);
      expect(GDriveApiService.isDiscFolderForTest('Harry Potter and the Order of the Phoenix'), isFalse);
      expect(GDriveApiService.isDiscFolderForTest('J.K. Rowling'), isFalse);
      expect(GDriveApiService.isDiscFolderForTest('Premchand'), isFalse);
      expect(GDriveApiService.isDiscFolderForTest('The Lord of the Rings'), isFalse);
      expect(GDriveApiService.isDiscFolderForTest('Fiction'), isFalse);
      expect(GDriveApiService.isDiscFolderForTest('English Audiobooks'), isFalse);
    });
  });

  group('GDrive Fast Resume Book Validation', () {
    test('isValidBookInCache returns false for null, empty titles, or Audiobook placeholders', () {
      expect(GDriveApiService.isValidBookInCache(null), isFalse);

      final emptyTitleBook = GDriveBook(
        id: 'b1',
        folderId: 'f1',
        title: '',
        author: 'Author',
        tracks: [
          GDriveTrack(index: 1, fileId: 'fid1', filename: '1.mp3', mimeType: 'audio/mpeg', size: 1000),
        ],
        addedAt: DateTime.now(),
      );
      expect(GDriveApiService.isValidBookInCache(emptyTitleBook), isFalse);

      final placeholderBook = emptyTitleBook.copyWith(title: 'Audiobook');
      expect(GDriveApiService.isValidBookInCache(placeholderBook), isFalse);
    });

    test('isValidBookInCache returns false if tracks are empty or corrupt', () {
      final noTracksBook = GDriveBook(
        id: 'b2',
        folderId: 'f2',
        title: 'Valid Title',
        author: 'Author',
        tracks: const [],
        addedAt: DateTime.now(),
      );
      expect(GDriveApiService.isValidBookInCache(noTracksBook), isFalse);

      final corruptTracksBook = GDriveBook(
        id: 'b3',
        folderId: 'f3',
        title: 'Valid Title',
        author: 'Author',
        tracks: [
          GDriveTrack(index: 1, fileId: '', filename: '1.mp3', mimeType: 'audio/mpeg', size: 0, duration: 0),
        ],
        addedAt: DateTime.now(),
      );
      expect(GDriveApiService.isValidBookInCache(corruptTracksBook), isFalse);
    });

    test('isValidBookInCache returns true for valid discovered or enriched books', () {
      final validBook = GDriveBook(
        id: 'b4',
        folderId: 'f4',
        title: 'Harry Potter and the Sorcerer Stone',
        author: 'J.K. Rowling',
        tracks: [
          GDriveTrack(index: 1, fileId: 'file_hp_1', filename: 'hp1.m4b', mimeType: 'audio/mp4', size: 50000000),
        ],
        duration: 36000.0,
        addedAt: DateTime.now(),
      );
      expect(GDriveApiService.isValidBookInCache(validBook), isTrue);
    });
  });
}
