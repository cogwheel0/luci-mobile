import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'adaptive_anchored_menu.dart';
import 'adaptive_selection_controls.dart';
import 'platform_ui_capabilities.dart';

/// A row of an [AdaptiveFormSection] that has something to say under the
/// section on iOS: a field's hint, or its error.
abstract interface class AdaptiveFormNotes {
  /// The row's label, which names its note when the group shows several.
  String get formNoteLabel;

  /// The error, if the row has one, else its hint.
  String? get formNote;

  /// Whether [formNote] is an error.
  bool get formNoteIsError;
}

/// A label as an iOS row shows it: a Material field label can end in a
/// colon ("Network Name (SSID):"); an iOS row's label never does.
String _rowLabelText(String label) =>
    label.replaceFirst(RegExp(r'\s*[:：]\s*$'), '');

/// A form made of [AdaptiveFormSection]s.
///
/// iOS stacks the groups with the space iOS Settings puts between them.
/// Android, which shows the sections as one run of fields, puts
/// [materialGap] between them, as between the fields within one.
class AdaptiveForm extends StatelessWidget {
  const AdaptiveForm({
    super.key,
    required this.sections,
    this.materialGap = 16,
  });

  final List<Widget> sections;
  final double materialGap;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      for (final (i, section) in sections.indexed) ...[
        if (i > 0 && !PlatformUiCapabilities.isIOS)
          SizedBox(height: materialGap),
        section,
      ],
    ],
  );
}

/// A group of form rows.
///
/// On iOS it is an inset group, as iOS Settings lays a form out: the rows
/// on one rounded surface, separated by hairlines, with [header] above it
/// and, under it, the rows' errors and hints and then [footer]. On Android
/// it is the Material form luci-mobile's forms were: the rows in a column,
/// [materialGap] apart, and no header or footer (the fields carry their own
/// hints and errors there). An [AdaptiveFormPair] is one line of two fields
/// on Android and two rows on iOS.
class AdaptiveFormSection extends StatelessWidget {
  const AdaptiveFormSection({
    super.key,
    required this.children,
    this.header,
    this.footer,
    this.error,
    this.materialGap = 16,
    this.separatorIndent = 16,
  });

  final List<Widget> children;

  /// Where the hairline between two rows starts on iOS: past rows' leading
  /// icons, at their text, as iOS draws it.
  final double separatorIndent;

  /// A title above the group, on iOS.
  final String? header;

  /// A note under the group, after its rows' own, on iOS.
  final String? footer;

  /// What went wrong with the form as a whole, rather than with one row,
  /// such as a failed connection: in red under the group, before
  /// [footer], and announced when it appears. iOS only, like [footer].
  final String? error;

  /// The space between rows on Android.
  final double materialGap;

  @override
  Widget build(BuildContext context) {
    if (!PlatformUiCapabilities.isIOS) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final (i, child) in children.indexed) ...[
            if (i > 0) SizedBox(height: materialGap),
            child,
          ],
        ],
      );
    }

    final rows = [
      for (final child in children)
        if (child is AdaptiveFormPair) ...[
          child.first,
          child.second,
        ] else
          child,
    ];
    final notes = [
      for (final row in rows)
        if (row is AdaptiveFormNotes &&
            (row as AdaptiveFormNotes).formNote != null)
          row as AdaptiveFormNotes,
    ];
    final separator = CupertinoColors.separator.resolveFrom(context);
    final secondary = CupertinoColors.secondaryLabel.resolveFrom(context);
    final noteStyle = _footnoteStyle(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 28),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (header != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
              child: Text(
                header!.toUpperCase(),
                style: noteStyle.copyWith(color: secondary),
              ),
            ),
          DecoratedBox(
            decoration: BoxDecoration(
              color: CupertinoColors.secondarySystemGroupedBackground
                  .resolveFrom(context),
              borderRadius: BorderRadius.circular(adaptiveFormCornerRadius),
            ),
            // A pressed row's highlight keeps to the group's rounded ends.
            child: ClipRRect(
              borderRadius: BorderRadius.circular(adaptiveFormCornerRadius),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final (i, row) in rows.indexed) ...[
                    if (i > 0)
                      Padding(
                        padding: EdgeInsetsDirectional.only(
                          start: separatorIndent,
                        ),
                        child: Container(height: 0.5, color: separator),
                      ),
                    row,
                  ],
                ],
              ),
            ),
          ),
          // Each row reads its own note to VoiceOver, so these are for
          // the eye. Several in one group say which row each is about.
          for (final note in notes)
            ExcludeSemantics(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
                child: Text(
                  notes.length > 1
                      ? '${_rowLabelText(note.formNoteLabel)}: ${note.formNote}'
                      : note.formNote!,
                  style: noteStyle.copyWith(
                    color: note.formNoteIsError
                        ? CupertinoColors.systemRed.resolveFrom(context)
                        : secondary,
                  ),
                ),
              ),
            ),
          if (error != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
              child: Semantics(
                liveRegion: true,
                child: Text(
                  error!,
                  style: noteStyle.copyWith(
                    color: CupertinoColors.systemRed.resolveFrom(context),
                  ),
                ),
              ),
            ),
          if (footer != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
              child: Text(footer!, style: noteStyle.copyWith(color: secondary)),
            ),
        ],
      ),
    );
  }
}

/// The corner radius of an iOS form group: iOS 26's larger one, or the
/// earlier 10.
double get adaptiveFormCornerRadius =>
    PlatformUiCapabilities.iOSMajorVersion >= 26 ? 26 : 10;

/// The height of an iOS form row.
double get _rowHeight => PlatformUiCapabilities.iOSMajorVersion >= 26 ? 52 : 44;

