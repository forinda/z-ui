// SPDX-License-Identifier: MIT

//! Widgets: plain functions that draw into a frame. Each takes the frame,
//! the rectangle it goes in (pixels, from `Layout` or computed), what it
//! shows and its options, then draws, routes its input and describes
//! itself in the semantic tree. Sizes in options are logical pixels (the
//! frame's scale makes them pixels); colors and sizes left null come from
//! the theme. Text is drawn with the frame's faces (`Ui.faces`).
//!
//!     var l: zui.layout.Layout = .init(f.arena);
//!     const row = try l.node(.none, .{ .width = .grow, .height = .grow, .padding = .all(8) });
//!     const name = try l.node(row, .{ .content = try zui.widgets.labelContent(f, "Name", .{}) });
//!     _ = try zui.widgets.spacer(&l, row);
//!     l.solve(.{ .x = 0, .y = 0, .w = f.width, .h = f.height });
//!     try zui.widgets.label(f, l.rect(name), "Name", .{});
//!
//! Design: https://zui.forinda.org/design (a widget is a
//! plain function; bigger widgets call smaller ones).

const label_mod = @import("label.zig");
const icon_mod = @import("icon.zig");
const image_mod = @import("image.zig");
const separator_mod = @import("separator.zig");
const button_mod = @import("button.zig");
const check_mod = @import("check.zig");
const slider_mod = @import("slider.zig");
const text_input_mod = @import("text_input.zig");
const number_mod = @import("number.zig");
const toast_mod = @import("toast.zig");
const text_area_mod = @import("text_area.zig");
const gutter_mod = @import("gutter.zig");
const find_bar_mod = @import("find_bar.zig");
const edit_mod = @import("edit.zig");
const popup_mod = @import("popup.zig");
const pane_mod = @import("pane.zig");
const tabs_mod = @import("tabs.zig");
const list_mod = @import("list.zig");
const table_mod = @import("table.zig");
const palette_mod = @import("palette.zig");
const combobox_mod = @import("combobox.zig");
const menu_mod = @import("menu.zig");
const dialog_mod = @import("dialog.zig");
const tooltip_mod = @import("tooltip.zig");
const window_mod = @import("window.zig");
const badge_mod = @import("badge.zig");
const segmented_mod = @import("segmented.zig");
const color_picker_mod = @import("color_picker.zig");
const date_picker_mod = @import("date_picker.zig");
const time_label_mod = @import("time_label.zig");
const toolbar_mod = @import("toolbar.zig");
const expander_mod = @import("expander.zig");
const view_stack_mod = @import("view_stack.zig");
const navigation_mod = @import("navigation.zig");
const menu_button_mod = @import("menu_button.zig");
const search_field_mod = @import("search_field.zig");
const shortcut_label_mod = @import("shortcut_label.zig");
const shortcut_field_mod = @import("shortcut_field.zig");
const shortcuts_dialog_mod = @import("shortcuts_dialog.zig");
const field_mod = @import("field.zig");
const form_mod = @import("form.zig");
const step_indicator_mod = @import("step_indicator.zig");
const progress_mod = @import("progress.zig");
const rich_label_mod = @import("rich_label.zig");
const info_bar_mod = @import("info_bar.zig");
const preferences_mod = @import("preferences.zig");
const preferences_dialog_mod = @import("preferences_dialog.zig");
const about_mod = @import("about.zig");
const dock_mod = @import("dock.zig");
const dock_layout_mod = @import("dock_layout.zig");

/// The height of a one-line control (button, text field) in pixels, for
/// placing controls by hand.
pub const controlHeight = @import("common.zig").controlHeight;
/// A fixed size for layout (`layout.Content`): a control `w` × `h`
/// pixels, as `fieldContent` takes it.
pub const fixedContent = @import("common.zig").fixedContent;
/// A caret's blink, kept across frames: zui's text fields' and text
/// areas', for a caret an app draws itself.
pub const CaretBlink = @import("common.zig").CaretBlink;
/// Whether to draw an app's own caret this frame, blinking as zui's do.
pub const caretBlink = @import("common.zig").caretBlink;

pub const label = label_mod.label;
pub const labelContent = label_mod.content;
/// `label` without its node: for a caller that describes the text itself
/// (with an id, so other nodes can name it in their relations).
pub const labelDraw = label_mod.draw;
pub const LabelOptions = label_mod.Options;
pub const Align = label_mod.Align;

pub const richLabel = rich_label_mod.richLabel;
pub const richLabelContent = rich_label_mod.content;
pub const RichSpan = rich_label_mod.Span;
pub const RichLabelOptions = rich_label_mod.Options;
pub const RichLabelResult = rich_label_mod.Result;

pub const infoBar = info_bar_mod.infoBar;
pub const infoBarContent = info_bar_mod.content;
pub const InfoBarOptions = info_bar_mod.Options;
pub const InfoBarResult = info_bar_mod.Result;
pub const Severity = info_bar_mod.Severity;

pub const icon = icon_mod.icon;
pub const IconOptions = icon_mod.Options;

pub const image = image_mod.image;
pub const ImageOptions = image_mod.Options;
/// Where an image goes in a rect by its fit (#882).
pub const fitImage = image_mod.fitted;
pub const imageView = @import("image_view.zig").imageView;
pub const ImageViewOptions = @import("image_view.zig").Options;
pub const ImageSource = @import("image_view.zig").Source;
pub const pdfView = @import("pdf_view.zig").pdfView;
pub const PdfView = @import("pdf_view.zig").PdfView;
pub const PdfViewOptions = @import("pdf_view.zig").Options;
pub const preview = @import("preview.zig").preview;
pub const Preview = @import("preview.zig").Preview;
pub const PreviewOptions = @import("preview.zig").Options;
/// #1131: whatever an asset turned out to be, a video or a sound, played.
pub const mediaPlayer = @import("media_player.zig").mediaPlayer;
/// #1137: what an app shows before its document (`start_screen.zig`).
pub const startScreen = @import("start_screen.zig").startScreen;
/// What the start screen shows (`startScreen`).
pub const StartScreenOptions = @import("start_screen.zig").Options;
/// A recent file or pinned place on the start screen.
pub const StartEntry = @import("start_screen.zig").Entry;
/// #1131: a media player's state, kept by the app (`mediaPlayer`).
pub const MediaPlayer = @import("media_player.zig").MediaPlayer;
/// `mediaPlayer`'s options: its label, fit, autoplay.
pub const MediaPlayerOptions = @import("media_player.zig").Options;
pub const Pixels = image_mod.Pixels;
pub const Fit = image_mod.Fit;
pub const animation = image_mod.animation;

pub const separator = separator_mod.separator;
pub const SeparatorOptions = separator_mod.Options;
pub const Axis = separator_mod.Axis;
pub const spacer = separator_mod.spacer;

pub const button = button_mod.button;
pub const iconButton = button_mod.iconButton;
pub const buttonContent = button_mod.content;
pub const ButtonOptions = button_mod.Options;
pub const ButtonKind = button_mod.Kind;

