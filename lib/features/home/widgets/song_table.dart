import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:go_router/go_router.dart';
import 'package:mofu/app/theme.dart';
import 'package:mofu/collection/collection_controller.dart';
import 'package:mofu/features/home/song_search.dart';
import 'package:mofu/player/player_controller.dart';
import 'package:mofu/src/rust/api/collection.dart';
import 'package:mofu/widgets/cover_view.dart';
import 'package:mofu/widgets/duration_format.dart';
import 'package:provider/provider.dart';

/// 可滚动表格化歌曲列表。
class SongTable extends StatelessWidget {
  const SongTable({
    super.key,
    required this.query,
    required this.searchOpen,
    required this.searchController,
    required this.searchFocusNode,
    required this.onSearchChanged,
    required this.onSearchFieldChanged,
    required this.onSearchClose,
    required this.onSearchClear,
  });

  /// 已经防抖、且仅在搜索展开时带上原文的查询。
  final SongQuery query;

  final bool searchOpen;
  final TextEditingController searchController;
  final FocusNode searchFocusNode;
  final ValueChanged<String> onSearchChanged;
  final ValueChanged<SongSearchField> onSearchFieldChanged;
  final VoidCallback onSearchClose;
  final VoidCallback onSearchClear;

  @override
  Widget build(BuildContext context) {
    final collection = context.watch<CollectionController>();
    // 只订阅高亮相关字段；进度 tick 不应整表重建。
    final playingPath = context.select<PlayerController, String?>(
      (player) => player.currentPath,
    );
    final player = context.read<PlayerController>();
    final playlist = collection.selectedPlaylist;
    final songs = playlist?.songs ?? const <Song>[];

    if (playlist == null) {
      return const Center(child: Text('选择或导入一个播放列表'));
    }

    if (songs.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.music_off_rounded,
              size: 42,
              color: StrawberryCream.wine.withValues(alpha: 0.35),
            ),
            const SizedBox(height: 12),
            Text('这个列表还没有歌曲', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(
              playlist.kind == PlaylistKind.directory
                  ? '试试刷新目录，或换一个音乐文件夹'
                  : '添加音乐文件，或从其他列表导入',
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            const SizedBox(height: 16),
            if (playlist.kind == PlaylistKind.virtual)
              FilledButton.icon(
                onPressed: collection.loading
                    ? null
                    : collection.pickAndAddFiles,
                icon: const Icon(Icons.library_add_rounded),
                label: const Text('添加音乐文件'),
              )
            else
              FilledButton.icon(
                onPressed: collection.loading
                    ? null
                    : () => collection.refresh(playlist.id),
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('刷新目录'),
              ),
          ],
        ),
      );
    }

    final selectedPlaylist = playlist;
    final visible = <({int index, Song song})>[
      for (var i = 0; i < songs.length; i++)
        if (query.matches(songs[i])) (index: i, song: songs[i]),
    ];

    _SongRow buildRow(int index, Song song) {
      final playing = playingPath == song.path;
      return _SongRow(
        key: ValueKey(song.path),
        index: index,
        song: song,
        playing: playing,
        onPlay: () {
          unawaited(
            player.playIndex(playlistId: selectedPlaylist.id, path: song.path),
          );
        },
        onEnqueueNext: () => player.enqueueNext(song.path),
        onDownloadLyrics: () {
          unawaited(player.lyricsSearch(song.path));
        },
        onOpenNowPlaying: () {
          if (!playing) {
            unawaited(
              player.playIndex(
                playlistId: selectedPlaylist.id,
                path: song.path,
              ),
            );
          }
          context.go('/now-playing');
        },
      );
    }

    return Column(
      children: [
        _SongSearchBar(
          open: searchOpen,
          field: query.field,
          controller: searchController,
          focusNode: searchFocusNode,
          onChanged: onSearchChanged,
          onFieldChanged: onSearchFieldChanged,
          onClose: onSearchClose,
          onClear: onSearchClear,
        ),
        const _TableHeader(),
        if (visible.isEmpty)
          const Expanded(child: Center(child: Text('没有匹配的歌曲')))
        else
          Expanded(
            child: _FastScrollSongList(
              itemCount: visible.length,
              itemBuilder: (_, index) {
                final entry = visible[index];
                return buildRow(entry.index, entry.song);
              },
            ),
          ),
      ],
    );
  }
}

class _SongSearchBar extends StatelessWidget {
  const _SongSearchBar({
    required this.open,
    required this.field,
    required this.controller,
    required this.focusNode,
    required this.onChanged,
    required this.onFieldChanged,
    required this.onClose,
    required this.onClear,
  });