/// Two fields side by side on Android, and two rows of the group on iOS.
/// Only meaningful as a child of [AdaptiveFormSection].
class AdaptiveFormPair extends StatelessWidget {
  const AdaptiveFormPair({
    super.key,
    required this.first,
    required this.second,
    this.gap = 16,
  });

  final Widget first;
  final Widget second;

  /// The space between the two on Android.
  final double gap;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(child: first),
      SizedBox(width: gap),
      Expanded(child: second),
    ],
  );
}

/// A row's label, in red while the row has an error, and dimmed while it is
/// disabled.
class _RowLabel extends StatelessWidget {
  const _RowLabel(this.text, {required this.error, required this.enabled});

  final String text;
  final bool error;
  final bool enabled;

  @override
  Widget build(BuildContext context) => Text(
    _rowLabelText(text),
    style: _bodyStyle(context).copyWith(
      color:
          (error
                  ? CupertinoColors.systemRed
                  : enabled
                  ? CupertinoColors.label
                  : CupertinoColors.tertiaryLabel)
              .resolveFrom(context),
    ),
  );
}

/// The label/value pair of an iOS form row: the label takes at most half the
/// row (wrapping if longer), the value fills the rest and stays at the
/// trailing edge.
///
/// A custom layout rather than a [Row]/[Flex]: a `Flexible(flex: 1)` +
/// `Expanded(flex: 1)` split reserves half the row for a short label, and a
/// [LayoutBuilder] cannot report intrinsic sizes inside a Material dialog's
/// [IntrinsicWidth]. This lays the label out at its natural width, capped to
/// half the row, and gives the value all the remaining width.
class _LabelValueRow extends MultiChildRenderObjectWidget {
  _LabelValueRow({required Widget label, required Widget value})
    : super(children: [label, value]);

  static const double gap = 16;

  @override
  _RenderLabelValueRow createRenderObject(BuildContext context) =>
      _RenderLabelValueRow(gap: gap);
}

class _LabelValueRowParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderLabelValueRow extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _LabelValueRowParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _LabelValueRowParentData> {
  _RenderLabelValueRow({required this.gap});

  final double gap;