pub const checkbox = check_mod.checkbox;
pub const toggle = check_mod.toggle;
pub const radio = check_mod.radio;
pub const CheckOptions = check_mod.Options;
/// A checkbox's or switch's size for layout (#848).
pub const checkContent = check_mod.content;

pub const slider = slider_mod.slider;
pub const SliderOptions = slider_mod.Options;
pub const progress = progress_mod.progress;
pub const progressRing = progress_mod.progressRing;
pub const spinner = progress_mod.spinner;
pub const ProgressOptions = progress_mod.ProgressOptions;

pub const textInput = text_input_mod.textInput;
pub const TextInputOptions = text_input_mod.Options;
pub const TextInputResult = text_input_mod.Result;
pub const textInputSelectAll = text_input_mod.selectAll;
pub const numberField = number_mod.numberField;
pub const NumberOptions = number_mod.Options;
pub const toasts = toast_mod.toasts;
pub const toastsIn = toast_mod.toastsIn;
pub const Toasts = toast_mod.Toasts;
pub const ToastOptions = toast_mod.ShowOptions;

pub const textArea = text_area_mod.textArea;
pub const TextAreaOptions = text_area_mod.Options;
pub const TextAreaResult = text_area_mod.Result;
pub const TextAreaSpan = text_area_mod.Span;
pub const TextAreaUnderline = text_area_mod.Underline;
/// A text area's underline (straight or wavy) for an app's own text.
pub const drawUnderline = text_area_mod.drawUnderline;
/// The underline metrics a text area draws with, in whole pixels.
pub const underlineMetrics = text_area_mod.underlineMetrics;
/// zui's focus ring for an app's own widget (#1020): the accent, 2
/// logical px just outside the rect, only once the keyboard is in use
/// (`Frame.focusVisible`); `focusEdge` whatever brought the focus (a text
/// control's edge); `focusOutline`/`focusEdgeWith` as a `Style.Outline`
/// says, high contrast's width kept.
pub const focusRing = @import("common.zig").focusRing;
/// An ellipse's fill and border inside a rect, as paths (#1021).
pub const ellipse = @import("ellipse.zig").ellipse;
pub const EllipseOptions = @import("ellipse.zig").Options;
/// A dashed box taking files dropped on it or chosen with its Browse
/// button (#1039).
pub const dropZone = @import("drop_zone.zig").dropZone;
pub const DropZoneOptions = @import("drop_zone.zig").Options;
pub const DropZoneResult = @import("drop_zone.zig").Result;
/// #995: the cues of a subtitle track showing at a time, over a video.
pub const captions = @import("captions.zig").captions;
/// `captions`' options.
pub const CaptionsOptions = @import("captions.zig").Options;
/// #994: a video played in a rect, its controls and captions over it.
pub const videoPlayer = @import("video_player.zig").videoPlayer;
/// #994: a video player's state: its `media.video.Player`, caption track, controls' timing.
pub const VideoView = @import("video_player.zig").VideoView;
/// `videoPlayer`'s options.
pub const VideoOptions = @import("video_player.zig").Options;
/// What a frame of `videoPlayer` asked: fullscreen or back.
pub const VideoResult = @import("video_player.zig").Result;
/// A caption track a player offers: its menu label and cues.
pub const VideoCaptionTrack = @import("video_player.zig").CaptionTrack;
/// #1094: a sound played through `zui.audio` in a rect: play, the time, a seek bar over its levels, volume.
pub const audioPlayer = @import("audio_player.zig").audioPlayer;
/// #1094: an audio player's state: its sound loaded into an `Audio`, its voice, place and volume.
pub const AudioView = @import("audio_player.zig").AudioView;
/// `audioPlayer`'s options.
pub const AudioOptions = @import("audio_player.zig").Options;
pub const focusEdge = @import("common.zig").focusEdge;
pub const focusOutline = @import("common.zig").focusOutline;
pub const focusEdgeWith = @import("common.zig").focusEdgeWith;
/// For an app's own widget (#1041): 0..1 gliding toward 1 while `on`
/// and 0 while not, on the kit's transition (a hover fading, a check
/// coming); `glide` a value to its target the same way; `appear` 0 the
/// first frame it's asked for, rising to 1; `hoverFill` the theme's
/// control color fading to its hover color under the pointer. Each keyed
/// by an id of its own (`Id.of(id, @src(), n)`); all jump under reduced
/// motion.
pub const transition = @import("common.zig").transition;
pub const glide = @import("common.zig").glide;
pub const appear = @import("common.zig").appear;
pub const hoverFill = @import("common.zig").hoverFill;
/// Whether the frame's event `n` (a key or text) goes to the widget
/// `id`, whose `interact` gave `i` (#1041): the focused one when it came.
pub const sentTo = @import("common.zig").sentTo;
pub const TextAreaSelection = text_area_mod.Selection;
pub const TextAreaVisible = text_area_mod.Visible;
pub const TextAreaFold = text_area_mod.Fold;
pub const TextAreaFoldToggle = text_area_mod.FoldToggle;
pub const TextAreaAtomic = text_area_mod.Atomic;
/// Most carets a text area holds.
pub const text_area_max_carets = text_area_mod.max_carets;
pub const VisibleLine = text_area_mod.VisibleLine;
pub const gutter = gutter_mod.gutter;
pub const gutterWidth = gutter_mod.gutterWidth;
pub const gutterContent = gutter_mod.gutterContent;
pub const GutterOptions = gutter_mod.Options;
pub const GutterResult = gutter_mod.Result;
pub const GutterMarker = gutter_mod.Marker;
pub const GutterMark = gutter_mod.Mark;
pub const GutterChange = gutter_mod.Change;
pub const GutterClick = gutter_mod.Click;
pub const GutterPart = gutter_mod.Part;
pub const findBar = find_bar_mod.findBar;
pub const findBarContent = find_bar_mod.content;
pub const findBarField = find_bar_mod.fieldOf;
pub const findBarShow = find_bar_mod.showAt;
pub const findBarOwns = find_bar_mod.owns;
pub const findBarTakes = find_bar_mod.takes;
pub const FindBarPlace = find_bar_mod.Place;
pub const Find = find_bar_mod.Find;
pub const FindBarOptions = find_bar_mod.Options;
pub const FindBarResult = find_bar_mod.Result;
pub const FindCount = find_bar_mod.Count;
pub const FindChange = find_bar_mod.Change;
pub const TextHistory = edit_mod.TextHistory;

pub const beginPopup = popup_mod.beginPopup;
pub const PopupView = popup_mod.PopupView;
pub const PopupOptions = popup_mod.Options;
pub const place = popup_mod.place;
pub const Side = popup_mod.Side;

pub const split = pane_mod.split;
pub const SplitOptions = pane_mod.SplitOptions;
pub const splitN = pane_mod.splitN;
pub const Pane = pane_mod.Pane;
pub const SplitNOptions = pane_mod.SplitNOptions;
pub const panel = pane_mod.panel;
pub const beginPanel = pane_mod.beginPanel;
pub const PanelView = pane_mod.PanelView;

