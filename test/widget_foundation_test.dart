import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mofu/app/theme.dart';
import 'package:mofu/src/rust/api/player.dart';
import 'package:mofu/widgets/cover_view.dart';
import 'package:mofu/widgets/duration_format.dart';
import 'package:mofu/widgets/playback_mode_button.dart';

void main() {
  group('DurationFormat', () {
    test('formats under one hour', () {
      expect(DurationFormat.fromMilliseconds(65000), '1:05');
    });

    test('formats with hours', () {
      expect(DurationFormat.fromMilliseconds(3661000), '1:01:01');
    });
  });

  group('StrawberryCream theme', () {
    testWidgets('uses Yaru controls with strawberry cream palette', (
      tester,
    ) async {
      final theme = StrawberryCream.theme();
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: const Scaffold(body: Text('Mofu')),
        ),
      );
      expect(find.text('Mofu'), findsOneWidget);
      expect(theme.colorScheme.primary, StrawberryCream.strawberry);
      expect(theme.colorScheme.secondary, StrawberryCream.strawberrySoft);
      expect(theme.scaffoldBackgroundColor, Colors.white);
    });
  });

  group('CoverView', () {
    testWidgets('shows placeholder without cover', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: CoverView(size: 48))),
      );
      expect(find.byIcon(Icons.music_note_rounded), findsOneWidget);
    });
  });

  group('PlaybackModeButton', () {
    testWidgets('opens mode menu', (tester) async {
      PlaybackMode? selected;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PlaybackModeButton(
              mode: PlaybackMode.sequential,
              onChanged: (mode) => selected = mode,
            ),
          ),
        ),
      );
      await tester.tap(find.byTooltip('顺序播放'));
      await tester.pumpAndSettle();
      expect(find.text('随机播放'), findsOneWidget);
      await tester.tap(find.text('随机播放'));
      await tester.pumpAndSettle();
      expect(selected, PlaybackMode.shuffle);
    });
  });
}