  RenderBox? get _label => childCount > 0 ? firstChild : null;
  RenderBox? get _value {
    final label = _label;
    return label == null ? null : childAfter(label);
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _LabelValueRowParentData) {
      child.parentData = _LabelValueRowParentData();
    }
  }

  @override
  void performLayout() {
    final label = _label;
    final value = _value;
    final maxWidth = constraints.maxWidth;
    final capped = maxWidth.isFinite;
    final maxLabelWidth = capped ? maxWidth * 0.5 : double.infinity;
    var labelWidth = 0.0;
    if (label != null) {
      label.layout(
        BoxConstraints(maxWidth: maxLabelWidth),
        parentUsesSize: true,
      );
      labelWidth = label.size.width;
    }
    var valueWidth = 0.0;
    if (value != null) {
      final remaining = capped
          ? math.max(0.0, maxWidth - labelWidth - gap)
          : double.infinity;
      value.layout(
        BoxConstraints(minWidth: capped ? remaining : 0, maxWidth: remaining),
        parentUsesSize: true,
      );
      valueWidth = value.size.width;
    }
    final totalWidth = label == null || value == null
        ? labelWidth + valueWidth
        : labelWidth + gap + valueWidth;
    final height = math.max(label?.size.height ?? 0, value?.size.height ?? 0);
    size = constraints.constrain(Size(totalWidth, height));
    if (label != null) {
      final data = label.parentData as _LabelValueRowParentData;
      data.offset = Offset(0, (size.height - label.size.height) / 2);
    }
    if (value != null) {
      final data = value.parentData as _LabelValueRowParentData;
      final x = capped ? size.width - value.size.width : labelWidth + gap;
      data.offset = Offset(x, (size.height - value.size.height) / 2);
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    defaultPaint(context, offset);
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  double computeMinIntrinsicWidth(double height) =>
      _intrinsicWidth(height, (child, h) => child.getMinIntrinsicWidth(h));

  @override
  double computeMaxIntrinsicWidth(double height) =>
      _intrinsicWidth(height, (child, h) => child.getMaxIntrinsicWidth(h));

  double _intrinsicWidth(
    double height,
    double Function(RenderBox child, double height) measure,
  ) {
    final label = _label;
    final value = _value;
    var width = 0.0;
    if (label != null) width += measure(label, height);
    if (label != null && value != null) width += gap;
    if (value != null) width += measure(value, height);
    return width;
  }

  @override
  double computeMinIntrinsicHeight(double width) =>
      _intrinsicHeight(width, (child, w) => child.getMinIntrinsicHeight(w));

  @override
  double computeMaxIntrinsicHeight(double width) =>
      _intrinsicHeight(width, (child, w) => child.getMaxIntrinsicHeight(w));

  double _intrinsicHeight(
    double width,
    double Function(RenderBox child, double width) measure,
  ) {
    final label = _label;
    final value = _value;
    final labelWidth = width.isFinite
        ? math
              .min(width * 0.5, label == null ? 0.0 : measure(label, width))
              .toDouble()
        : (label == null ? 0.0 : measure(label, width));
    var height = 0.0;
    if (label != null) height = math.max(height, measure(label, labelWidth));
    if (value != null) {
      final valueWidth = width.isFinite
          ? math.max(0.0, width - labelWidth - (label == null ? 0 : gap))
          : width;
      height = math.max(height, measure(value, valueWidth));
    }
    return height;
  }
}

/// iOS's body text, 17 point with its own tracking: the Material text
/// style these rows would otherwise inherit spaces letters further apart.
TextStyle _bodyStyle(BuildContext context) =>
    CupertinoTheme.of(context).textTheme.textStyle;

/// iOS's footnote text, for a group's header and notes.
TextStyle _footnoteStyle(BuildContext context) =>
    _bodyStyle(context)
        .copyWith(fontSize: 13, letterSpacing: -0.08, height: 1.3);

/// A text field as a form row.
///
/// On Android, the Material text field luci-mobile's forms used: [label] as
/// its floating label, [placeholder] as its hint, and [helper] and [error]
/// under it. On iOS, a row of an [AdaptiveFormSection]: [label] on the
/// left and the text on the right, as iOS Settings edits a value; tapping
/// anywhere on the row edits it. The section shows [error], or else
/// [helper], under the group, and the label turns red while there is an
/// error.
class AdaptiveFormTextField extends StatefulWidget
    implements AdaptiveFormNotes {
  const AdaptiveFormTextField({
    super.key,
    required this.label,
    this.controller,
    this.focusNode,
    this.placeholder,
    this.helper,
    this.helperMaxLines,
    this.error,
    this.suffix,
    this.keyboardType,
    this.textInputAction,
    this.textCapitalization = TextCapitalization.none,
    this.obscureText = false,
    this.autocorrect = true,
    this.enableSuggestions = true,
    this.autofocus = false,
    this.enabled = true,
    this.maxLength,
    this.maxLines = 1,
    this.minLines,
    this.inputFormatters,
    this.autofillHints,
    this.onChanged,
    this.onSubmitted,
    this.materialDecoration = const InputDecoration(),
  });

  final String label;
  final TextEditingController? controller;
  final FocusNode? focusNode;

  /// The Material field's look on Android, such as an outlined border. Its
  /// label, hint, helper, error and suffix come from the fields here.
  final InputDecoration materialDecoration;

  /// Shown while the field is empty.
  final String? placeholder;

  /// A hint about what the field takes.
  final String? helper;

  /// Lines [helper] may take on Android.
  final int? helperMaxLines;

  /// What is wrong with the value, or null.
  final String? error;

  /// A control at the end of the field, such as a show-password button.
  final Widget? suffix;

  final TextInputType? keyboardType;
  final TextInputAction? textInputAction;
  final TextCapitalization textCapitalization;
  final bool obscureText;
  final bool autocorrect;
  final bool enableSuggestions;
  final bool autofocus;
  final bool enabled;
  final int? maxLength;

  /// More than one line, or null for as many as it needs: on iOS the row
  /// then puts its label above the text, as iOS shows a note.
  final int? maxLines;
  final int? minLines;
  final List<TextInputFormatter>? inputFormatters;
  final Iterable<String>? autofillHints;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;

  @override
  String get formNoteLabel => label;

  @override
  String? get formNote => error ?? helper;

  @override
  bool get formNoteIsError => error != null;

  @override
  State<AdaptiveFormTextField> createState() => _AdaptiveFormTextFieldState();
}

class _AdaptiveFormTextFieldState extends State<AdaptiveFormTextField> {
  FocusNode? _ownFocusNode;

  FocusNode get _focusNode =>
      widget.focusNode ?? (_ownFocusNode ??= FocusNode());

  @override
  void dispose() {
    _ownFocusNode?.dispose();
    super.dispose();
  }

  bool get _multiline => widget.maxLines != 1;

  /// The row's own text field: the value at the end of a one-line row, or
  /// the text under the label of a multi-line one.
  Widget _field(BuildContext context) {
    final enabled = widget.enabled;
    final multiline = _multiline;
    return CupertinoTextField(
      controller: widget.controller,
      focusNode: _focusNode,
      placeholder: widget.placeholder,
      keyboardType: widget.keyboardType,
      textInputAction: widget.textInputAction,
      textCapitalization: widget.textCapitalization,
      obscureText: widget.obscureText,
      autocorrect: widget.autocorrect,
      enableSuggestions: widget.enableSuggestions,
      autofocus: widget.autofocus,
      enabled: enabled,
      maxLength: widget.maxLength,
      inputFormatters: widget.inputFormatters,
      autofillHints: widget.autofillHints,
      onChanged: widget.onChanged,
      onSubmitted: widget.onSubmitted,
      textAlign: multiline ? TextAlign.start : TextAlign.end,
      decoration: null,
      padding: multiline
          ? const EdgeInsets.only(top: 4)
          : const EdgeInsets.symmetric(vertical: 12),
      maxLines: widget.maxLines,
      minLines: widget.minLines,
      style: _bodyStyle(context).copyWith(
        color:
            (enabled ? CupertinoColors.label : CupertinoColors.secondaryLabel)
                .resolveFrom(context),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!PlatformUiCapabilities.isIOS) {
      return TextField(
        controller: widget.controller,
        focusNode: widget.focusNode,
        keyboardType: widget.keyboardType,
        textInputAction: widget.textInputAction,
        textCapitalization: widget.textCapitalization,
        obscureText: widget.obscureText,
        autocorrect: widget.autocorrect,
        enableSuggestions: widget.enableSuggestions,
        autofocus: widget.autofocus,
        enabled: widget.enabled,
        maxLength: widget.maxLength,
        maxLines: widget.maxLines,
        minLines: widget.minLines,
        inputFormatters: widget.inputFormatters,
        autofillHints: widget.autofillHints,
        onChanged: widget.onChanged,
        onSubmitted: widget.onSubmitted,
        decoration: widget.materialDecoration.copyWith(
          labelText: widget.label,
          hintText: widget.placeholder,
          helperText: widget.helper,
          helperMaxLines: widget.helperMaxLines,
          errorText: widget.error,
          suffixIcon: widget.suffix,
        ),
      );
    }

    final enabled = widget.enabled;
    if (_multiline) {
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        excludeFromSemantics: true,
        onTap: enabled ? _focusNode.requestFocus : null,
        child: Padding(
          padding: EdgeInsetsDirectional.fromSTEB(
            16,
            11,
            widget.suffix == null ? 16 : 4,
            11,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: MergeSemantics(
                  child: Semantics(
                    label: widget.error,
                    hint: widget.error == null ? widget.helper : null,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _RowLabel(
                          widget.label,
                          error: widget.error != null,
                          enabled: enabled,
                        ),
                        _field(context),
                      ],
                    ),
                  ),
                ),
              ),
              // Beside the label, an element of its own, as in a one-line
              // row.
              if (widget.suffix != null) widget.suffix!,
            ],
          ),
        ),
      );
    }
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      // Tapping anywhere on the row edits it. VoiceOver reaches the field
      // itself, so this is no action of its own there.
      excludeFromSemantics: true,
      onTap: enabled ? _focusNode.requestFocus : null,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: _rowHeight),
        child: Padding(
          padding: EdgeInsetsDirectional.only(
            start: 16,
            end: widget.suffix == null ? 16 : 4,
          ),
          child: Row(
            children: [
              Expanded(
                // One element to VoiceOver: the field, named by the label,
                // as a Material field's label names it. A suffix, such as a
                // show-password button, stays an element of its own.
                child: MergeSemantics(
                  // The row's error is read with its name, as a Material
                  // field's is; its hint after.
                  child: Semantics(
                    label: widget.error,
                    hint: widget.error == null ? widget.helper : null,
                    child: _LabelValueRow(
                      label: _RowLabel(
                        widget.label,
                        error: widget.error != null,
                        enabled: enabled,
                      ),
                      value: _field(context),
                    ),
                  ),
                ),
              ),
              if (widget.suffix != null) widget.suffix!,
            ],
          ),
        ),
      ),
    );
  }
}

