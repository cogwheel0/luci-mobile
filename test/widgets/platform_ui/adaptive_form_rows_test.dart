import 'dart:ui' show SemanticsAction;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luci_mobile/widgets/platform_ui/platform_ui.dart';
import 'package:material_ui/material_ui.dart';

Future<void> _pump(WidgetTester tester, Widget child) => tester.pumpWidget(
  MaterialApp(
    home: Scaffold(
      body: ListView(padding: const EdgeInsets.all(16), children: [child]),
    ),
  ),
);

void main() {
  tearDown(PlatformUiCapabilities.resetDebugOverrides);

  group('Android', () {
    setUp(
      () =>
          PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android,
    );

    testWidgets('a text field is the Material field the forms used', (
      tester,
    ) async {
      final typed = <String>[];
      final suffix = IconButton(onPressed: () {}, icon: const Icon(Icons.add));
      await _pump(
        tester,
        AdaptiveFormTextField(
          label: 'Source address',
          placeholder: '203.0.113.0/24',
          helper: 'Optional',
          helperMaxLines: 2,
          error: 'Not an address',
          suffix: suffix,
          keyboardType: TextInputType.text,
          onChanged: typed.add,
        ),
      );

      final field = tester.widget<TextField>(find.byType(TextField));
      final decoration = field.decoration!;
      expect(decoration.labelText, 'Source address');
      expect(decoration.hintText, '203.0.113.0/24');
      expect(decoration.helperText, 'Optional');
      expect(decoration.helperMaxLines, 2);
      expect(decoration.errorText, 'Not an address');
      expect(decoration.suffixIcon, same(suffix));
      expect(field.keyboardType, TextInputType.text);
      await tester.enterText(find.byType(TextField), '10.0.0.1');
      expect(typed, ['10.0.0.1']);
    });

    testWidgets('a picker is the Material dropdown, showing the hint for a '
        'value it does not list', (tester) async {
      final chosen = <String?>[];
      await _pump(
        tester,
        AdaptiveFormPicker<String>(
          label: 'Protocol',
          value: 'all',
          hint: 'Automatic',
          choices: const [
            AdaptiveFormChoice('tcp', 'TCP'),
            AdaptiveFormChoice('udp', 'UDP'),
          ],
          onChanged: chosen.add,
        ),
      );

      expect(find.byType(DropdownButtonFormField<String>), findsOneWidget);
      expect(find.text('Protocol'), findsOneWidget);
      expect(find.text('Automatic'), findsOneWidget);
      await tester.tap(find.text('Automatic'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('UDP').last);
      await tester.pumpAndSettle();
      expect(chosen, ['udp']);
    });

    testWidgets('a section is a column of its rows, the gap apart, with no '
        'header or footer; a pair is one line', (tester) async {
      await _pump(
        tester,
        const AdaptiveFormSection(
          header: 'Header',
          footer: 'Footer',
          children: [
            AdaptiveFormTextField(label: 'Name'),
            AdaptiveFormPair(
              first: AdaptiveFormTextField(label: 'From'),
              second: AdaptiveFormTextField(label: 'To'),
            ),
          ],
        ),
      );

      expect(find.text('HEADER'), findsNothing);
      expect(find.text('Header'), findsNothing);
      expect(find.text('Footer'), findsNothing);
      final name = tester.getRect(find.byType(TextField).at(0));
      final from = tester.getRect(find.byType(TextField).at(1));
      final to = tester.getRect(find.byType(TextField).at(2));
      expect(from.top - name.bottom, 16);
      expect(from.top, to.top);
      expect(to.left - from.right, 16);
    });

    testWidgets('a form puts the gap between its sections', (tester) async {
      await _pump(
        tester,
        const AdaptiveForm(
          sections: [
            AdaptiveFormSection(children: [AdaptiveFormTextField(label: 'A')]),
            AdaptiveFormSection(children: [AdaptiveFormTextField(label: 'B')]),
          ],
        ),
      );

      final a = tester.getRect(find.byType(TextField).at(0));
      final b = tester.getRect(find.byType(TextField).at(1));
      expect(b.top - a.bottom, 16);
    });
  });

  group('Android options', () {
    setUp(
      () =>
          PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android,
    );

    testWidgets('a value row\'s long label wraps on a narrow screen with '
        'large text, its value still beside it', (tester) async {
      tester.view
        ..physicalSize = const Size(320, 640)
        ..devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

      await _pump(
        tester,
        const AdaptiveFormValueRow(
          label: 'Verschlüsselungsverfahren des Netzwerks',
          value: 'WPA2',
        ),
      );

      expect(tester.takeException(), isNull);
      final value = tester.getRect(find.text('WPA2'));
      expect(value.width, greaterThan(0));
      expect(value.right, lessThanOrEqualTo(320));
    });

    testWidgets('a text field keeps its Material look, its own label and '
        'error on top', (tester) async {
      await _pump(
        tester,
        const AdaptiveFormTextField(
          label: 'New password',
          error: 'Too short',
          materialDecoration: InputDecoration(
            border: OutlineInputBorder(),
            labelText: 'ignored',
          ),
        ),
      );

      final decoration = tester
          .widget<TextField>(find.byType(TextField))
          .decoration!;
      expect(decoration.border, isA<OutlineInputBorder>());
      expect(decoration.labelText, 'New password');
      expect(decoration.errorText, 'Too short');
    });

    testWidgets('a switch row is the switch tile, or the checkbox tile when '
        'asked, its description under its title', (tester) async {
      final changes = <bool>[];
      for (final checkbox in [false, true]) {
        await _pump(
          tester,
          AdaptiveFormSwitch(
            label: 'Hidden',
            description: 'Not broadcast',
            value: false,
            onChanged: changes.add,
            materialCheckbox: checkbox,
          ),
        );

        expect(find.byType(SwitchListTile), checkbox ? findsNothing : findsOne);
        expect(
          find.byType(CheckboxListTile),
          checkbox ? findsOne : findsNothing,
        );
        expect(find.text('Not broadcast'), findsOneWidget);
        await tester.tap(find.text('Hidden'));
        await tester.pump();
      }
      expect(changes, [true, true]);
    });

    for (final (outlined, obscured, icon) in [
      (false, true, Icons.visibility),
      (false, false, Icons.visibility_off),
      (true, true, Icons.visibility_outlined),
      (true, false, Icons.visibility_off_outlined),
    ]) {
      testWidgets('the ${outlined ? 'outlined ' : ''}show-password button '
          'while ${obscured ? 'hidden' : 'shown'}', (tester) async {
        var taps = 0;
        await _pump(
          tester,
          AdaptiveObscureToggle(
            obscured: obscured,
            materialOutlined: outlined,
            semanticLabel: obscured ? 'Show password' : 'Hide password',
            onPressed: () => taps++,
          ),
        );

        expect(find.byIcon(icon), findsOneWidget);
        await tester.tap(
          find.byTooltip(obscured ? 'Show password' : 'Hide password'),
        );
        expect(taps, 1);
      });
    }
  });

  group('before iOS 26', () {
    setUp(() {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
    });

    testWidgets('a section is one surface of rows, its header above and its '
        'rows\' notes and footer below', (tester) async {
      await _pump(
        tester,
        const AdaptiveFormSection(
          header: 'Destination',
          footer: 'Applies to new connections.',
          children: [
            AdaptiveFormTextField(
              label: 'Internal address',
              error: 'Enter a valid IPv4 address',
            ),
            AdaptiveFormTextField(
              label: 'Source address',
              helper: 'Optional: only forward from this subnet',
            ),
          ],
        ),
      );

      expect(find.byType(TextField), findsNothing);
      expect(find.byType(CupertinoTextField), findsNWidgets(2));
      final header = tester.getRect(find.text('DESTINATION'));
      final first = tester.getRect(find.text('Internal address'));
      final second = tester.getRect(find.text('Source address'));
      // Two notes in one group: each says which row it is about.
      final error = find.text('Internal address: Enter a valid IPv4 address');
      final helper = find.text(
        'Source address: Optional: only forward from this subnet',
      );
      final footer = find.text('Applies to new connections.');
      expect(header.bottom, lessThan(first.top));
      expect(first.bottom, lessThan(second.top));
      expect(tester.getRect(error).top, greaterThan(second.bottom));
      expect(
        tester.getRect(helper).top,
        greaterThan(tester.getRect(error).bottom),
      );
      expect(
        tester.getRect(footer).top,
        greaterThan(tester.getRect(helper).bottom),
      );

      final context = tester.element(error);
      final red = CupertinoColors.systemRed.resolveFrom(context);
      expect(tester.widget<Text>(error).style!.color, red);
      expect(
        tester.widget<Text>(find.text('Internal address')).style!.color,
        red,
        reason: 'the row with the error says so',
      );
      expect(
        tester.widget<Text>(helper).style!.color,
        CupertinoColors.secondaryLabel.resolveFrom(context),
      );
    });

    testWidgets('a text row puts its value at the end, and tapping the '
        'label edits it', (tester) async {
      final typed = <String>[];
      final controller = TextEditingController();
      addTearDown(controller.dispose);
      await _pump(
        tester,
        AdaptiveFormSection(
          children: [
            AdaptiveFormTextField(
              label: 'Name',
              controller: controller,
              placeholder: 'Required',
              onChanged: typed.add,
            ),
          ],
        ),
      );

      final field = tester.widget<CupertinoTextField>(
        find.byType(CupertinoTextField),
      );
      expect(field.textAlign, TextAlign.end);
      expect(field.placeholder, 'Required');
      expect(
        tester.getRect(find.text('Name')).right,
        lessThan(tester.getRect(find.byType(CupertinoTextField)).left),
      );

      await tester.tap(find.text('Name'));
      await tester.pump();
      expect(field.focusNode!.hasFocus, isTrue);
      await tester.enterText(find.byType(CupertinoTextField), 'NAS');
      expect(typed, ['NAS']);
    });

    testWidgets('a pair is two rows of the group', (tester) async {
      await _pump(
        tester,
        const AdaptiveFormSection(
          children: [
            AdaptiveFormPair(
              first: AdaptiveFormTextField(label: 'From'),
              second: AdaptiveFormTextField(label: 'To'),
            ),
          ],
        ),
      );

      expect(
        tester.getRect(find.text('To')).top,
        greaterThan(tester.getRect(find.text('From')).bottom),
      );
      expect(
        tester.getRect(find.text('To')).left,
        tester.getRect(find.text('From')).left,
      );
    });

    testWidgets('a picker shows its choice and picks from an action sheet', (
      tester,
    ) async {
      final chosen = <String?>[];
      await _pump(
        tester,
        AdaptiveFormSection(
          children: [
            AdaptiveFormPicker<String>(
              label: 'Protocol',
              value: 'tcp',
              choices: const [
                AdaptiveFormChoice('tcp', 'TCP'),
                AdaptiveFormChoice('udp', 'UDP'),
              ],
              onChanged: chosen.add,
            ),
          ],
        ),
      );

      expect(find.byType(DropdownButtonFormField<String>), findsNothing);
      expect(find.text('TCP'), findsOneWidget);
      expect(find.byIcon(CupertinoIcons.chevron_up_chevron_down), findsOne);

      await tester.tap(find.text('Protocol'));
      await tester.pumpAndSettle();
      final sheet = find.byType(CupertinoActionSheet);
      expect(sheet, findsOneWidget);
      expect(
        tester
            .widget<CupertinoActionSheetAction>(
              find.widgetWithText(CupertinoActionSheetAction, 'TCP'),
            )
            .isDefaultAction,
        isTrue,
        reason: 'the current choice stands out',
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(chosen, isEmpty);

      await tester.tap(find.text('Protocol'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(CupertinoActionSheetAction, 'UDP'));
      await tester.pumpAndSettle();
      expect(chosen, ['udp']);
    });

    testWidgets('a choice\'s subtitle sits under it in the action sheet, '
        'while the row shows the label alone', (tester) async {
      final chosen = <String?>[];
      await _pump(
        tester,
        AdaptiveFormSection(
          children: [
            AdaptiveFormPicker<String>(
              label: 'Radio',
              value: 'radio0',
              choices: const [
                AdaptiveFormChoice(
                  'radio0',
                  'radio0 (2.4 GHz)',
                  subtitle: 'Home',
                ),
                AdaptiveFormChoice('radio1', 'radio1 (5 GHz)'),
              ],
              onChanged: chosen.add,
            ),
          ],
        ),
      );

      expect(find.text('radio0 (2.4 GHz)'), findsOneWidget);
      expect(find.text('Home'), findsNothing);

      await tester.tap(find.text('Radio'));
      await tester.pumpAndSettle();
      final home = find.descendant(
        of: find.byType(CupertinoActionSheet),
        matching: find.text('Home'),
      );
      expect(home, findsOneWidget);
      expect(
        tester.getRect(home).top,
        greaterThanOrEqualTo(
          tester.getRect(find.text('radio0 (2.4 GHz)').last).bottom,
        ),
      );
      await tester.tap(home);
      await tester.pumpAndSettle();
      expect(chosen, ['radio0']);
    });

    testWidgets('a title menu shows its title and a chevron, says what it '
        'chooses, and switches from an action sheet', (tester) async {
      final semantics = tester.ensureSemantics();
      final chosen = <String>[];
      await _pump(
        tester,
        Center(
          child: AdaptiveTitleMenu<String>(
            title: 'OpenWrt',
            menuTitle: 'Select Router',
            value: 'home',
            choices: const [
              AdaptiveFormChoice('home', 'OpenWrt', subtitle: '192.168.1.1'),
              AdaptiveFormChoice('lab', 'lab-ap', subtitle: '10.0.0.2'),
            ],
            onChanged: chosen.add,
          ),
        ),
      );

      expect(find.byIcon(CupertinoIcons.chevron_down), findsOneWidget);
      expect(
        tester.getSemantics(find.byType(AdaptiveTitleMenu<String>)),
        isSemantics(label: 'OpenWrt', hint: 'Select Router', isButton: true),
      );

      await tester.tap(find.text('OpenWrt'));
      await tester.pumpAndSettle();
      final sheet = find.byType(CupertinoActionSheet);
      expect(
        find.descendant(of: sheet, matching: find.text('Select Router')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: sheet, matching: find.text('10.0.0.2')),
        findsOneWidget,
      );
      expect(
        tester
            .widget<CupertinoActionSheetAction>(
              find.ancestor(
                of: find.descendant(of: sheet, matching: find.text('OpenWrt')),
                matching: find.byType(CupertinoActionSheetAction),
              ),
            )
            .isDefaultAction,
        isTrue,
        reason: 'the current choice stands out',
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(chosen, isEmpty);

      await tester.tap(find.text('OpenWrt'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('lab-ap'));
      await tester.pumpAndSettle();
      expect(chosen, ['lab']);
      semantics.dispose();
    });

    testWidgets('a grouped list builds its rows as they scroll into view, '
        'with hairlines between them', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AdaptiveGroupedListView(
              itemCount: 200,
              separatorIndent: 52,
              itemBuilder: (context, i) => AdaptiveListRow(title: 'Row $i'),
            ),
          ),
        ),
      );

      expect(find.text('Row 0'), findsOneWidget);
      expect(find.text('Row 199'), findsNothing);
      // One hairline above each row but the first, indented past icons.
      final hairlines = find.byWidgetPredicate(
        (w) => w is Container && w.constraints?.maxHeight == 0.5,
      );
      expect(hairlines, findsWidgets);
      expect(
        tester.getTopLeft(hairlines.first).dx -
            tester.getTopLeft(find.byType(AdaptiveGroupedListView)).dx,
        16 + 52,
      );
      await tester.dragUntilVisible(
        find.text('Row 199'),
        find.byType(AdaptiveGroupedListView),
        const Offset(0, -2000),
      );
      expect(find.text('Row 199'), findsOneWidget);
    });

    testWidgets('a list row that opens something reads as a button, '
        'highlights while pressed and shows a chevron', (tester) async {
      final semantics = tester.ensureSemantics();
      var taps = 0;
      await _pump(
        tester,
        Column(
          children: [
            AdaptiveListRow(
              title: 'eth0',
              subtitle: 'Up',
              showChevron: true,
              onTap: () => taps++,
            ),
            const AdaptiveListRow(title: 'Kernel', trailing: Text('6.6')),
          ],
        ),
      );

      expect(
        tester.getSemantics(find.text('eth0')),
        isSemantics(label: 'eth0\nUp', isButton: true),
      );
      expect(
        tester.getSemantics(find.text('Kernel')),
        isSemantics(label: 'Kernel\n6.6', isButton: false),
      );
      expect(find.byIcon(CupertinoIcons.chevron_right), findsOneWidget);

      ColoredBox highlight() => tester.widget<ColoredBox>(
        find
            .descendant(
              of: find.widgetWithText(AdaptiveListRow, 'eth0'),
              matching: find.byType(ColoredBox),
            )
            .first,
      );
      expect(highlight().color.a, 0);
      final press = await tester.startGesture(
        tester.getCenter(find.text('eth0')),
      );
      // In a scroll view, a touch is a press once it has not moved for a
      // moment, as on iOS.
      await tester.pump(const Duration(milliseconds: 150));
      expect(
        highlight().color,
        CupertinoColors.systemGrey4.resolveFrom(
          tester.element(find.text('eth0')),
        ),
      );
      await press.up();
      await tester.pump();
      expect(highlight().color.a, 0);
      expect(taps, 1);
      semantics.dispose();
    });

    testWidgets('a tap on a row\'s action never opens the row, even when '
        'the action claims no tap itself, as a native view does not', (
      tester,
    ) async {
      var opened = 0;
      await _pump(
        tester,
        AdaptiveListRow(
          title: 'lab-ap',
          onTap: () => opened++,
          actions: const [
            SizedBox.square(key: ValueKey('remove'), dimension: 44),
          ],
        ),
      );

      await tester.tap(find.byKey(const ValueKey('remove')));
      await tester.pumpAndSettle();
      expect(opened, 0);
      await tester.tap(find.text('lab-ap'));
      await tester.pumpAndSettle();
      expect(opened, 1);
    });

    testWidgets('a row that opens something is reached and opened from a '
        'keyboard', (tester) async {
      var opened = 0;
      await _pump(
        tester,
        AdaptiveListRow(title: 'eth0', onTap: () => opened++),
      );

      ColoredBox highlight() => tester.widget<ColoredBox>(
        find
            .descendant(
              of: find.byType(AdaptiveListRow),
              matching: find.byType(ColoredBox),
            )
            .first,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(
        highlight().color,
        CupertinoColors.systemFill.resolveFrom(
          tester.element(find.text('eth0')),
        ),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(opened, 1);
    });

    testWidgets('a group clips its rows to its rounded ends, so a pressed '
        'row\'s highlight keeps the corners', (tester) async {
      await _pump(
        tester,
        AdaptiveFormSection(
          children: [AdaptiveListRow(title: 'Neighbor', onTap: () {})],
        ),
      );

      final clip = tester.widget<ClipRRect>(
        find.ancestor(
          of: find.byType(AdaptiveListRow),
          matching: find.byType(ClipRRect),
        ),
      );
      expect(
        clip.borderRadius,
        BorderRadius.circular(adaptiveFormCornerRadius),
      );
    });

    testWidgets('a disabled picker opens nothing; a value it does not list '
        'shows the hint', (tester) async {
      await _pump(
        tester,
        const AdaptiveFormSection(
          children: [
            AdaptiveFormPicker<String?>(
              label: 'Channel width',
              value: 'HE160',
              hint: 'Automatic',
              choices: [AdaptiveFormChoice('HT20', 'HT20')],
              onChanged: null,
            ),
          ],
        ),
      );

      expect(find.text('Automatic'), findsOneWidget);
      await tester.tap(find.text('Channel width'));
      await tester.pumpAndSettle();
      expect(find.byType(CupertinoActionSheet), findsNothing);
    });

    testWidgets('a destructive button row is red and acts', (tester) async {
      var pressed = 0;
      await _pump(
        tester,
        AdaptiveFormSection(
          children: [
            AdaptiveFormButtonRow(
              label: 'Remove',
              destructive: true,
              onPressed: () => pressed++,
            ),
          ],
        ),
      );

      final label = find.text('Remove');
      expect(
        tester.widget<Text>(label).style!.color,
        CupertinoColors.systemRed.resolveFrom(tester.element(label)),
      );
      await tester.tap(label);
      expect(pressed, 1);
    });

    testWidgets('a form leaves the space between groups to the groups', (
      tester,
    ) async {
      await _pump(
        tester,
        const AdaptiveForm(
          materialGap: 100,
          sections: [
            AdaptiveFormSection(children: [AdaptiveFormTextField(label: 'A')]),
            AdaptiveFormSection(children: [AdaptiveFormTextField(label: 'B')]),
          ],
        ),
      );

      final a = tester.getRect(find.byType(CupertinoTextField).at(0));
      final b = tester.getRect(find.byType(CupertinoTextField).at(1));
      expect(b.top - a.bottom, lessThan(100));
    });

    testWidgets('VoiceOver reads a text row as its field, named by its label, '
        'and opens a picker read without the group\'s notes', (tester) async {
      final semantics = tester.ensureSemantics();
      await _pump(
        tester,
        AdaptiveFormSection(
          children: [
            const AdaptiveFormTextField(label: 'Name'),
            AdaptiveFormPicker<String>(
              label: 'Encryption',
              value: 'psk2',
              choices: const [AdaptiveFormChoice('psk2', 'WPA2-PSK')],
              onChanged: (_) {},
              helper: 'Applies to every client',
            ),
          ],
        ),
      );

      expect(
        tester.getSemantics(find.byType(CupertinoTextField)).label,
        'Name',
      );
      final picker = tester.getSemantics(
        find.byWidgetPredicate((w) => w is AdaptiveFormPicker<String>),
      );
      expect(picker.label, 'Encryption');
      expect(picker.value, 'WPA2-PSK');
      expect(picker.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);

      tester.semantics.tap(find.semantics.byLabel('Encryption'));
      await tester.pumpAndSettle();
      expect(find.byType(CupertinoActionSheet), findsOneWidget);
      semantics.dispose();
    });

    testWidgets('a hardware keyboard reaches a picker and a button row with '
        'Tab, and acts on them', (tester) async {
      var removed = 0;
      await _pump(
        tester,
        AdaptiveFormSection(
          children: [
            AdaptiveFormPicker<String>(
              label: 'Protocol',
              value: 'tcp',
              choices: const [AdaptiveFormChoice('tcp', 'TCP')],
              onChanged: (_) {},
            ),
            AdaptiveFormButtonRow(
              label: 'Remove',
              destructive: true,
              onPressed: () => removed++,
            ),
          ],
        ),
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(find.byType(CupertinoActionSheet), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(removed, 1);
    });

    testWidgets('on a narrow screen with large text, a picker\'s label wraps '
        'and its choice stays in the row', (tester) async {
      tester.view
        ..physicalSize = const Size(320, 640)
        ..devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

      await _pump(
        tester,
        AdaptiveFormSection(
          children: [
            AdaptiveFormPicker<String>(
              label: 'Destination zone',
              value: 'lan',
              choices: const [AdaptiveFormChoice('lan', 'lan')],
              onChanged: (_) {},
            ),
          ],
        ),
      );

      expect(tester.takeException(), isNull);
      final value = tester.getRect(find.text('lan'));
      expect(value.width, greaterThan(0));
      expect(value.right, lessThanOrEqualTo(320));
      expect(
        tester.getRect(find.text('Destination zone')).right,
        lessThan(value.left),
      );
    });

    testWidgets('a choice made after the picker has gone reaches no one', (
      tester,
    ) async {
      final chosen = <String?>[];
      var showPicker = true;
      late StateSetter setHost;
      await _pump(
        tester,
        StatefulBuilder(
          builder: (context, setState) {
            setHost = setState;
            return AdaptiveFormSection(
              children: [
                if (showPicker)
                  AdaptiveFormPicker<String>(
                    label: 'Protocol',
                    value: 'tcp',
                    choices: const [
                      AdaptiveFormChoice('tcp', 'TCP'),
                      AdaptiveFormChoice('udp', 'UDP'),
                    ],
                    onChanged: chosen.add,
                  )
                else
                  const AdaptiveFormTextField(label: 'Name'),
              ],
            );
          },
        ),
      );

      await tester.tap(find.text('Protocol'));
      await tester.pumpAndSettle();
      // The form goes, say its sheet closed, while the choices are up.
      setHost(() => showPicker = false);
      await tester.pump();
      await tester.tap(find.widgetWithText(CupertinoActionSheetAction, 'UDP'));
      await tester.pumpAndSettle();

      expect(chosen, isEmpty);
    });

    testWidgets('VoiceOver can press a text row\'s suffix on its own, the '
        'field keeping its name', (tester) async {
      final semantics = tester.ensureSemantics();
      var pressed = 0;
      await _pump(
        tester,
        AdaptiveFormSection(
          children: [
            AdaptiveFormTextField(
              label: 'Password',
              obscureText: true,
              // Not a CupertinoButton, which is an element of its own
              // anyway: a suffix with a plain tap handler.
              suffix: Semantics(
                button: true,
                label: 'Show password',
                onTap: () => pressed++,
                child: const Icon(CupertinoIcons.eye),
              ),
            ),
          ],
        ),
      );

      expect(
        tester.getSemantics(find.byType(CupertinoTextField)).label,
        'Password',
      );
      final suffix = find.semantics.byLabel('Show password');
      expect(
        suffix.evaluate().single.isMergedIntoParent,
        isFalse,
        reason: 'an element of its own, not part of the field\'s row',
      );
      tester.semantics.tap(suffix);
      await tester.pump();
      expect(pressed, 1);
      semantics.dispose();
    });
    testWidgets('a switch row is a label and a switch, its description under '
        'the group, even when Android would show a checkbox', (tester) async {
      final changes = <bool>[];
      await _pump(
        tester,
        AdaptiveFormSection(
          children: [
            AdaptiveFormSwitch(
              label: 'Set DHCP hostname',
              description: 'The router hands this name out',
              value: false,
              onChanged: changes.add,
              materialCheckbox: true,
            ),
          ],
        ),
      );

      expect(find.byType(CheckboxListTile), findsNothing);
      expect(find.byType(SwitchListTile), findsNothing);
      final row = find.byType(AdaptiveFormSwitch);
      expect(
        find.descendant(of: row, matching: find.byType(AdaptiveSwitch)),
        findsOneWidget,
      );
      expect(
        tester.getRect(find.text('The router hands this name out')).top,
        greaterThan(tester.getRect(row).bottom),
      );
      await tester.tap(find.byType(AdaptiveSwitch));
      await tester.pump();
      expect(changes, [true]);
    });

    testWidgets('the show-password button is an eye, named for VoiceOver', (
      tester,
    ) async {
      var taps = 0;
      await _pump(
        tester,
        // As at the end of a row, which does not stretch it.
        Align(
          alignment: Alignment.centerLeft,
          child: AdaptiveObscureToggle(
            obscured: true,
            semanticLabel: 'Show password',
            onPressed: () => taps++,
          ),
        ),
      );

      expect(find.byIcon(CupertinoIcons.eye), findsOneWidget);
      expect(find.byIcon(Icons.visibility), findsNothing);
      expect(find.bySemanticsLabel('Show password'), findsOneWidget);
      await tester.tap(find.byType(CupertinoButton));
      await tester.pump(const Duration(milliseconds: 300));
      expect(taps, 1);
      expect(
        tester.getSize(find.byType(CupertinoButton)),
        const Size.square(44),
      );
    });

    testWidgets('a row label drops a Material label\'s trailing colon', (
      tester,
    ) async {
      await _pump(
        tester,
        const AdaptiveFormSection(
          children: [AdaptiveFormTextField(label: 'Network Name (SSID):')],
        ),
      );

      expect(find.text('Network Name (SSID)'), findsOneWidget);
      expect(find.text('Network Name (SSID):'), findsNothing);
    });

    testWidgets('a group\'s lone note is not prefixed, and VoiceOver hears '
        'each note with its own row, not under the group', (tester) async {
      final semantics = tester.ensureSemantics();
      await _pump(
        tester,
        AdaptiveForm(
          sections: [
            const AdaptiveFormSection(
              children: [
                AdaptiveFormTextField(
                  label: 'Internal port',
                  error: 'Enter a valid port',
                ),
              ],
            ),
            const AdaptiveFormSection(
              children: [
                AdaptiveFormTextField(
                  label: 'Source address',
                  helper: 'Optional',
                ),
              ],
            ),
            AdaptiveFormSection(
              children: [
                AdaptiveFormPicker<String>(
                  label: 'Protocol',
                  value: 'tcp',
                  choices: const [AdaptiveFormChoice('tcp', 'TCP')],
                  onChanged: (_) {},
                  error: 'Not supported here',
                ),
              ],
            ),
          ],
        ),
      );

      expect(find.text('Enter a valid port'), findsOneWidget);
      // The note under the group is for the eye only.
      expect(find.bySemanticsLabel('Enter a valid port'), findsNothing);

      final port = tester
          .getSemantics(find.byType(CupertinoTextField).first)
          .getSemanticsData();
      expect(port.label, contains('Internal port'));
      expect(port.label, contains('Enter a valid port'));

      final source = tester
          .getSemantics(find.byType(CupertinoTextField).last)
          .getSemanticsData();
      expect(source.label, 'Source address');
      expect(source.hint, 'Optional');

      final picker = tester
          .getSemantics(
            find.byWidgetPredicate((w) => w is AdaptiveFormPicker<String>),
          )
          .getSemanticsData();
      expect(picker.label, 'Protocol\nNot supported here');
      semantics.dispose();
    });

    testWidgets('a value row shows a fact on the right, read with its label', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await _pump(
        tester,
        const AdaptiveFormSection(
          children: [
            AdaptiveFormValueRow(label: 'BSSID', value: 'AA:BB:CC:11:22:33'),
          ],
        ),
      );

      final value = find.text('AA:BB:CC:11:22:33');
      expect(
        tester.getRect(find.text('BSSID')).right,
        lessThan(tester.getRect(value).left),
      );
      expect(tester.widget<Text>(value).textAlign, TextAlign.end);
      expect(
        tester.widget<Text>(value).style!.color,
        CupertinoColors.secondaryLabel.resolveFrom(tester.element(value)),
      );
      expect(
        find.bySemanticsLabel(RegExp('BSSID.*AA:BB:CC:11:22:33', dotAll: true)),
        findsOneWidget,
      );
      semantics.dispose();
    });

    testWidgets('a group\'s own error is red under its rows, before its '
        'footer, and announced', (tester) async {
      final semantics = tester.ensureSemantics();
      await _pump(
        tester,
        const AdaptiveFormSection(
          error: 'Could not connect',
          footer: 'The radio will join as a client.',
          children: [AdaptiveFormTextField(label: 'Password')],
        ),
      );

      final error = find.text('Could not connect');
      final footer = find.text('The radio will join as a client.');
      expect(
        tester.getRect(error).top,
        greaterThan(tester.getRect(find.byType(CupertinoTextField)).bottom),
      );
      expect(
        tester.getRect(footer).top,
        greaterThan(tester.getRect(error).bottom),
      );
      expect(
        tester.widget<Text>(error).style!.color,
        CupertinoColors.systemRed.resolveFrom(tester.element(error)),
      );
      expect(
        tester
            .getSemantics(error)
            .getSemanticsData()
            .flagsCollection
            .isLiveRegion,
        isTrue,
      );
      semantics.dispose();
    });

    testWidgets('a multi-line text row puts its label above the text', (
      tester,
    ) async {
      await _pump(
        tester,
        const AdaptiveFormSection(
          children: [AdaptiveFormTextField(label: 'Notes', maxLines: 3)],
        ),
      );

      final field = tester.widget<CupertinoTextField>(
        find.byType(CupertinoTextField),
      );
      expect(field.maxLines, 3);
      expect(field.textAlign, TextAlign.start);
      expect(
        tester.getRect(find.text('Notes')).bottom,
        lessThanOrEqualTo(tester.getRect(find.byType(CupertinoTextField)).top),
      );
    });

    testWidgets('a navigation row shows its value and a chevron, and opens '
        'when enabled', (tester) async {
      var opened = 0;
      await _pump(
        tester,
        AdaptiveFormSection(
          children: [
            AdaptiveFormNavigationRow(
              label: 'Time zone',
              value: 'Europe/Berlin',
              onTap: () => opened++,
            ),
            const AdaptiveFormNavigationRow(
              label: 'Router password',
              onTap: null,
            ),
          ],
        ),
      );

      final value = find.text('Europe/Berlin');
      expect(
        tester.widget<Text>(value).style!.color,
        CupertinoColors.secondaryLabel.resolveFrom(tester.element(value)),
      );
      expect(find.byIcon(CupertinoIcons.chevron_right), findsNWidgets(2));
      await tester.tap(find.text('Time zone'));
      await tester.tap(find.text('Router password'));
      await tester.pump();
      expect(opened, 1);
      expect(
        tester.widget<Text>(find.text('Router password')).style!.color,
        CupertinoColors.tertiaryLabel.resolveFrom(
          tester.element(find.text('Router password')),
        ),
        reason: 'a row that cannot open is dimmed',
      );
    });

    testWidgets('a multi-line row keeps its suffix, an element of its own', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      var cleared = 0;
      await _pump(
        tester,
        AdaptiveFormSection(
          children: [
            AdaptiveFormTextField(
              label: 'Notes',
              maxLines: 3,
              suffix: Semantics(
                button: true,
                label: 'Clear notes',
                onTap: () => cleared++,
                child: const Icon(CupertinoIcons.clear_circled),
              ),
            ),
          ],
        ),
      );

      expect(find.byIcon(CupertinoIcons.clear_circled), findsOneWidget);
      final suffix = find.semantics.byLabel('Clear notes');
      expect(suffix.evaluate().single.isMergedIntoParent, isFalse);
      tester.semantics.tap(suffix);
      await tester.pump();
      expect(cleared, 1);
      expect(
        tester.getSemantics(find.byType(CupertinoTextField)).label,
        'Notes',
      );
      semantics.dispose();
    });
  });

  group('value row trailing alignment', () {
    testWidgets('iOS: short label leaves the end-aligned value at the '
        'trailing edge', (tester) async {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 300,
                child: AdaptiveFormValueRow(label: 'A' * 4, value: 'Value'),
              ),
            ),
          ),
        ),
      );
      final value = tester.getRect(find.text('Value'));
      final row = tester.getRect(find.byType(AdaptiveFormValueRow));
      // iOS pads the row 16 on each side; the value still reaches the
      // inner trailing edge, not the half-row split.
      expect(value.right, closeTo(row.right - 16, 0.5));
    });

    testWidgets('Android: short label leaves the end-aligned value at the '
        'trailing edge', (tester) async {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 300,
                child: AdaptiveFormValueRow(label: 'A' * 4, value: 'Value'),
              ),
            ),
          ),
        ),
      );
      final value = tester.getRect(find.text('Value'));
      final row = tester.getRect(find.byType(AdaptiveFormValueRow));
      expect(value.right, closeTo(row.right, 0.5));
    });
  });
}