// Dock areas (#749): panels as tabs in areas along the window's left,
// right and bottom edges, around a center the app builds.
/// The app's dock: its panels and each edge's area (`dock.zig`).
pub const Dock = dock_mod.Dock;
/// A panel of a `Dock`: id, title, icon, badge, the edge it is on.
pub const DockPanel = dock_mod.Panel;
/// One edge's area: shown, its share of the window, panel, maximized.
pub const DockArea = dock_mod.Area;
/// Left, right or bottom.
pub const DockEdge = dock_mod.Edge;
/// How a `Dock` is built (minimum size, cap, strip actions).
pub const DockOptions = dock_mod.Options;
/// The app's buttons in an area's strip for its shown panel (#947).
pub const DockStripActions = dock_mod.StripActions;
/// A dock being built: its center, then each area (`next`).
pub const DockView = dock_mod.DockView;
/// Starts a `Dock` in a rect (`dock.beginDock`).
pub const beginDock = dock_mod.beginDock;
// Dock layouts (#231, #232): a tree of splits and tab stacks, tabs
// dragged to dock, panels detached into windows.
/// The tree of splits and stacks the app keeps (`dock_layout.zig`).
pub const DockLayout = dock_layout_mod.DockLayout;
/// Where a panel docks beside a node, or into it (`center`).
pub const DockSide = dock_layout_mod.Side;
/// What the keyboard asks of the focused stack (focus, split, join,
/// detach).
pub const DockCommand = dock_layout_mod.Command;
/// How a `DockLayout` is built (minimum pane, edge band).
pub const DockLayoutOptions = dock_layout_mod.Options;
/// Starts a `DockLayout` in a rect (`dock_layout.beginDockLayout`).
pub const beginDockLayout = dock_layout_mod.beginDockLayout;
/// A detached window's layout and size, as the app saves it.
pub const DockDetached = dock_layout_mod.Detached;
/// Writes the main layout, the detached windows' and the homes as
/// text, to save; it opens nothing (`dock_layout.writeWindows`).
pub const writeDockWindows = dock_layout_mod.writeWindows;
/// Reads that text back into layouts for the app to open windows for;
/// it opens nothing (`dock_layout.parseWindows`).
pub const parseDockWindows = dock_layout_mod.parseWindows;
pub const PanelOptions = pane_mod.PanelOptions;
pub const statusBar = pane_mod.statusBar;

pub const badge = badge_mod.badge;
pub const Badge = badge_mod.Badge;
pub const BadgeOptions = badge_mod.Options;

pub const segmented = segmented_mod.segmented;
/// A segmented control's size for layout (#848).
pub const segmentedContent = segmented_mod.content;
pub const SegmentedOptions = segmented_mod.Options;
pub const toggleButton = segmented_mod.toggleButton;
pub const toggleGroup = segmented_mod.toggleGroup;
pub const ToggleOptions = segmented_mod.ToggleOptions;
pub const colorPicker = color_picker_mod.colorPicker;
pub const colorButton = color_picker_mod.colorButton;
pub const colorPickerContent = color_picker_mod.content;
pub const ColorPickerOptions = color_picker_mod.Options;
pub const ColorPickerResult = color_picker_mod.Result;
pub const ColorSwatch = color_picker_mod.Swatch;
pub const parseColor = color_picker_mod.parse;
pub const formatColor = color_picker_mod.format;
pub const calendar = date_picker_mod.calendar;
pub const calendarContent = date_picker_mod.calendarContent;
pub const dateField = date_picker_mod.dateField;
pub const timeField = date_picker_mod.timeField;
pub const dateFieldContent = date_picker_mod.dateFieldContent;
pub const timeFieldContent = date_picker_mod.timeFieldContent;
pub const DateOptions = date_picker_mod.Options;
/// A date field's hint, for its `beginField`: "For example, 27 March 2027, tomorrow or next Friday".
pub const date_field_hint = date_picker_mod.date_field_hint;
pub const DateResult = date_picker_mod.Result;
pub const TimeOptions = date_picker_mod.TimeOptions;
/// When something happened, relative to now ("5 minutes ago", "Yesterday at 14:05"), kept current.
pub const timeLabel = time_label_mod.timeLabel;
/// A time label's size, for layout.
pub const timeLabelContent = time_label_mod.content;
/// How a time label reads and is drawn.
pub const TimeLabelOptions = time_label_mod.Options;
/// Which text a time label shows: `ago` or `calendar`.
pub const TimeLabelKind = time_label_mod.Kind;

pub const toolbar = toolbar_mod.toolbar;
pub const ToolbarItem = toolbar_mod.Item;
pub const ToolbarOptions = toolbar_mod.Options;

pub const beginExpander = expander_mod.beginExpander;
pub const Expander = expander_mod.Expander;
pub const ExpanderOptions = expander_mod.Options;
pub const beginField = field_mod.beginField;
pub const fieldContent = field_mod.content;
pub const fieldLabelContent = field_mod.labelContent;
pub const Field = field_mod.Field;
pub const FieldOptions = field_mod.Options;
/// The room a field keeps around its control, above and below.
pub const fieldMargins = field_mod.margins;
pub const FieldState = field_mod.FieldState;
pub const ShowError = field_mod.Show;
/// A form's errors listed in an `alert`, each focusing its field
/// (`zui.Form`).
pub const formErrors = form_mod.formErrors;
/// The error summary's size for layout: as tall as its lines.
pub const formErrorsContent = form_mod.formErrorsContent;
pub const FormErrorsOptions = form_mod.SummaryOptions;
/// A multi-step form's steps in a row: done, with errors, current,
/// upcoming; earlier ones clicked to go back.
pub const stepIndicator = step_indicator_mod.stepIndicator;
pub const StepIndicatorOptions = step_indicator_mod.Options;
pub const beginAccordion = expander_mod.beginAccordion;
pub const Accordion = expander_mod.Accordion;
pub const AccordionOptions = expander_mod.AccordionOptions;
/// Pages that take turns in one place, with a transition, and a switcher
/// for them (`view_stack.zig`, #677).
pub const beginViewStack = view_stack_mod.beginViewStack;
pub const ViewStack = view_stack_mod.ViewStack;
pub const ViewStackOptions = view_stack_mod.Options;
pub const ViewStackPage = view_stack_mod.Page;
pub const ViewStackTransition = view_stack_mod.Transition;
pub const viewStackPageId = view_stack_mod.pageId;
pub const viewSwitcher = view_stack_mod.viewSwitcher;
pub const SwitcherKind = view_stack_mod.SwitcherKind;
pub const ViewSwitcherOptions = view_stack_mod.SwitcherOptions;
/// Pages pushed and popped with a back button (`navigation.zig`, #678).
pub const Navigation = navigation_mod.Navigation;
pub const NavigationView = navigation_mod.NavigationView;
pub const NavigationOptions = navigation_mod.Options;
pub const beginNavigationView = navigation_mod.beginNavigationView;
/// Whether a widget had a region last frame within a rect: keys for a
/// view its focus is in.
pub const navigationWithin = navigation_mod.within;
/// `navigationWithin`, not in a modal opened over the view above `anchor`.
pub const navigationWithinBelow = navigation_mod.withinBelow;
/// A button opening a menu, and a split button (`menu_button.zig`, #679).
pub const menuButton = menu_button_mod.menuButton;
pub const splitButton = menu_button_mod.splitButton;
pub const MenuButtonOptions = menu_button_mod.Options;
pub const SplitButtonResult = menu_button_mod.SplitResult;
/// A search field: icon, clear button, its change after a short delay (`search_field.zig`, #680).
pub const searchField = search_field_mod.searchField;
pub const SearchFieldOptions = search_field_mod.Options;
pub const SearchFieldResult = search_field_mod.Result;
/// Keys drawn as key caps (`shortcut_label.zig`, #681).
pub const shortcutLabel = shortcut_label_mod.shortcutLabel;
pub const shortcutLabelContent = shortcut_label_mod.content;
pub const ShortcutLabelOptions = shortcut_label_mod.Options;
/// A field recording a shortcut as it's pressed (`shortcut_field.zig`,
/// #1044).
pub const shortcutField = shortcut_field_mod.shortcutField;
pub const ShortcutFieldOptions = shortcut_field_mod.Options;
pub const ShortcutFieldResult = shortcut_field_mod.Result;
pub const ShortcutChord = shortcut_field_mod.Chord;
/// The app's keys in a dialog, from its actions (`shortcuts_dialog.zig`, #682).
pub const shortcutsDialog = shortcuts_dialog_mod.shortcutsDialog;
pub const ShortcutsSection = shortcuts_dialog_mod.Section;
pub const ShortcutsDialogOptions = shortcuts_dialog_mod.Options;