/// One of an [AdaptiveFormPicker]'s choices.
@immutable
class AdaptiveFormChoice<T> {
  const AdaptiveFormChoice(this.value, this.label, {this.subtitle});

  final T value;
  final String label;

  /// A second line under [label] in the iOS menu, such as the network a
  /// radio serves. The row and the Android dropdown show [label] alone.
  final String? subtitle;
}

/// A choice among a few values, as a form row.
///
/// On Android, the Material dropdown luci-mobile's forms used, [label] as
/// its floating label. On iOS, a row of an [AdaptiveFormSection]: [label]
/// on the left and the current choice on the right with the up-and-down
/// chevron of a pop-up button. Tapping it opens the system pull-down menu,
/// the current choice checked, on iOS 26, and an action sheet before.
///
/// [value] need not be among [choices]: the row then shows [hint], as the
/// dropdown does. It is the dropdown's initial value on Android, where the
/// dropdown keeps the choice itself afterwards.
class AdaptiveFormPicker<T> extends StatefulWidget
    implements AdaptiveFormNotes {
  const AdaptiveFormPicker({
    super.key,
    required this.label,
    required this.value,
    required this.choices,
    required this.onChanged,
    this.hint,
    this.helper,
    this.error,
  });

  final String label;
  final T? value;
  final List<AdaptiveFormChoice<T>> choices;

  /// Called with the choice made; null disables the row.
  final ValueChanged<T?>? onChanged;

  /// Shown when [value] is not one of [choices].
  final String? hint;

  final String? helper;
  final String? error;

  @override
  String get formNoteLabel => label;

  @override
  String? get formNote => error ?? helper;

  @override
  bool get formNoteIsError => error != null;

  AdaptiveFormChoice<T>? get _current {
    for (final choice in choices) {
      if (choice.value == value) return choice;
    }
    return null;
  }

  @override
  State<AdaptiveFormPicker<T>> createState() => _AdaptiveFormPickerState<T>();
}

class _AdaptiveFormPickerState<T> extends State<AdaptiveFormPicker<T>> {
  /// The choice and its chevron, which the menu grows out of, as a pop-up
  /// button's does.
  final _anchor = GlobalKey();

