import 'package:mofu/src/rust/api/collection.dart';

/// 列表搜索匹配的列。
enum SongSearchField {
  /// 歌曲名，与表格中的 [Song.displayTitle] 一致。
  title,

  /// 专辑名。空专辑不匹配任何非空查询。
  album,

  /// 歌手名。空歌手不匹配任何非空查询。
  artist,
}

/// 对已经在 Flutter 侧的 [Song] 做一次浏览过滤。
///
/// 不访问曲库。空白查询匹配每一首，调用方因此保持原顺序。
class SongQuery {
  /// [text] 保留用户输入的原文，比较时再去掉首尾空白。
  const SongQuery({required this.field, required this.text});

  /// 匹配哪一列。
  final SongSearchField field;

  /// 用户输入的原文。
  final String text;

  /// 空白查询返回 true。空标签在非空查询下返回 false。
  bool matches(Song song) {
    final needle = text.trim().toLowerCase();
    if (needle.isEmpty) {
      return true;
    }
    final haystack = _comparable(song);
    if (haystack == null) {
      return false;
    }
    return haystack.contains(needle);
  }

  String? _comparable(Song song) {
    final raw = switch (field) {
      SongSearchField.title => song.displayTitle,
      SongSearchField.album => song.metadata.album,
      SongSearchField.artist => song.metadata.artist,
    };
    final trimmed = raw?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      return null;
    }
    return trimmed.toLowerCase();
  }
}