/// A settings page's group of rows (switch, combo, entry, spin,
/// expander, action and button rows), as libadwaita's.
pub const beginPreferencesGroup = preferences_mod.beginPreferencesGroup;
pub const preferencesGroupContent = preferences_mod.preferencesGroupContent;
pub const PreferencesGroup = preferences_mod.Group;
pub const PreferencesGroupOptions = preferences_mod.GroupOptions;
/// An expander row a preferences group began (`PreferencesGroup.beginExpanderRow`).
pub const PreferencesExpanderRow = preferences_mod.ExpanderRow;
/// An app's settings by page in a dialog, with a sidebar and a search
/// over every row (`preferences_dialog.zig`, #698).
pub const beginPreferencesDialog = preferences_dialog_mod.beginPreferencesDialog;
/// A preferences dialog being built: `next` gives the page to build.
pub const PreferencesDialog = preferences_dialog_mod.PreferencesDialog;
/// The dialog's state, kept by the app: the page shown, its sub-pages,
/// the search.
pub const Preferences = preferences_dialog_mod.Preferences;
/// A page: name, title, icon and the rows its search finds.
pub const PreferencesPage = preferences_dialog_mod.Page;
/// A row the search finds: title and subtitle.
pub const PreferencesSearchRow = preferences_dialog_mod.SearchRow;
/// How a preferences dialog is built: key and title.
pub const PreferencesDialogOptions = preferences_dialog_mod.Options;
pub const PreferenceRowOptions = preferences_mod.RowOptions;
pub const PreferenceRowSuffix = preferences_mod.Suffix;
pub const SpinRange = preferences_mod.Spin;
/// An app's about dialog: name, version, credits, licenses (zui's own
/// notices included), release notes.
pub const aboutDialog = about_mod.aboutDialog;
pub const About = about_mod.About;
pub const AboutOptions = about_mod.AboutOptions;
pub const AboutResult = about_mod.AboutResult;
/// zui's third-party notices, embedded (what the about dialog shows).
pub const notices = about_mod.notices;
pub const Notice = about_mod.Notice;

pub const tabs = tabs_mod.tabs;
pub const TabsOptions = tabs_mod.Options;
/// `tabs` that close and move: what was closed and moved, in a result.
pub const tabBar = tabs_mod.tabBar;
pub const TabsResult = tabs_mod.Result;
pub const TabMove = tabs_mod.Move;
/// The tab chosen after one is closed.
pub const tabAfterClose = tabs_mod.afterClose;
/// The drag kind a tab strip's tabs carry (#1071): give it to
/// `Frame.dropTarget` to take a tab dropped outside its strip (another
/// strip, an editor area's side, a panel).
pub const tab_drag_kind = tabs_mod.tab_kind;
/// What a tab's drag carries: its strip (`TabsResult.strip`), its index
/// and its `TabsOptions.tags` entry, `no_tag` without one.
pub const TabDrag = tabs_mod.TabDrag;
/// A tab drag's tag when its strip gave none.
pub const no_tag = tabs_mod.no_tag;
/// The tab a drop's payload carries (`Drop.payload`), null when it isn't a
/// strip's tab.
pub const tabDragOf = tabs_mod.tabDragOf;

pub const beginList = list_mod.beginList;
pub const List = list_mod.List;
pub const ListRow = list_mod.Row;
pub const ListOptions = list_mod.Options;
pub const ListResult = list_mod.Result;
pub const ListMove = list_mod.Move;
pub const beginTable = table_mod.beginTable;
pub const Table = table_mod.Table;
pub const TableRow = table_mod.Row;
pub const TableOptions = table_mod.Options;
pub const TableResult = table_mod.Result;
pub const Column = table_mod.Column;
pub const ColumnWidth = table_mod.Width;
pub const Sort = table_mod.Sort;
pub const Selection = table_mod.Selection;

pub const palette = palette_mod.palette;
pub const PaletteItem = palette_mod.Item;
pub const PaletteOptions = palette_mod.Options;
pub const paletteFieldId = palette_mod.fieldId;