  @override
  Widget build(BuildContext context) {
    final AdaptiveFormPicker(
      :label,
      :value,
      :choices,
      :onChanged,
      :hint,
      :helper,
      :error,
      :_current,
    ) = widget;
    if (!PlatformUiCapabilities.isIOS) {
      return DropdownButtonFormField<T>(
        initialValue: _current == null ? null : value,
        hint: hint == null ? null : Text(hint),
        decoration: InputDecoration(
          labelText: label,
          helperText: helper,
          errorText: error,
        ),
        items: [
          for (final choice in choices)
            DropdownMenuItem<T>(value: choice.value, child: Text(choice.label)),
        ],
        onChanged: onChanged,
      );
    }

    final enabled = onChanged != null;
    final secondary = CupertinoColors.secondaryLabel.resolveFrom(context);
    final open = enabled ? () => _choose(context) : null;
    return Semantics(
      // An element of its own, which VoiceOver can open: without container
      // the group's notes under it read as part of this row.
      container: true,
      button: true,
      enabled: enabled,
      // Its error read with its name, its hint after: the group's notes
      // are for the eye.
      label: error == null ? label : '$label\n$error',
      value: _current?.label ?? hint,
      hint: error == null ? helper : null,
      onTap: open,
      excludeSemantics: true,
      child: _TappableRow(
        onTap: open,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: _rowHeight),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
            child: _LabelValueRow(
              label: _RowLabel(label, error: error != null, enabled: enabled),
              value: Align(
                alignment: AlignmentDirectional.centerEnd,
                child: Row(
                  key: _anchor,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(
                        _current?.label ?? hint ?? '',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.end,
                        style: _bodyStyle(context).copyWith(
                          color: enabled
                              ? secondary
                              : CupertinoColors.tertiaryLabel.resolveFrom(
                                  context,
                                ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Icon(
                      CupertinoIcons.chevron_up_chevron_down,
                      size: 15,
                      color: secondary,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _choose(BuildContext context) async {
    final AdaptiveFormPicker(:label, :value, :choices) = widget;
    FocusScope.of(context).unfocus();
    final chosen = await showAdaptiveChoiceMenu<T>(
      context: context,
      anchorContext: _anchor.currentContext,
      title: label,
      choices: choices,
      value: value,
    );
    // The form may have closed while the menu was open.
    if (chosen == null || !mounted) return;
    widget.onChanged?.call(chosen.value);
  }
}

/// Lets the person pick one of [choices], [value] checked, and completes
/// with the one picked, or null when they closed the menu without picking.
///
/// From iOS 26 it is the system pull-down menu, growing out of
/// [anchorContext]'s widget (or [context]'s). Before, it is an action sheet
/// titled [title], [value] its default action. Each choice's subtitle is a
/// second line under it in both. iOS only.
Future<AdaptiveFormChoice<T>?> showAdaptiveChoiceMenu<T>({
  required BuildContext context,
  BuildContext? anchorContext,
  required String title,
  required List<AdaptiveFormChoice<T>> choices,
  T? value,
}) async {
  if (choices.isEmpty) return null;
  final anchor = anchorContext ?? context;
  if (AdaptiveAnchoredMenu.canShow(anchor)) {
    final id = await AdaptiveAnchoredMenu.show(
      anchorContext: anchor,
      items: [
        for (final (i, choice) in choices.indexed)
          AdaptiveAnchoredMenuItem(
            id: '$i',
            label: choice.label,
            subtitle: choice.subtitle,
            checked: choice.value == value,
          ),
      ],
    );
    return id == null ? null : choices[int.parse(id)];
  }
  return showCupertinoModalPopup<AdaptiveFormChoice<T>>(
    context: context,
    builder: (sheet) => CupertinoActionSheet(
      title: Text(title),
      actions: [
        for (final choice in choices)
          CupertinoActionSheetAction(
            isDefaultAction: choice.value == value,
            onPressed: () => Navigator.of(sheet).pop(choice),
            child: switch (choice.subtitle) {
              final subtitle? when subtitle.isNotEmpty => Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(choice.label),
                  Text(
                    subtitle,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.normal,
                      color: CupertinoColors.secondaryLabel.resolveFrom(sheet),
                    ),
                  ),
                ],
              ),
              _ => Text(choice.label),
            },
          ),
      ],
      cancelButton: CupertinoActionSheetAction(
        onPressed: () => Navigator.of(sheet).pop(),
        child: Text(MaterialLocalizations.of(sheet).cancelButtonLabel),
      ),
    ),
  );
}

/// A navigation bar title that switches among [choices], as iOS apps switch
/// mailboxes or albums from the title: [title] with a chevron under which
/// [showAdaptiveChoiceMenu] opens, titled [menuTitle], [value] checked.
/// iOS only.
class AdaptiveTitleMenu<T> extends StatelessWidget {
  const AdaptiveTitleMenu({
    super.key,
    required this.title,
    required this.menuTitle,
    required this.value,
    required this.choices,
    required this.onChanged,
  });

  final String title;

  /// What the menu chooses, such as "Select router": the action sheet's
  /// title, and what VoiceOver says the title does.
  final String menuTitle;

  final T? value;
  final List<AdaptiveFormChoice<T>> choices;

  /// Called with the choice made, the current one included.
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final titleStyle = CupertinoTheme.of(context).textTheme.navTitleTextStyle;
    return Semantics(
      hint: menuTitle,
      child: CupertinoButton(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        onPressed: () async {
          final chosen = await showAdaptiveChoiceMenu<T>(
            context: context,
            title: menuTitle,
            choices: choices,
            value: value,
          );
          if (chosen != null && context.mounted) onChanged(chosen.value);
        },
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: titleStyle,
              ),
            ),
            const SizedBox(width: 4),
            ExcludeSemantics(
              child: Icon(
                CupertinoIcons.chevron_down,
                size: 13,
                color: CupertinoColors.secondaryLabel.resolveFrom(context),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// A button as a form row, centred: on iOS, a destructive action such as
/// removing what the form edits, in red, as iOS Settings' "Forget This
/// Network". iOS only; Android forms put such actions with their buttons.
class AdaptiveFormButtonRow extends StatelessWidget {
  const AdaptiveFormButtonRow({
    super.key,
    required this.label,
    required this.onPressed,
    this.destructive = false,
  });

  final String label;
  final VoidCallback? onPressed;
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null;
    final color = !enabled
        ? CupertinoColors.tertiaryLabel.resolveFrom(context)
        : destructive
        ? CupertinoColors.systemRed.resolveFrom(context)
        : CupertinoTheme.of(context).primaryColor;
    return Semantics(
      container: true,
      button: true,
      enabled: enabled,
      child: _TappableRow(
        onTap: onPressed,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: _rowHeight),
          child: Center(
            child: Text(
              label,
              style: _bodyStyle(context).copyWith(color: color),
            ),
          ),
        ),
      ),
    );
  }
}

/// A row that acts when tapped, which a hardware keyboard can also reach,
/// with Tab, and act on, with Space or Return, showing where focus is.
class _TappableRow extends StatefulWidget {
  const _TappableRow({required this.onTap, required this.child});

  final VoidCallback? onTap;
  final Widget child;

  @override
  State<_TappableRow> createState() => _TappableRowState();
}

class _TappableRowState extends State<_TappableRow> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final onTap = widget.onTap;
    return FocusableActionDetector(
      enabled: onTap != null,
      actions: {
        ActivateIntent: CallbackAction<ActivateIntent>(
          onInvoke: (_) {
            onTap?.call();
            return null;
          },
        ),
      },
      onShowFocusHighlight: (show) => setState(() => _focused = show),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: _focused
                ? CupertinoColors.systemFill.resolveFrom(context)
                : null,
            borderRadius: BorderRadius.circular(10),
          ),
          child: widget.child,
        ),
      ),
    );
  }
}

/// An on/off setting as a form row.
///
/// On Android, the switch tile luci-mobile's forms used, [description]
/// under its title. On iOS, a row of an [AdaptiveFormSection]: [label] on
/// the left and the switch on the right, the native one on iOS 26, with
/// [description] under the group, as iOS Settings explains a switch. Give a
/// switch with a description a section of its own, so its explanation sits
/// under it.
class AdaptiveFormSwitch extends StatelessWidget implements AdaptiveFormNotes {
  const AdaptiveFormSwitch({
    super.key,
    required this.label,
    required this.value,
    required this.onChanged,
    this.description,
    this.materialContentPadding = EdgeInsets.zero,
    this.materialCheckbox = false,
  });

