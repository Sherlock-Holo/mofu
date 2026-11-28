import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:mofu/features/home/song_search.dart';
import 'package:mofu/features/home/widgets/current_track_header.dart';
import 'package:mofu/features/home/widgets/song_table.dart';

/// 当前播放列表的浏览区：摘要、搜索和曲目表。
///
/// 搜索只过滤已经在内存里的曲目，不改曲库和播放队列。
class PlaylistBrowser extends StatefulWidget {
  const PlaylistBrowser({super.key, required this.playlistId});

  /// 用来在切换列表时丢掉上一个列表的搜索。
  final BigInt? playlistId;

  /// 非空查询应用到曲目表之前的等待。清空和切换字段不等待。
  static const debounce = Duration(milliseconds: 250);

  @override
  State<PlaylistBrowser> createState() => _PlaylistBrowserState();
}

class _PlaylistBrowserState extends State<PlaylistBrowser> {
  final _controller = TextEditingController();
  final _focusNode = FocusNode();
  var _open = false;
  var _field = SongSearchField.title;
  var _appliedText = '';
  Timer? _debounceTimer;

  @override
  void didUpdateWidget(PlaylistBrowser oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.playlistId == oldWidget.playlistId) {
      return;
    }
    _debounceTimer?.cancel();
    _open = false;
    _field = SongSearchField.title;
    _appliedText = '';
    // 推迟清空，避免在子树更新过程中同步通知输入框。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      _focusNode.unfocus();
      if (_controller.text.isEmpty) {
        return;
      }
      _controller.clear();
    });
  }

  @override
  void dispose() {
    _debounceTimer?.cancel();
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _toggle() {
    final opening = !_open;
    _debounceTimer?.cancel();
    setState(() {
      _open = opening;
      if (opening) {
        _appliedText = _controller.text;
      }
    });
    if (opening) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _open) {
          _focusNode.requestFocus();
        }
      });
    } else {
      _focusNode.unfocus();
    }
  }

  /// 非空输入在 [PlaylistBrowser.debounce] 之后才应用到列表。
  /// 清空立刻恢复，避免删光之后还要再等一轮。
  void _onTextChanged(String value) {
    _debounceTimer?.cancel();
    if (value.trim().isEmpty) {
      setState(() => _appliedText = '');
      return;
    }
    _debounceTimer = Timer(PlaylistBrowser.debounce, () {
      if (!mounted) {
        return;
      }
      setState(() => _appliedText = _controller.text);
    });
  }

  void _onFieldChanged(SongSearchField field) {
    if (field == _field) {
      return;
    }
    _debounceTimer?.cancel();
    setState(() {
      _field = field;
      _appliedText = _controller.text;
    });
  }

  void _close() {
    if (!_open) {
      return;
    }
    _debounceTimer?.cancel();
    setState(() => _open = false);
    _focusNode.unfocus();
  }

  void _clear() {
    _debounceTimer?.cancel();
    _controller.clear();
    setState(() => _appliedText = '');
    _focusNode.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final query = SongQuery(field: _field, text: _open ? _appliedText : '');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        CurrentTrackHeader(searchOpen: _open, onToggleSearch: _toggle),
        Expanded(
          child: SongTable(
            query: query,
            searchOpen: _open,
            searchController: _controller,
            searchFocusNode: _focusNode,
            onSearchChanged: _onTextChanged,
            onSearchFieldChanged: _onFieldChanged,
            onSearchClose: _close,
            onSearchClear: _clear,
          ),
        ),
      ],
    );
  }
}