test "#1020: an app's own widget draws zui's focus ring: only once the keyboard is in use; its edge whatever brought the focus" {
    const std = @import("std");
    const Rect = @import("../render/DrawList.zig").Rect;
    const t_ui = @import("test_ui.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const box: Rect = .{ .x = 20, .y = 20, .w = 60, .h = 30 };
    // No key yet: the ring hides, the edge shows.
    var f = try t.frame(120, 80, 1);
    try focusRing(&f, box, 4);
    try std.testing.expect(!t_ui.ringed(&f, null));
    try focusEdge(&f, box, 4);
    try std.testing.expect(t_ui.ringed(&f, box));
    try f.end();
    // Always shown: the ring too, around the box, at the scale.
    t.ui.focus_visible = .always;
    var g = try t.frame(240, 160, 2);
    const big: Rect = .{ .x = 40, .y = 40, .w = 120, .h = 60 };
    try focusRing(&g, big, 8);
    try std.testing.expect(t_ui.ringed(&g, big));
    const b = t_ui.first(&g, .border).?;
    try std.testing.expectEqual(@as(f32, 4), b.width);
    try std.testing.expectEqual(big.x - 4, b.bounds.x);
    try g.end();
}

test "golden: the basic widgets laid out together, dark and light" {
    const std = @import("std");
    const t_ui = @import("test_ui.zig");
    const golden = @import("../render/golden.zig");
    const layout = @import("../core/layout.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    for ([_]@import("../core/theme.zig").Theme{ .dark, .light }, 0..) |theme, k| {
        t.ui.theme = theme;
        var f = try t.frame(240, 120, 1);
        var l: layout.Layout = .init(f.arena);
        const col = try l.node(.none, .{ .dir = .column, .width = .grow, .height = .grow, .padding = .all(8), .gap = 4 });
        const row = try l.node(col, .{ .width = .grow, .height = .fixed(20), .gap = 4 });
        const star = try l.node(row, .{ .width = .fixed(20), .height = .grow });
        const title = try l.node(row, .{ .height = .grow, .content = try labelContent(&f, "Widgets", .{}) });
        _ = try spacer(&l, row);
        const pic = try l.node(row, .{ .width = .fixed(30), .height = .grow });
        const line = try l.node(col, .{ .width = .grow, .height = .fixed(5) });
        const body = try l.node(col, .{ .width = .grow, .height = .grow, .content = try labelContent(&f, "A label that wraps onto a second line.", .{ .wrap = true }) });
        const cut = try l.node(col, .{ .width = .fixed(120), .height = .fixed(18) });
        l.solve(.{ .x = 0, .y = 0, .w = f.width, .h = f.height });
        try icon(&f, l.rect(star), 0x2605, .{ .label = "Star", .color = f.theme.colors.accent });
        try label(&f, l.rect(title), "Widgets", .{});
        const px = [_]u32{ 0xffff0000, 0xff00ff00, 0xff0000ff, 0xffffffff };
        try image(&f, l.rect(pic), .{ .pixels = &px, .width = 2, .height = 2 }, .{ .filter = .nearest, .label = "Swatch" });
        try separator(&f, l.rect(line), .{});
        try label(&f, l.rect(body), "A label that wraps onto a second line.", .{ .wrap = true, .color = f.theme.colors.text_muted });
        try label(&f, l.rect(cut), "Cut short with an ellipsis", .{});
        const b = try t.render(&f);
        defer std.testing.allocator.free(b.pixels);
        if (k == 0) try golden.expectMatches(b, "widgets_basic_dark") else try golden.expectMatches(b, "widgets_basic_light");
    }
}

test "golden: the controls, dark and light, the first button focused" {
    const std = @import("std");
    const t_ui = @import("test_ui.zig");
    const golden = @import("../render/golden.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    for ([_]@import("../core/theme.zig").Theme{ .dark, .light }, 0..) |theme, k| {
        t.ui.theme = theme;
        for (0..2) |frame| {
            if (k == 0 and frame == 1) t_ui.key(&t.ui, .tab); // focus stays for light
            var f = try t.frame(240, 150, 1);
            try controls(&f);
            if (frame == 0) continue;
            const b = try t.render(&f);
            defer std.testing.allocator.free(b.pixels);
            if (k == 0) try golden.expectMatches(b, "widgets_controls_dark") else try golden.expectMatches(b, "widgets_controls_light");
        }
    }
}

test "golden: the controls in high contrast, dark and light, the first button focused" {
    const std = @import("std");
    const t_ui = @import("test_ui.zig");
    const golden = @import("../render/golden.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.high_contrast = true;
    for ([_]@import("../core/theme.zig").Theme{ .dark, .light }, 0..) |theme, k| {
        t.ui.theme = theme;
        for (0..2) |frame| {
            if (k == 0 and frame == 1) t_ui.key(&t.ui, .tab);
            var f = try t.frame(240, 150, 1);
            try std.testing.expectEqual(.aaa, f.theme.level);
            try controls(&f);
            if (frame == 0) continue;
            const b = try t.render(&f);
            defer std.testing.allocator.free(b.pixels);
            if (k == 0) try golden.expectMatches(b, "widgets_controls_high_contrast_dark") else try golden.expectMatches(b, "widgets_controls_high_contrast_light");
        }
    }
}

test "#416: every control with an Options.style draws in the style's colors, and only itself" {
    const std = @import("std");
    const t_ui = @import("test_ui.zig");
    const Rect = @import("../render/DrawList.zig").Rect;
    const Color = @import("../render/color.zig").Color;
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.contrast_warned.len = @TypeOf(t.ui.contrast_warned).max; // one color for all: no warnings wanted here
    const x: Color = .hex(0x123456);
    var all: @import("../core/theme.zig").ColorOverrides = .{};
    inline for (@typeInfo(@TypeOf(all)).@"struct".field_names) |n| @field(all, n) = x;
    const st: @import("../core/Ui.zig").Style = .{ .colors = all };
    var f = try t.frame(300, 300, 1);
    const app = f.theme;
    const r: Rect = .{ .x = 10, .y = 10, .w = 200, .h = 28 };
    var on = false;
    var v: f32 = 0.5;
    var n: f64 = 3;
    var choice: usize = 0;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    const labels = [_][]const u8{ "One", "Two" };
    for (0..14) |k| {
        const from = f.list.commands.items.len;
        switch (k) {
            0 => _ = try button(&f, @src(), r, "B", .{ .style = st }),
            1 => _ = try iconButton(&f, @src(), r, '+', "Add", .{ .style = st }),
            2 => _ = try checkbox(&f, @src(), r, "C", &on, .{ .style = st }),
            3 => _ = try toggle(&f, @src(), r, "T", &on, .{ .style = st }),
            4 => _ = try radio(&f, @src(), r, "R", &choice, 1, .{ .style = st }),
            5 => _ = try slider(&f, @src(), r, "S", &v, 0, 1, .{ .style = st }),
            6 => _ = try numberField(&f, @src(), r, &n, .{ .style = st }),
            7 => _ = try textInput(&f, @src(), r, std.testing.allocator, &text, .{ .style = st }),
            8 => _ = try textArea(&f, @src(), r, std.testing.allocator, &text, .{ .style = st }),
            9 => _ = try tabs(&f, @src(), r, &labels, &choice, .{ .style = st }),
            10 => _ = try segmented(&f, @src(), r, &labels, &choice, .{ .style = st }),
            11 => _ = try toggleButton(&f, @src(), r, "G", &on, .{ .style = st }),
            13 => _ = try richLabel(&f, @src(), r, "Rich", &.{.{ .start = 0, .end = 4, .link = "x" }}, .{ .style = st }),
            12 => {
                var l = try beginList(&f, @src(), .{ .x = 10, .y = 10, .w = 200, .h = 100 }, 3, &choice, .{ .style = st });
                while (try l.next()) |_| {}
                _ = try l.end();
            },
            else => unreachable,
        }
        var seen = false;
        for (f.list.commands.items[from..]) |c| switch (c) {
            .rect => |q| seen = seen or std.meta.eql(q.color, x),
            .border => |q| seen = seen or std.meta.eql(q.color, x),
            .glyph => |q| seen = seen or std.meta.eql(q.color, x),
            .line => |q| seen = seen or std.meta.eql(q.color, x),
            .path => |q| seen = seen or (q.paint == .solid and std.meta.eql(q.paint.solid, x)),
            else => {},
        };
        if (!seen) std.debug.print("control {d} drew nothing in its style's color\n", .{k});
        try std.testing.expect(seen);
        try std.testing.expectEqual(app, f.theme);
    }
    try f.end();
}

test "#416 golden: a destructive button, a sidebar in another tone and a region in the other theme; dark, light, high contrast" {
    const std = @import("std");
    const t_ui = @import("test_ui.zig");
    const golden = @import("../render/golden.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const names = .{ "styles_dark", "styles_light", "styles_high_contrast_dark", "styles_high_contrast_light" };
    inline for (names, 0..) |name, k| {
        t.ui.theme = if (k % 2 == 0) .dark else .light;
        t.ui.high_contrast = k >= 2;
        var f = try t.frame(300, 150, 1);
        try styled(&f);
        const warned = t.ui.contrast_warned.len;
        const b = try t.render(&f);
        defer std.testing.allocator.free(b.pixels);
        try std.testing.expectEqual(0, warned); // every style here reads
        try golden.expectMatches(b, name);
    }
}

/// What the styles golden draws: a sidebar panel in a deeper tone with
/// a checkbox and a destructive button (red as its accent, rounder), and a region in the other theme with a button and a
/// field, its text larger.
fn styled(f: *@import("../core/Ui.zig").Frame) !void {
    const std = @import("std");
    const Rect = @import("../render/DrawList.zig").Rect;
    const Theme = @import("../core/theme.zig").Theme;
    const r = struct {
        fn at(x: f32, y: f32, w: f32, h: f32) Rect {
            return .{ .x = x, .y = y, .w = w, .h = h };
        }
    }.at;
    const dark = f.theme.scheme == .dark;
    const Color = @import("../render/color.zig").Color;
    // Mocha's crust on dark; on light a paler surface (Latte's crust is
    // too dark for its borders, 2.99:1).
    const tone: Color = if (dark) .hex(0x11111b) else .hex(0xfafafc);
    // Mocha red; Latte red darkened to 4.5:1 on control.
    const red: Color = if (dark) .hex(0xf38ba8) else .hex(0xa00c2c);
    const pnl = try beginPanel(f, r(0, 0, 130, 150), .{ .title = "Sidebar", .style = .{ .colors = .{ .surface = tone }, .radius = 0 } });
    const side = pnl.rect;
    var on = true;
    _ = try checkbox(f, @src(), r(side.x, side.y, side.w, 22), "Synced", &on, .{});
    _ = try button(f, @src(), r(side.x, side.y + 30, side.w, 28), "Delete", .{ .kind = .primary, .style = .{ .colors = .{ .accent = red }, .radius = 14 } });
    pnl.end();
    try f.pushTheme(if (dark) Theme.light else Theme.dark);
    try f.draw(.{ .rect = .{ .bounds = r(140, 0, 160, 150), .color = f.theme.colors.background } });
    _ = try button(f, @src(), r(150, 10, 100, 28), "Other", .{});
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    try text.appendSlice(std.testing.allocator, "Large");
    _ = try textInput(f, @src(), r(150, 50, 140, 36), std.testing.allocator, &text, .{ .style = .{ .text_size = 20, .padding = 12 } });
    f.pop();
}

fn controls(f: *@import("../core/Ui.zig").Frame) !void {
    const Rect = @import("../render/DrawList.zig").Rect;
    const r = struct {
        fn at(x: f32, y: f32, w: f32, h: f32) Rect {
            return .{ .x = x, .y = y, .w = w, .h = h };
        }
    }.at;
    _ = try button(f, @src(), r(10, 10, 70, 28), "Cancel", .{});
    _ = try button(f, @src(), r(88, 10, 70, 28), "Save", .{ .kind = .primary });
    _ = try iconButton(f, @src(), r(166, 10, 28, 28), '+', "Add", .{});
    _ = try button(f, @src(), r(200, 10, 30, 28), "No", .{ .disabled = true });
    var yes = true;
    var no = false;
    _ = try checkbox(f, @src(), r(10, 46, 100, 22), "Checked", &yes, .{});
    _ = try checkbox(f, @src(), r(120, 46, 110, 22), "Unchecked", &no, .{});
    _ = try toggle(f, @src(), r(10, 72, 100, 22), "On", &yes, .{});
    _ = try toggle(f, @src(), r(120, 72, 110, 22), "Off", &no, .{});
    const Size = enum { small, large };
    var size: Size = .large;
    _ = try radio(f, @src(), r(10, 98, 100, 22), "Small", &size, .small, .{});
    _ = try radio(f, @src(), r(120, 98, 110, 22), "Large", &size, .large, .{});
    var v: f32 = 4;
    _ = try slider(f, @src(), r(10, 124, 100, 20), "Volume", &v, 0, 10, .{});
    try progress(f, r(120, 130, 110, 8), 0.6, .{ .label = "Indexing" });
}

test "golden: text fields, dark and light: placeholder, a selection, disabled" {
    const std = @import("std");
    const t_ui = @import("test_ui.zig");
    const golden = @import("../render/golden.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const gpa = std.testing.allocator;
    var empty: std.ArrayList(u8) = .empty;
    var some: std.ArrayList(u8) = .empty;
    defer some.deinit(gpa);
    try some.appendSlice(gpa, "Selected text");
    var off: std.ArrayList(u8) = .empty;
    defer off.deinit(gpa);
    try off.appendSlice(gpa, "Disabled");
    for ([_]@import("../core/theme.zig").Theme{ .dark, .light }, 0..) |theme, k| {
        t.ui.theme = theme;
        for (0..3) |frame| {
            if (k == 0 and frame == 1) t_ui.click(&t.ui, 200, 55); // the second field, at its end
            if (k == 0 and frame == 2) t_ui.keyWith(&t.ui, .left, .{ .ctrl = true, .shift = true });
            var f = try t.frame(240, 120, 1);
            _ = try textInput(&f, @src(), .{ .x = 10, .y = 10, .w = 220, .h = 30 }, gpa, &empty, .{ .placeholder = "Search" });
            _ = try textInput(&f, @src(), .{ .x = 10, .y = 45, .w = 220, .h = 30 }, gpa, &some, .{});
            _ = try textInput(&f, @src(), .{ .x = 10, .y = 80, .w = 220, .h = 30 }, gpa, &off, .{ .disabled = true });
            if (frame < 2) continue;
            const b = try t.render(&f);
            defer gpa.free(b.pixels);
            if (k == 0) try golden.expectMatches(b, "widgets_text_input_dark") else try golden.expectMatches(b, "widgets_text_input_light");
        }
    }
}

test "golden: a popup over what's built after it, dark and light" {
    const std = @import("std");
    const t_ui = @import("test_ui.zig");
    const golden = @import("../render/golden.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    for ([_]@import("../core/theme.zig").Theme{ .dark, .light }, 0..) |theme, k| {
        t.ui.theme = theme;
        // Opened, then once it has faded in (#413): the settled look.
        var f: @import("../core/Ui.zig").Frame = undefined;
        for (0..2) |n| {
            t.ui.clock_ms += 1000 * @as(i64, @intCast(n));
            f = try t.frame(240, 140, 1);
            const at: @import("../render/DrawList.zig").Rect = .{ .x = 10, .y = 10, .w = 70, .h = 28 };
            var open = true;
            _ = try button(&f, @src(), at, "Sort", .{});
            if (try beginPopup(&f, @src(), &open, at, 120, 64, .{ .label = "Sort by" })) |pop| {
                const in = pop.rect;
                const Order = enum { name, date };
                var order: Order = .date;
                _ = try radio(&f, @src(), .{ .x = in.x, .y = in.y, .w = in.w, .h = 28 }, "Name", &order, .name, .{});
                _ = try radio(&f, @src(), .{ .x = in.x, .y = in.y + 28, .w = in.w, .h = 28 }, "Date", &order, .date, .{});
                try pop.end();
            }
            try label(&f, .{ .x = 10, .y = 44, .w = 220, .h = 90 }, "Text built after the popup, drawn beneath it.", .{ .wrap = true });
            if (n == 0) try f.end();
        }
        const b = try t.render(&f);
        defer std.testing.allocator.free(b.pixels);
        if (k == 0) try golden.expectMatches(b, "widgets_popup_dark") else try golden.expectMatches(b, "widgets_popup_light");
    }
}

test "golden: a workbench: split, panel, tabs, status bar, dark and light" {
    const std = @import("std");
    const t_ui = @import("test_ui.zig");
    const golden = @import("../render/golden.zig");
    const Rect = @import("../render/DrawList.zig").Rect;
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    for ([_]@import("../core/theme.zig").Theme{ .dark, .light }, 0..) |theme, k| {
        t.ui.theme = theme;
        var f = try t.frame(320, 180, 1);
        var side: f32 = 0.3;
        const sides = try split(&f, @src(), .{ .x = 0, .y = 0, .w = 320, .h = 156 }, .row, &side, .{ .min_a = 80 });
        const files = try panel(&f, sides[0], .{ .title = "Files" });
        try label(&f, .{ .x = files.x, .y = files.y, .w = files.w, .h = 20 }, "main.zig", .{ .color = f.theme.colors.text_muted });
        try label(&f, .{ .x = files.x, .y = files.y + 20, .w = files.w, .h = 20 }, "Ui.zig", .{ .color = f.theme.colors.text_muted });
        var tab: usize = 1;
        const right = sides[1];
        _ = try tabs(&f, @src(), .{ .x = right.x, .y = right.y, .w = right.w, .h = 32 }, &.{ "main.zig", "Ui.zig" }, &tab, .{});
        try separator(&f, .{ .x = right.x, .y = right.y + 32, .w = right.w, .h = 1 }, .{});
        const body: Rect = .{ .x = right.x + 8, .y = right.y + 40, .w = right.w - 16, .h = 100 };
        try label(&f, body, "The editor goes here.", .{ .wrap = true });
        try statusBar(&f, .{ .x = 0, .y = 156, .w = 320, .h = 24 }, &.{ "main", "UTF-8" }, &.{"Ln 1, Col 1"});
        const b = try t.render(&f);
        defer std.testing.allocator.free(b.pixels);
        if (k == 0) try golden.expectMatches(b, "widgets_workbench_dark") else try golden.expectMatches(b, "widgets_workbench_light");
    }
}

test "golden: a tree list, a row selected and focused, dark and light" {
    const std = @import("std");
    const t_ui = @import("test_ui.zig");
    const golden = @import("../render/golden.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const names = [_][]const u8{ "src", "ui", "list.zig", "editor", "build.zig" };
    const depths = [_]usize{ 0, 1, 2, 1, 0 };
    const nodes = [_]ListRow.Node{ .open, .open, .leaf, .closed, .leaf };
    for ([_]@import("../core/theme.zig").Theme{ .dark, .light }, 0..) |theme, k| {
        t.ui.theme = theme;
        var sel: usize = 2;
        // Two frames: the first takes focus (Tab), the second shows it.
        for (0..2) |n| {
            if (n == 1) t_ui.key(&t.ui, .tab);
            var f = try t.frame(200, 130, 1);
            var l = try beginList(&f, @src(), .{ .x = 0, .y = 0, .w = 200, .h = 130 }, names.len, &sel, .{ .label = "Files", .tree = true });
            while (try l.next()) |row| {
                try label(&f, try row.disclosure(depths[row.index], nodes[row.index]), names[row.index], .{});
            }
            _ = try l.end();
            if (n == 0) {
                try f.end();
                continue;
            }
            const b = try t.render(&f);
            defer std.testing.allocator.free(b.pixels);
            if (k == 0) try golden.expectMatches(b, "widgets_list_dark") else try golden.expectMatches(b, "widgets_list_light");
        }
    }
}

test "golden: a tree list and a wrapped label at 1.25 and 1.5 scale, clipped between pixels" {
    const std = @import("std");
    const t_ui = @import("test_ui.zig");
    const golden = @import("../render/golden.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const names = [_][]const u8{ "src", "ui", "list.zig", "editor", "build.zig" };
    const depths = [_]usize{ 0, 1, 2, 1, 0 };
    const nodes = [_]ListRow.Node{ .open, .open, .leaf, .closed, .leaf };
    for ([_]f32{ 1.25, 1.5 }) |s| {
        var sel: usize = 2;
        var f = try t.frame(@round(200 * s), @round(130 * s), s);
        // Logical pixels that land between device pixels: the list's
        // scroll clip and the label's clip have fractional edges.
        var l = try beginList(&f, @src(), .{ .x = 3 * s, .y = 3 * s, .w = 150 * s, .h = 63.3 * s }, names.len, &sel, .{ .label = "Files", .tree = true });
        while (try l.next()) |row| {
            try label(&f, try row.disclosure(depths[row.index], nodes[row.index]), names[row.index], .{});
        }
        _ = try l.end();
        try label(&f, .{ .x = 7 * s, .y = 72 * s, .w = 125 * s, .h = 46.3 * s }, "A label clipped to its box, wrapping onto lines it cuts.", .{ .wrap = true });
        const b = try t.render(&f);
        defer std.testing.allocator.free(b.pixels);
        if (s == 1.25) try golden.expectMatches(b, "widgets_scaled_125") else try golden.expectMatches(b, "widgets_scaled_150");
    }
}

test "golden: a command palette filtering, dark and light" {
    const std = @import("std");
    const t_ui = @import("test_ui.zig");
    const golden = @import("../render/golden.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const items = [_]PaletteItem{
        .{ .label = "open_file", .detail = "Ctrl+O" },
        .{ .label = "save", .detail = "Ctrl+S" },
        .{ .label = "find_next", .detail = "F3" },
        .{ .label = "proof" },
    };
    for ([_]@import("../core/theme.zig").Theme{ .dark, .light }, 0..) |theme, k| {
        t.ui.theme = theme;
        var open = true;
        var query: std.ArrayList(u8) = .empty;
        defer query.deinit(std.testing.allocator);
        // Open, then type: the field focused, two matches, the first selected.
        for (0..3) |n| {
            if (n == 1) t_ui.typeText(&t.ui, "of");
            if (n == 2) t.ui.clock_ms += 1200; // faded in (#413), the caret a blink on
            var f = try t.frame(360, 160, 1);
            _ = try palette(&f, @src(), &open, std.testing.allocator, &query, &items, .{ .placeholder = "Run a command" });
            if (n < 2) {
                try f.end();
                continue;
            }
            const b = try t.render(&f);
            defer std.testing.allocator.free(b.pixels);
            if (k == 0) try golden.expectMatches(b, "widgets_palette_dark") else try golden.expectMatches(b, "widgets_palette_light");
        }
    }
}

pub const combobox = combobox_mod.combobox;
pub const multiSelect = combobox_mod.multiSelect;
pub const multiSelectContent = combobox_mod.multiSelectContent;
pub const ComboboxOptions = combobox_mod.Options;
pub const ComboboxResult = combobox_mod.Result;
pub const ComboboxChange = combobox_mod.Change;

pub const contextMenu = menu_mod.contextMenu;
/// A menu the app opens itself, below an anchor (#763): `open` set by
/// the app (a key, a command), its first item highlighted, the keys back
/// to `owner` as it closes.
pub const popupMenu = menu_mod.popupMenu;
pub const dropdown = menu_mod.dropdown;
pub const menuBar = menu_mod.menuBar;
pub const MenuItem = menu_mod.Item;
pub const Menu = menu_mod.Menu;
pub const MenuChoice = menu_mod.Choice;
pub const MenuPick = menu_mod.Pick;
pub const MenuOptions = menu_mod.Options;

pub const beginDialog = dialog_mod.beginDialog;
pub const DialogView = dialog_mod.DialogView;
pub const DialogOptions = dialog_mod.Options;

pub const tooltip = tooltip_mod.tooltip;
pub const TooltipOptions = tooltip_mod.Options;

pub const titleBar = window_mod.titleBar;
pub const titleBarHeight = window_mod.titleBarHeight;
pub const dragArea = window_mod.dragArea;
pub const windowControls = window_mod.windowControls;
/// The window controls the desktop puts at the start of a title bar
/// (GNOME's `close,minimize,maximize:`). An app with its own title bar
/// calls it with `windowControls`, one at each end.
pub const windowControlsStart = window_mod.windowControlsStart;
pub const resizeBorders = window_mod.resizeBorders;
pub const WindowOptions = window_mod.Options;

test "#413: under run, transitions ask for frames while they move and none after; reduced motion asks for none" {
    const std = @import("std");
    const t_ui = @import("test_ui.zig");
    const Headless = @import("../platform/headless/Window.zig");
    for ([_]bool{ false, true }) |reduced| {
        var t: t_ui.TestUi = undefined;
        try t.init();
        defer t.deinit();
        t.ui.reduced_motion = reduced;
        var w: Headless = try .open(std.testing.allocator, 200, 100, 1);
        defer w.close();
        const App = struct {
            frames: usize = 0,
            open: bool = true,
            fn build(app: *@This(), f: *@import("../core/Ui.zig").Frame) !void {
                app.frames += 1;
                _ = try button(f, @src(), .{ .x = 10, .y = 10, .w = 80, .h = 30 }, "OK", .{});
                if (try beginPopup(f, @src(), &app.open, .{ .x = 100, .y = 10, .w = 40, .h = 20 }, 80, 40, .{})) |pop| try pop.end();
            }
        };
        var app: App = .{};
        // The pointer comes to rest on the button as the popup opens.
        w.inject(.{ .pointer_motion = .{ .x = 20, .y = 20 } });
        w.advance(10_000);
        try t.ui.run(std.testing.io, &w, &app, App.build);
        if (reduced) {
            try std.testing.expect(app.frames <= 4);
        } else {
            // Paced by the window (16 ms) over 200 ms, then idle until
            // the window's time ran out: no frames while nothing moves.
            try std.testing.expect(app.frames > 10 and app.frames < 25);
        }
        try std.testing.expect(t.ui.frames_shown < app.frames);
    }
}

test "#432 golden: tabs scrolled to the chosen one, a closable tab hovered (#735: file icons), a tall menu scrolled with its bar; dark, light, high contrast" {
    const std = @import("std");
    const t_ui = @import("test_ui.zig");
    const golden = @import("../render/golden.zig");
    const Frame = @import("../core/Ui.zig").Frame;
    const Rect = @import("../render/DrawList.zig").Rect;
    const Scene = struct {
        fn build(f: *Frame) !void {
            const docs = [_][]const u8{ "Getting started", "Installation", "Configuration", "Keyboard shortcuts", "Release notes" };
            var chosen: usize = 4;
            _ = try tabBar(f, @src(), .{ .x = 0, .y = 0, .w = 230, .h = 32 }, &docs, &chosen, .{ .closable = true });
            var first: usize = 0;
            _ = try tabBar(f, @src(), .{ .x = 0, .y = 40, .w = 230, .h = 32 }, &.{ "main.zig", "Ui.zig", "README" }, &first, .{ .closable = true, .icons = &.{ @import("../icons/lucide.zig").file_code, @import("../icons/lucide.zig").file_code } }); // #735: README none
            var options: [30][]const u8 = undefined;
            for (&options, 0..) |*o, k| o.* = try std.fmt.allocPrint(f.arena, "Option {d}", .{k});
            var sel: usize = 20;
            const at: Rect = .{ .x = 250, .y = 160, .w = 130, .h = 30 };
            _ = try dropdown(f, @src(), at, &options, &sel, .{ .label = "Many" });
            try f.end();
        }
    };
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true; // settled at once: no fades, no glides
    const names = .{ "tabs_menu_scrolled_dark", "tabs_menu_scrolled_light", "tabs_menu_scrolled_high_contrast_dark", "tabs_menu_scrolled_high_contrast_light" };
    inline for (names, 0..) |name, k| {
        t.ui.theme = if (k % 2 == 0) .dark else .light;
        t.ui.high_contrast = k >= 2;
        var f = try t.frame(400, 200, 1);
        try Scene.build(&f);
        t_ui.click(&t.ui, 315, 175); // opens the dropdown
        f = try t.frame(400, 200, 1);
        try Scene.build(&f);
        // The pointer on Ui.zig's tab: its close button shows.
        t.ui.addEvent(.{ .pointer_motion = .{ .x = 130, .y = 56 } });
        f = try t.frame(400, 200, 1);
        try Scene.build(&f);
        f = try t.frame(400, 200, 1);
        try Scene.build(&f);
        const b = try t.render(&f);
        defer std.testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
        // Closed for the next theme.
        t_ui.key(&t.ui, .escape);
        f = try t.frame(400, 200, 1);
        try Scene.build(&f);
    }
}

test "#1001: a text area's atomic ranges are named, as its other options' types" {
    const atomic: []const TextAreaAtomic = &.{.{ .start = 0, .end = 1 }};
    const opts: TextAreaOptions = .{ .atomic = atomic };
    try @import("std").testing.expectEqual(@as(usize, 1), opts.atomic.len);
}