  final String label;
  final bool value;

  /// Called with the new value; null disables the switch.
  final ValueChanged<bool>? onChanged;

  /// What the setting does.
  final String? description;

  /// The tile's padding on Android.
  final EdgeInsetsGeometry materialContentPadding;

  /// Whether Android shows a checkbox tile rather than a switch tile, for
  /// an option that goes with the rest of the form rather than a setting
  /// of its own. iOS forms use a switch for either.
  final bool materialCheckbox;

  @override
  String get formNoteLabel => label;

  @override
  String? get formNote => description;

  @override
  bool get formNoteIsError => false;

  @override
  Widget build(BuildContext context) {
    if (!PlatformUiCapabilities.isIOS && materialCheckbox) {
      return AdaptiveCheckboxListTile(
        contentPadding: materialContentPadding,
        title: Text(label),
        subtitle: description == null ? null : Text(description!),
        value: value,
        onChanged: onChanged,
      );
    }
    if (!PlatformUiCapabilities.isIOS) {
      return AdaptiveSwitchListTile(
        contentPadding: materialContentPadding,
        title: Text(label),
        subtitle: description == null ? null : Text(description!),
        value: value,
        onChanged: onChanged,
      );
    }
    final change = onChanged;
    // One switch to assistive technology, as a Settings row is; only the
    // switch itself responds to touch.
    return MergeSemantics(
      child: Semantics(
        toggled: value,
        enabled: change != null,
        hint: description,
        onTap: change == null ? null : () => change(!value),
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: _rowHeight),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            child: Row(
              children: [
                Expanded(
                  child: _RowLabel(
                    label,
                    error: false,
                    enabled: change != null,
                  ),
                ),
                const SizedBox(width: 12),
                ExcludeSemantics(
                  child: AdaptiveSwitch(value: value, onChanged: change),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The button at the end of a password field that shows or hides what is
/// typed: an eye on iOS, at a 44 point target, and the Material visibility
/// icon on Android. It shows what tapping it will do, as both platforms do.
class AdaptiveObscureToggle extends StatelessWidget {
  const AdaptiveObscureToggle({
    super.key,
    required this.obscured,
    required this.onPressed,
    this.semanticLabel,
    this.materialOutlined = false,
  });

  /// Whether the field hides its text now.
  final bool obscured;

  /// Whether Android shows the outlined visibility icons.
  final bool materialOutlined;

  final VoidCallback? onPressed;

  /// What the button does, such as "Show password", for assistive
  /// technology (and a tooltip on Android).
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    if (!PlatformUiCapabilities.isIOS) {
      return IconButton(
        icon: Icon(switch ((obscured, materialOutlined)) {
          (true, false) => Icons.visibility,
          (false, false) => Icons.visibility_off,
          (true, true) => Icons.visibility_outlined,
          (false, true) => Icons.visibility_off_outlined,
        }),
        tooltip: semanticLabel,
        onPressed: onPressed,
      );
    }
    return CupertinoButton(
      padding: EdgeInsets.zero,
      minimumSize: const Size.square(44),
      onPressed: onPressed,
      child: Icon(
        obscured ? CupertinoIcons.eye : CupertinoIcons.eye_slash,
        size: 20,
        color: CupertinoColors.secondaryLabel.resolveFrom(context),
        semanticLabel: semanticLabel,
      ),
    );
  }
}

/// A read-only detail as a form row: [label] on the left and [value] on
/// the right in the secondary colour, as iOS Settings shows a fact it does
/// not let you change. On Android, the same two texts in a row; Android
/// forms lay their details out themselves.
class AdaptiveFormValueRow extends StatelessWidget {
  const AdaptiveFormValueRow({
    super.key,
    required this.label,
    required this.value,
    this.selectable = false,
    this.valueColor,
  });

  final String label;
  final String value;

  /// The value's colour where it carries meaning, such as a policy that
  /// accepts or rejects; the secondary colour on iOS otherwise.
  final Color? valueColor;

  /// Whether [value] can be selected and copied, such as a version to paste
  /// into a bug report.
  final bool selectable;

  Widget _value(BuildContext context, TextStyle? style) => selectable
      ? SelectableText(
          value,
          textAlign: TextAlign.end,
          // iOS's body style stands alone (inherit: false), which selectable
          // text accepts only with a baseline.
          style: style?.copyWith(textBaseline: TextBaseline.alphabetic),
        )
      : Text(value, textAlign: TextAlign.end, style: style);

  @override
  Widget build(BuildContext context) {
    if (!PlatformUiCapabilities.isIOS) {
      // No LayoutBuilder here: this row sits inside a Material dialog's
      // IntrinsicWidth, which cannot measure LayoutBuilder children. The
      // label takes its natural width up to half the row and the end-aligned
      // value fills the rest to the trailing edge; a long label wraps.
      return MergeSemantics(
        child: _LabelValueRow(
          label: Text(label),
          value: _value(
            context,
            valueColor == null ? null : TextStyle(color: valueColor),
          ),
        ),
      );
    }
    return MergeSemantics(
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: _rowHeight),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
          child: LayoutBuilder(
            builder: (context, constraints) => Row(
              children: [
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: constraints.maxWidth * 0.5,
                  ),
                  child: _RowLabel(label, error: false, enabled: true),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: _value(
                    context,
                    _bodyStyle(context).copyWith(
                      color:
                          valueColor ??
                          CupertinoColors.secondaryLabel.resolveFrom(context),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// A row that opens more: [label] on the left, the current [value] (if
/// any) in the secondary colour and a chevron on the right, as iOS Settings
/// leads to a sub-page or a picker. Null [onTap] dims it. iOS only; Android
/// pages lay out their own list tiles.
class AdaptiveFormNavigationRow extends StatelessWidget {
  const AdaptiveFormNavigationRow({
    super.key,
    required this.label,
    required this.onTap,
    this.value,
  });

  final String label;
  final String? value;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    final secondary = CupertinoColors.secondaryLabel.resolveFrom(context);
    return Semantics(
      container: true,
      button: true,
      enabled: enabled,
      label: label,
      value: value,
      onTap: onTap,
      excludeSemantics: true,
      child: _TappableRow(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: _rowHeight),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
            child: LayoutBuilder(
              builder: (context, constraints) => Row(
                children: [
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: constraints.maxWidth * 0.5,
                    ),
                    child: _RowLabel(label, error: false, enabled: enabled),
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Text(
                      value ?? '',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.end,
                      style: _bodyStyle(context).copyWith(color: secondary),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Icon(
                    CupertinoIcons.chevron_right,
                    size: 16,
                    color: CupertinoColors.tertiaryLabel.resolveFrom(context),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A list as one scrolling inset group on the grouped background, as iOS
/// Settings lists things: [itemCount] rows from [itemBuilder], built as they
/// scroll into view, with hairlines between them and the group's ends
/// rounded. [header] scrolls above the group. iOS only; Android lists keep
/// their own tiles.
class AdaptiveGroupedListView extends StatelessWidget {
  const AdaptiveGroupedListView({
    super.key,
    required this.itemCount,
    required this.itemBuilder,
    this.header,
    this.separatorIndent = 16,
    this.padding = const EdgeInsets.fromLTRB(16, 16, 16, 28),
    this.physics,
    this.keyboardDismissBehavior = ScrollViewKeyboardDismissBehavior.manual,
  });

  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;

  /// Above the group, such as a note on what the list shows.
  final Widget? header;

  /// Where the hairline between two rows starts: past a row's leading icon,
  /// at its text, as iOS draws it.
  final double separatorIndent;

  /// Around the group, inside the scroll view.
  final EdgeInsets padding;

  final ScrollPhysics? physics;
  final ScrollViewKeyboardDismissBehavior keyboardDismissBehavior;

  @override
  Widget build(BuildContext context) {
    final surface = CupertinoColors.secondarySystemGroupedBackground
        .resolveFrom(context);
    final separator = CupertinoColors.separator.resolveFrom(context);
    final radius = Radius.circular(adaptiveFormCornerRadius);
    final first = header == null ? 0 : 1;
    final last = first + itemCount - 1;
    return ListView.builder(
      padding: padding,
      physics: physics,
      keyboardDismissBehavior: keyboardDismissBehavior,
      itemCount: first + itemCount,
      itemBuilder: (context, i) {
        if (i < first) return header!;
        return ClipRRect(
          borderRadius: BorderRadius.vertical(
            top: i == first ? radius : Radius.zero,
            bottom: i == last ? radius : Radius.zero,
          ),
          child: ColoredBox(
            color: surface,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (i > first)
                  Padding(
                    padding: EdgeInsetsDirectional.only(start: separatorIndent),
                    child: Container(height: 0.5, color: separator),
                  ),
                itemBuilder(context, i - first),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// A row of an iOS list, for [AdaptiveGroupedListView] or an
/// [AdaptiveFormSection]: [leading] (an icon), [title] with [subtitle]
/// under it, [trailing] (a value or a control) at the end with a chevron
/// when [showChevron], and [below] across the row under them all. A row with [onTap] highlights while
/// pressed and reads as a button. iOS only; Android lists keep their tiles.
class AdaptiveListRow extends StatefulWidget {
  const AdaptiveListRow({
    super.key,
    required this.title,
    this.subtitle,
    this.below,
    this.leading,
    this.trailing,
    this.onTap,
    this.showChevron = false,
    this.selected = false,
    this.actions = const [],
    this.destructive = false,
    this.subtitleMaxLines,
    this.enabled = true,
  });

  /// Lines the subtitle may take before it is cut with an ellipsis; null
  /// for as many as it needs.
  final int? subtitleMaxLines;

  /// False for a row that cannot be used here, such as an entry the router
  /// does not support: read by VoiceOver as dimmed. The caller dims it.
  final bool enabled;

  /// Whether the row's action destroys or ends something, such as signing
  /// out: its title in red, as iOS Settings draws "Sign Out".
  final bool destructive;

  /// Buttons at the row's end, such as removing what the row shows. They
  /// sit outside the row's own tap target, so a tap on one never also opens
  /// the row, and VoiceOver and the keyboard reach each on its own.
  final List<Widget> actions;

  final String title;
  final String? subtitle;

  /// Whether this is the one in use among its rows, such as the router the
  /// app is connected to: a check mark in the tint, read as selected.
  final bool selected;

  /// Under the subtitle, such as a bar comparing the row with the others.
  final Widget? below;

  final Widget? leading;
  final Widget? trailing;
  final VoidCallback? onTap;

  /// Whether a chevron says the row opens something.
  final bool showChevron;

  @override
  State<AdaptiveListRow> createState() => _AdaptiveListRowState();
}

class _AdaptiveListRowState extends State<AdaptiveListRow> {
  bool _pressed = false;
  bool _focused = false;

  void _press(bool pressed) {
    if (_pressed != pressed) setState(() => _pressed = pressed);
  }

  @override
  Widget build(BuildContext context) {
    final AdaptiveListRow(
      :title,
      :subtitle,
      :below,
      :leading,
      :trailing,
      :onTap,
      :showChevron,
      :selected,
      :actions,
      :destructive,
      :subtitleMaxLines,
      :enabled,
    ) = widget;
    final secondary = CupertinoColors.secondaryLabel.resolveFrom(context);
    final row = ConstrainedBox(
      constraints: BoxConstraints(minHeight: _rowHeight),
      child: Padding(
        padding: EdgeInsets.fromLTRB(16, 10, actions.isEmpty ? 16 : 4, 10),
        child: Row(
          children: [
            if (leading != null) ...[leading, const SizedBox(width: 12)],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              title,
                              style: _bodyStyle(context).copyWith(
                                color:
                                    (destructive
                                            ? CupertinoColors.systemRed
                                            : CupertinoColors.label)
                                        .resolveFrom(context),
                              ),
                            ),
                            if (subtitle != null) ...[
                              const SizedBox(height: 2),
                              Text(
                                subtitle,
                                maxLines: subtitleMaxLines,
                                overflow: subtitleMaxLines == null
                                    ? null
                                    : TextOverflow.ellipsis,
                                style: _footnoteStyle(context)
                                    .copyWith(fontSize: 15, color: secondary),
                              ),
                            ],
                          ],
                        ),
                      ),
                      if (trailing != null) ...[
                        const SizedBox(width: 12),
                        trailing,
                      ],
                      if (selected) ...[
                        const SizedBox(width: 12),
                        Icon(
                          CupertinoIcons.checkmark_alt,
                          size: 20,
                          color: CupertinoTheme.of(context).primaryColor,
                        ),
                      ],
                      if (showChevron) ...[
                        const SizedBox(width: 8),
                        Icon(
                          CupertinoIcons.chevron_right,
                          size: 15,
                          color: CupertinoColors.tertiaryLabel.resolveFrom(
                            context,
                          ),
                        ),
                      ],
                    ],
                  ),
                  // As wide as the row from the title on, whatever the
                  // trailing value's width, so rows' bars compare.
                  if (below != null) ...[const SizedBox(height: 6), below],
                ],
              ),
            ),
          ],
        ),
      ),
    );
    final Widget content;
    if (onTap == null) {
      content = Semantics(
        container: true,
        selected: selected ? true : null,
        enabled: enabled ? null : false,
        child: row,
      );
    } else {
      content = Semantics(
        container: true,
        button: true,
        selected: selected ? true : null,
        // Reachable and activated from a keyboard, as on iPad or a Mac.
        child: FocusableActionDetector(
          actions: {
            ActivateIntent: CallbackAction<ActivateIntent>(
              onInvoke: (_) {
                onTap();
                return null;
              },
            ),
          },
          onShowFocusHighlight: (focused) {
            if (_focused != focused) setState(() => _focused = focused);
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            onTapDown: (_) => _press(true),
            onTapUp: (_) => _press(false),
            onTapCancel: () => _press(false),
            child: row,
          ),
        ),
      );
    }
    final highlight = _pressed
        ? CupertinoColors.systemGrey4.resolveFrom(context)
        : _focused
        ? CupertinoColors.systemFill.resolveFrom(context)
        : const Color(0x00000000);
    return ColoredBox(
      color: highlight,
      child: actions.isEmpty
          ? content
          : Row(
              children: [
                Expanded(child: content),
                ...actions,
                const SizedBox(width: 8),
              ],
            ),
    );
  }
}

/// A long list of choices as one scrolling inset group, as iOS Settings
/// lists time zones or languages on a page of their own: each choice a row,
/// [value] with a check mark in the tint, built as it scrolls into view.
/// Tapping a row calls [onSelected] with its value. iOS only.
class AdaptiveFormChoiceList<T> extends StatelessWidget {
  const AdaptiveFormChoiceList({
    super.key,
    required this.choices,
    required this.value,
    required this.onSelected,
    this.padding = const EdgeInsets.fromLTRB(16, 8, 16, 28),
  });

  final List<AdaptiveFormChoice<T>> choices;
  final T? value;
  final ValueChanged<T> onSelected;

  /// Around the group, inside the scroll view.
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    final tint = CupertinoTheme.of(context).primaryColor;
    return AdaptiveGroupedListView(
      padding: padding,
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      itemCount: choices.length,
      itemBuilder: (context, i) {
        final choice = choices[i];
        final checked = choice.value == value;
        return Semantics(
          container: true,
          button: true,
          selected: checked,
          child: _TappableRow(
            onTap: () => onSelected(choice.value),
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: _rowHeight),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 11,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        choice.label,
                        style: _bodyStyle(context).copyWith(
                          color: CupertinoColors.label.resolveFrom(context),
                        ),
                      ),
                    ),
                    if (checked) ...[
                      const SizedBox(width: 16),
                      Icon(CupertinoIcons.checkmark_alt, size: 20, color: tint),
                    ],
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