  final bool open;
  final SongSearchField field;
  final TextEditingController controller;
  final FocusNode focusNode;
  final ValueChanged<String> onChanged;
  final ValueChanged<SongSearchField> onFieldChanged;
  final VoidCallback onClose;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final reduced = MediaQuery.disableAnimationsOf(context);
    final duration = reduced
        ? Duration.zero
        : const Duration(milliseconds: 240);
    return ClipRect(
      child: AnimatedAlign(
        key: const ValueKey('playlist-search-reveal'),
        duration: duration,
        curve: Curves.easeOutCubic,
        alignment: Alignment.topCenter,
        heightFactor: open ? 1 : 0,
        child: AnimatedOpacity(
          duration: duration,
          curve: Curves.easeOutCubic,
          opacity: open ? 1 : 0,
          child: ExcludeFocus(
            excluding: !open,
            child: IgnorePointer(
              ignoring: !open,
              child: ExcludeSemantics(
                excluding: !open,
                child: _SongSearchFields(
                  field: field,
                  controller: controller,
                  focusNode: focusNode,
                  onChanged: onChanged,
                  onFieldChanged: onFieldChanged,
                  onClose: onClose,
                  onClear: onClear,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SongSearchFields extends StatelessWidget {
  const _SongSearchFields({
    required this.field,
    required this.controller,
    required this.focusNode,
    required this.onChanged,
    required this.onFieldChanged,
    required this.onClose,
    required this.onClear,
  });

  final SongSearchField field;
  final TextEditingController controller;
  final FocusNode focusNode;
  final ValueChanged<String> onChanged;
  final ValueChanged<SongSearchField> onFieldChanged;
  final VoidCallback onClose;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final hint = switch (field) {
      SongSearchField.title => '搜索歌曲',
      SongSearchField.album => '搜索专辑',
      SongSearchField.artist => '搜索歌手',
    };
    return CallbackShortcuts(
      bindings: {SingleActivator(LogicalKeyboardKey.escape): onClose},
      child: Padding(
        padding: const EdgeInsets.fromLTRB(28, 4, 28, 8),
        child: Row(
          children: [
            SegmentedButton<SongSearchField>(
              showSelectedIcon: false,
              style: SegmentedButton.styleFrom(
                visualDensity: VisualDensity.compact,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                backgroundColor: StrawberryCream.creamDeep,
                foregroundColor: StrawberryCream.wine,
                selectedForegroundColor: Colors.white,
                selectedBackgroundColor: StrawberryCream.strawberry,
                side: const BorderSide(color: StrawberryCream.strawberrySoft),
                textStyle: Theme.of(context).textTheme.labelLarge,
              ),
              segments: const [
                ButtonSegment(value: SongSearchField.title, label: Text('歌曲')),
                ButtonSegment(value: SongSearchField.album, label: Text('专辑')),
                ButtonSegment(value: SongSearchField.artist, label: Text('歌手')),
              ],
              selected: {field},
              onSelectionChanged: (selection) =>
                  onFieldChanged(selection.single),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: ListenableBuilder(
                listenable: controller,
                builder: (context, _) {
                  final hasText = controller.text.isNotEmpty;
                  const border = OutlineInputBorder(
                    borderRadius: BorderRadius.all(
                      Radius.circular(StrawberryCream.radiusSm),
                    ),
                    borderSide: BorderSide.none,
                  );
                  return TextField(
                    key: const ValueKey('playlist-search-field'),
                    controller: controller,
                    focusNode: focusNode,
                    onChanged: onChanged,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: StrawberryCream.wine,
                    ),
                    cursorColor: StrawberryCream.strawberry,
                    decoration: InputDecoration(
                      isDense: true,
                      filled: true,
                      fillColor: StrawberryCream.creamDeep,
                      hintText: hint,
                      hintStyle: Theme.of(context).textTheme.bodyMedium,
                      prefixIcon: const Icon(Icons.search_rounded, size: 18),
                      prefixIconColor: StrawberryCream.wineMuted,
                      suffixIcon: hasText
                          ? IconButton(
                              key: const ValueKey('playlist-search-clear'),
                              tooltip: '清除',
                              onPressed: onClear,
                              icon: const Icon(Icons.close_rounded, size: 18),
                            )
                          : null,
                      border: border,
                      enabledBorder: border,
                      focusedBorder: border,
                      disabledBorder: border,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FastScrollSongList extends StatefulWidget {
  const _FastScrollSongList({
    required this.itemCount,
    required this.itemBuilder,
  });

  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;

  @override
  State<_FastScrollSongList> createState() => _FastScrollSongListState();
}

class _FastScrollSongListState extends State<_FastScrollSongList> {
  bool _isDragging = false;

  @override
  Widget build(BuildContext context) {
    return NotificationListener<ScrollNotification>(
      onNotification: _handleScrollNotification,
      child: ExcludeSemantics(
        excluding: _isDragging,
        child: ListView.builder(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          // 每行高度为上下 padding 16 加封面高度 40。
          itemExtent: 56,
          itemCount: widget.itemCount,
          itemBuilder: widget.itemBuilder,
        ),
      ),
    );
  }

  bool _handleScrollNotification(ScrollNotification notification) {
    final isDragging = switch (notification) {
      ScrollStartNotification(:final dragDetails) => dragDetails != null,
      ScrollUpdateNotification(:final dragDetails) =>
        dragDetails != null ? true : _isDragging,
      ScrollEndNotification() => false,
      _ => _isDragging,
    };
    if (isDragging != _isDragging) {
      setState(() => _isDragging = isDragging);
    }
    return false;
  }
}

class _TableHeader extends StatelessWidget {
  const _TableHeader();

  @override
  Widget build(BuildContext context) {
    final style = Theme.of(
      context,
    ).textTheme.labelLarge?.copyWith(color: StrawberryCream.wineMuted);
    return Padding(
      padding: const EdgeInsets.fromLTRB(28, 8, 28, 4),
      child: Row(
        children: [
          SizedBox(width: 36, child: Text('#', style: style)),
          const SizedBox(width: 52),
          Expanded(flex: 3, child: Text('歌曲', style: style)),
          Expanded(flex: 2, child: Text('专辑', style: style)),
          Expanded(flex: 2, child: Text('歌手', style: style)),
          SizedBox(
            width: 64,
            child: Text('时长', style: style, textAlign: TextAlign.end),
          ),
        ],
      ),
    );
  }
}

class _SongRow extends StatefulWidget {
  const _SongRow({
    super.key,
    required this.index,
    required this.song,
    required this.playing,
    required this.onPlay,
    required this.onEnqueueNext,
    required this.onDownloadLyrics,
    required this.onOpenNowPlaying,
  });

  final int index;
  final Song song;
  final bool playing;
  final VoidCallback onPlay;
  final VoidCallback onEnqueueNext;
  final VoidCallback onDownloadLyrics;
  final VoidCallback onOpenNowPlaying;

  @override
  State<_SongRow> createState() => _SongRowState();
}

class _SongRowState extends State<_SongRow> {
  var _hovered = false;

  @override
  Widget build(BuildContext context) {
    final meta = widget.song.metadata;
    final title = widget.song.displayTitle;
    final album = meta.album?.trim().isNotEmpty == true ? meta.album! : '—';
    final artist = meta.artist?.trim().isNotEmpty == true ? meta.artist! : '—';

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Material(
        color: widget.playing
            ? StrawberryCream.strawberry.withValues(alpha: 0.12)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(StrawberryCream.radiusSm),
        child: Row(
          children: [
            Expanded(
              child: InkWell(
                borderRadius: BorderRadius.circular(StrawberryCream.radiusSm),
                onTap: widget.onPlay,
                onDoubleTap: widget.onOpenNowPlaying,
                onSecondaryTapDown: (details) =>
                    _showContextMenu(context, details.globalPosition),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 36,
                        child: widget.playing
                            ? const Align(
                                alignment: Alignment.centerLeft,
                                child: Icon(
                                  Icons.graphic_eq_rounded,
                                  size: 18,
                                  color: StrawberryCream.strawberry,
                                ),
                              )
                            : Text(
                                '${widget.index + 1}',
                                style: Theme.of(context).textTheme.bodyMedium,
                              ),
                      ),
                      GestureDetector(
                        onTap: widget.onOpenNowPlaying,
                        child: CoverView(cover: meta.cover, size: 40),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        flex: 3,
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleMedium
                              ?.copyWith(
                                color: widget.playing
                                    ? StrawberryCream.strawberry
                                    : StrawberryCream.wine,
                              ),
                        ),
                      ),
                      Expanded(
                        flex: 2,
                        child: Text(
                          album,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodyMedium,
                        ),
                      ),
                      Expanded(
                        flex: 2,
                        child: Text(
                          artist,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodyMedium,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (_hovered)
              IconButton(
                key: ValueKey('download-lyrics-${widget.song.path}'),
                tooltip: '下载歌词',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(
                  width: 32,
                  height: 32,
                ),
                icon: const Icon(Icons.lyrics_outlined, size: 18),
                onPressed: widget.onDownloadLyrics,
              ),
            SizedBox(
              width: 64,
              child: Padding(
                padding: const EdgeInsets.only(right: 12),
                child: Text(
                  DurationFormat.fromMs(widget.song.durationMs),
                  textAlign: TextAlign.end,
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 右键时在指针位置弹出操作菜单；选中后由回调驱动播放控制。
  Future<void> _showContextMenu(BuildContext context, Offset position) async {
    final overlay =
        Overlay.of(context).context.findRenderObject()! as RenderBox;
    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        position.dx,
        position.dy,
        overlay.size.width - position.dx,
        overlay.size.height - position.dy,
      ),
      items: const [
        PopupMenuItem(value: 'next', child: Text('下一首播放')),
        PopupMenuItem(value: 'lyrics', child: Text('下载歌词')),
      ],
    );
    if (action == 'next') {
      widget.onEnqueueNext();
    } else if (action == 'lyrics') {
      widget.onDownloadLyrics();
    }
  }
}
