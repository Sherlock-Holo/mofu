import 'package:flutter_test/flutter_test.dart';
import 'package:mofu/features/home/song_search.dart';
import 'package:mofu/src/rust/api/collection.dart';
import 'package:mofu/src/rust/api/player.dart';

Song _song({required String title, String? artist, String? album}) {
  return Song(
    path: '/music/$title.mp3',
    durationMs: BigInt.from(1000),
    displayTitle: title,
    metadata: TrackMetadata(
      title: title,
      artist: artist,
      album: album,
      lyrics: const [],
    ),
  );
}

void main() {
  final song = _song(title: 'wonderful u', artist: 'AGA', album: 'Ginadoll');

  test('title match ignores case and surrounding whitespace', () {
    expect(
      const SongQuery(
        field: SongSearchField.title,
        text: 'Wonderful',
      ).matches(song),
      isTrue,
    );
    expect(
      const SongQuery(
        field: SongSearchField.title,
        text: '  WONDERFUL  ',
      ).matches(song),
      isTrue,
    );
  });

  test('blank query matches every song', () {
    expect(
      const SongQuery(field: SongSearchField.album, text: '   ').matches(song),
      isTrue,
    );
  });

  test('empty album and artist do not match a placeholder or a letter', () {
    final bare = _song(title: '天ノ弱', album: '  ');

    expect(
      const SongQuery(field: SongSearchField.album, text: '—').matches(bare),
      isFalse,
    );
    expect(
      const SongQuery(field: SongSearchField.artist, text: 'a').matches(bare),
      isFalse,
    );
    expect(
      const SongQuery(field: SongSearchField.title, text: '天ノ').matches(bare),
      isTrue,
    );
  });

  test('changing the field changes which text is compared', () {
    expect(
      const SongQuery(field: SongSearchField.title, text: 'gina').matches(song),
      isFalse,
    );
    expect(
      const SongQuery(field: SongSearchField.album, text: 'gina').matches(song),
      isTrue,
    );
    expect(
      const SongQuery(field: SongSearchField.artist, text: 'aga').matches(song),
      isTrue,
    );
    expect(
      const SongQuery(field: SongSearchField.album, text: 'aga').matches(song),
      isFalse,
    );
  });
}
