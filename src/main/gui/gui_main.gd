class_name GuiMain
extends Control
## Main GUI controller for the application.
##
## Coordinates all UI components including editors, projects,
## asset library, and settings management.


## Theme source constant.
const theme_source := preload("res://theme/theme.gd")
const SIDEBAR_BASE_WIDTH := 276.0
const SIDEBAR_TITLE_FONT_SIZE := 30.0
const SIDEBAR_ANIMATION_DURATION := 0.24
const WINDOW_BASE_MIN_SIZE := Vector2(700, 370)

## Install Editor modal, an overlay above the sidebar and the pages.
@export var _remote_editors: RemoteEditorsControl
## Installs page (local editors) reference.
@export var _local_editors: LocalEditorsControl
## Projects control reference.
@export var _projects: ProjectsControl
## Asset lib projects control reference.
@export var _asset_lib_projects: AssetLibProjects
## Godots releases control reference.
@export var _godots_releases: GodotsReleasesControl
## Auto updates control reference.
@export var _auto_updates: AutoUpdates
## Asset download control reference.
@export var _asset_download: PackedScene
## Sidebar nav control reference.
@export var _sidebar_nav: BoxContainer
## News control reference.
@export var _news: Control
## Tab container control reference.
@export var _tab_container: TabContainer

var _on_exit_tree_callbacks: Array[Callable] = []
var _local_remote_switch_context: LocalRemoteEditorsSwitchContext
var _local_editors_service: LocalEditors.List
var _projects_service: Projects.List
## Adds and removes the export templates of installed editors; the Installs rows show
## its jobs.
var _templates_jobs: ExportTemplatesJobs
var _quick_update_running := false

## Tracks which tabs have finished their heavy init.
var _initialized: Dictionary[Control, bool] = {}
## Tracks which tabs are currently being initialized (prevents double-init races).
var _initializing: Dictionary[Control, bool] = {}
## Loading overlay nodes for deferred tabs.
var _loading_overlays: Dictionary[Control, Control] = {}
## Tabs queued for background initialization.
var _pending_background_inits: Array[Control] = []
## Whether the background init coroutine is already running.
var _background_init_active := false

@onready var _gui_base: Panel = get_node("%GuiBase")
@onready var _main_v_box: VBoxContainer = get_node("%MainVBox")
@onready var _version_button: LinkButton = %VersionButton
@onready var _update_button: NotificationsButton = %UpdateButton
@onready var _settings_button: Button = %SettingsButton
@onready var _sidebar_slot: Control = %SidebarSlot
@onready var _sidebar_surface: Panel = %SidebarSurface
@onready var _sidebar_panel: PanelContainer = %SidebarPanel
@onready var _sidebar_toggle_rail: Panel = %SidebarHandleRail
@onready var _sidebar_toggle_button: Button = %SidebarToggleButton

var _sidebar_collapsed_cache: ConfigFileValue
var _sidebar_tween: Tween
var _sidebar_expanded_width := SIDEBAR_BASE_WIDTH
var _sidebar_handle_width := 32.0
var _sidebar_collapsed := false
var _sidebar_is_rtl := false


func _ready() -> void:
	get_tree().root.files_dropped.connect(func(files: PackedStringArray) -> void:
		if len(files) == 0:
			return
		var file := files[0].simplify_path()
		if file.ends_with("project.godot"):
			_projects.import(file)
		elif file.ends_with(".zip"):
			var zip_reader := ZIPReader.new()
			var unzip_err := zip_reader.open(file)
			if unzip_err != OK:
				zip_reader.close()
				return
			var has_project_godot_file := Array(zip_reader.get_files()).any(
				func(x: String) -> bool: return x.get_file() == "project.godot"
			)
			if has_project_godot_file:
				_projects.install_zip(
					zip_reader,
					file.get_file().replace(".zip", "").capitalize()
				)
			else:
				zip_reader.close()
				# The folders the archive is in do not tell the editor's version.
				_remote_editors.install_zip(
					file, 
					file.get_file().replace(".zip", ""), 
					EditorNameGuesser.guess_editor_name(file.get_file().replace(".zip", ""))
				)
		else:
			_local_editors.import(EditorNameGuesser.guess_editor_name(file), file)
	)
	
	# Sidebar navigation buttons
	_sidebar_nav.add_child(SidebarNavButton.new("ProjectList", tr("Projects"), _tab_container, [_projects]))
	_sidebar_nav.add_child(SidebarNavButton.new("AssetLib", tr("Asset Library"), _tab_container, [_asset_lib_projects]))
	_sidebar_nav.add_child(SidebarNavButton.new("GodotMonochrome", tr("Installs"), _tab_container, [_local_editors]))
	var _news_nav_button := SidebarNavButton.new("Script", tr("News"), _tab_container, [_news])
	_sidebar_nav.add_child(_news_nav_button)
	(_news as NewsControl).has_unread_changed.connect(func(has_unread: bool) -> void:
		_news_nav_button.set_has_badge(has_unread)
	)

	_gui_base.set(
		"theme_override_styles/panel",
		get_theme_stylebox("Background", "EditorStyles")
	)
	_gui_base.set_anchor(SIDE_RIGHT, Control.ANCHOR_END)
	_gui_base.set_anchor(SIDE_BOTTOM, Control.ANCHOR_END)
	_gui_base.set_end(Vector2.ZERO)
	
	var window_border_margin := get_theme_constant("window_border_margin", "Editor")
	if OS.has_feature("macos"):
		window_border_margin = roundi(window_border_margin * Config.edscale)
	_main_v_box.set_anchors_and_offsets_preset(
		Control.PRESET_FULL_RECT, 
		Control.PRESET_MODE_MINSIZE, 
		window_border_margin
	)
	# No gap between custom title bar and main content (Editor top_bar_separation is for editor chrome).
	_main_v_box.add_theme_constant_override("separation", 0)

	# Draw one continuous sidebar surface. The centered handle overlays its
	# content-side edge, so selected navigation rows reach the content boundary.
	var sidebar_style := get_theme_stylebox(
		"SidebarPanel", "EditorStyles"
	).duplicate() as StyleBox
	var panel_style := sidebar_style.duplicate() as StyleBox
	var rail_style := sidebar_style.duplicate() as StyleBox
	var content_side := SIDE_LEFT if is_layout_rtl() else SIDE_RIGHT
	if panel_style is StyleBoxFlat:
		(panel_style as StyleBoxFlat).set_border_width(content_side, 0)
	if rail_style is StyleBoxFlat:
		var flat_rail_style := rail_style as StyleBoxFlat
		flat_rail_style.bg_color = Color.TRANSPARENT
		flat_rail_style.shadow_color = Color.TRANSPARENT
		for side: Side in [SIDE_LEFT, SIDE_TOP, SIDE_RIGHT, SIDE_BOTTOM]:
			if side != content_side:
				flat_rail_style.set_border_width(side, 0)
		for corner: Corner in [
			CORNER_TOP_LEFT,
			CORNER_TOP_RIGHT,
			CORNER_BOTTOM_RIGHT,
			CORNER_BOTTOM_LEFT,
		]:
			flat_rail_style.set_corner_radius(corner, 0)
	_sidebar_surface.add_theme_stylebox_override("panel", sidebar_style)
	_sidebar_panel.add_theme_stylebox_override("panel", panel_style)
	_sidebar_toggle_rail.add_theme_stylebox_override("panel", rail_style)

	var sidebar_logo := %SidebarLogo as Control
	var ed := float(Config.edscale)
	var logo_side := roundi(58.0 * ed)
	var logo_sq := Vector2(logo_side, logo_side)
	sidebar_logo.custom_minimum_size = logo_sq
	sidebar_logo.set(&"custom_maximum_size", logo_sq)
	var logo_title_row := sidebar_logo.get_parent() as HBoxContainer
	logo_title_row.add_theme_constant_override("separation", roundi(12.0 * ed))
	var sidebar_top_margin := logo_title_row.get_parent() as MarginContainer
	sidebar_top_margin.add_theme_constant_override("margin_left", roundi(14.0 * ed))
	sidebar_top_margin.add_theme_constant_override("margin_top", roundi(10.0 * ed))
	sidebar_top_margin.add_theme_constant_override("margin_right", roundi(14.0 * ed))
	sidebar_top_margin.add_theme_constant_override("margin_bottom", roundi(10.0 * ed))

	var sidebar_title := %SidebarTitle as Label
	sidebar_title.text = tr("Dots")
	sidebar_title.tooltip_text = tr("Dots Version Manager")
	sidebar_title.add_theme_font_override("font", get_theme_font("bold", "EditorFonts"))
	sidebar_title.add_theme_font_size_override(
		"font_size", roundi(SIDEBAR_TITLE_FONT_SIZE * ed)
	)
	var title_col := get_theme_color("font_color", "Editor").lerp(
		get_theme_color("mono_color", "Editor"), 0.2
	)
	sidebar_title.add_theme_color_override("font_color", title_col)
	_setup_sidebar_toggle()

	_remote_editors.installed.connect(func(name: String, path: String) -> void:
		_local_editors.add(name, path)
	)
	_remote_editors.set_templates_jobs(_templates_jobs)
	_local_editors.export_templates_requested.connect(_remote_editors.open_manage_templates)

	# Remembered by page name: indices shift when a page is added or removed.
	var main_current_tab := Cache.smart_value(
		self, "main_current_tab_name", true
	)
	_tab_container.tab_changed.connect(func(_tab: int) -> void:
		var ctl := _tab_container.get_current_tab_control()
		main_current_tab.put(str(ctl.name))
		if ctl == _local_editors:
			_remote_editors.sync_stable_download_buttons_if_idle()
		if _initialized.has(ctl) and not _initialized[ctl]:
			_on_tab_needs_init(ctl)
	)
	var last_tab := _tab_by_name(main_current_tab.ret("") as String)
	if last_tab:
		_tab_container.current_tab = _tab_container.get_tab_idx_from_control(last_tab)

	_local_editors.editor_download_pressed.connect(_local_remote_switch_context.go_to_remote)

	_local_editors.recommended_stable_download_requested.connect(_on_local_latest_stable_download)

	_local_editors.editor_inventory_changed.connect(func(has_any: bool) -> void:
		_remote_editors.set_has_installed_editors(has_any)
		_remote_editors.set_installed_editors(_local_editors_service.all())
		if not has_any:
			_remote_editors.force_reset_recommended_stable_state()
	)
	_remote_editors.recommended_stable_download_busy.connect(func(busy: bool) -> void:
		_local_editors.set_recommended_stable_download_busy(busy)
	)

	_version_button.text = Config.VERSION
	_version_button.underline = LinkButton.UNDERLINE_MODE_NEVER
	_version_button.focus_mode = Control.FOCUS_NONE
	_version_button.tooltip_text = tr("Current version")
	_update_button.icon = get_theme_icon("Reload", "EditorIcons")
	_update_button.tooltip_text = tr("Download and install latest update")
	
	# Settings button in sidebar
	_settings_button.flat = true
	_settings_button.text = tr("Settings")
	_settings_button.tooltip_text = tr("Settings")
	_settings_button.alignment = HORIZONTAL_ALIGNMENT_LEFT
	_settings_button.icon_alignment = HORIZONTAL_ALIGNMENT_LEFT
	_settings_button.vertical_icon_alignment = VERTICAL_ALIGNMENT_CENTER
	_settings_button.icon = get_theme_icon("Tools", "EditorIcons")
	_settings_button.theme_type_variation = "SidebarBottomButton"
	_settings_button.pressed.connect(func() -> void:
		($Settings as SettingsWindow).raise_settings()
	)
	
	_local_editors_service.load()
	_projects_service.load()

	_projects.init(_projects_service, _local_editors_service)
	_initialized[_projects] = true

	_setup_deferred_loading()

	_projects.manage_tags_requested.connect(_popup_manage_tags)
	_local_editors.manage_tags_requested.connect(_popup_manage_tags)

	_use_ctx().add(self, %CommandViewer)


func _tab_by_name(tab_name: String) -> Control:
	for tab: Node in _tab_container.get_children():
		if tab is Control and str(tab.name) == tab_name:
			return tab as Control
	return null


func _setup_sidebar_toggle() -> void:
	_sidebar_collapsed_cache = Cache.smart_value(self, "sidebar_collapsed", true)

	_sidebar_is_rtl = is_layout_rtl()
	var ed := float(Config.edscale)
	var toggle_width := roundf(32.0 * ed)
	var toggle_height := roundf(42.0 * ed)
	# The scene default keeps the editor preview readable, but must not prevent
	# compact UI scales from using their scaled sidebar width at runtime.
	_sidebar_panel.custom_minimum_size.x = 0.0
	_sidebar_expanded_width = maxf(
		SIDEBAR_BASE_WIDTH * ed,
		_sidebar_panel.get_combined_minimum_size().x
	)
	_sidebar_panel.custom_minimum_size.x = _sidebar_expanded_width
	_sidebar_handle_width = toggle_width
	_sidebar_toggle_rail.custom_minimum_size.x = _sidebar_handle_width
	_sidebar_toggle_button.custom_minimum_size = Vector2(
		toggle_width, toggle_height
	)
	_layout_sidebar_panel()

	_sidebar_toggle_button.pressed.connect(func() -> void:
		_set_sidebar_collapsed(not _sidebar_collapsed)
	)
	_sidebar_toggle_rail.gui_input.connect(_on_sidebar_toggle_rail_gui_input)
	_apply_sidebar_collapsed(
		_sidebar_collapsed_cache.ret(false) as bool,
		false
	)


func _set_sidebar_collapsed(collapsed: bool) -> void:
	if collapsed == _sidebar_collapsed and _sidebar_tween == null:
		return
	_sidebar_collapsed_cache.put(collapsed)
	_apply_sidebar_collapsed(collapsed, true)


func _on_sidebar_toggle_rail_gui_input(event: InputEvent) -> void:
	if not _sidebar_collapsed:
		return
	var should_open := false
	if event is InputEventMouseButton:
		var mouse_event := event as InputEventMouseButton
		should_open = (
			mouse_event.button_index == MOUSE_BUTTON_LEFT
			and mouse_event.pressed
		)
	elif event is InputEventScreenTouch:
		should_open = (event as InputEventScreenTouch).pressed
	if not should_open:
		return
	_sidebar_toggle_rail.accept_event()
	_set_sidebar_collapsed(false)
	_sidebar_toggle_button.grab_focus()


func _apply_sidebar_collapsed(collapsed: bool, animate: bool) -> void:
	if _sidebar_tween != null and _sidebar_tween.is_valid():
		_sidebar_tween.kill()
	_sidebar_tween = null
	_sidebar_collapsed = collapsed
	_sidebar_panel.visible = true
	_update_sidebar_toggle_button(collapsed)

	var target_width := (
		_sidebar_handle_width if collapsed else _sidebar_expanded_width
	)
	if not animate:
		_set_sidebar_slot_width(target_width)
		_sidebar_panel.visible = not collapsed
		return

	_sidebar_tween = create_tween()
	_sidebar_tween.set_trans(Tween.TRANS_CUBIC).set_ease(Tween.EASE_IN_OUT)
	_sidebar_tween.tween_method(
		_set_sidebar_slot_width,
		_sidebar_slot.custom_minimum_size.x,
		target_width,
		SIDEBAR_ANIMATION_DURATION
	)
	_sidebar_tween.finished.connect(func() -> void:
		_sidebar_tween = null
		_set_sidebar_slot_width(target_width)
		_sidebar_panel.visible = not collapsed
	)


func _layout_sidebar_panel() -> void:
	var panel_anchor := 0.0 if _sidebar_is_rtl else 1.0
	_sidebar_panel.set_anchor(SIDE_LEFT, panel_anchor)
	_sidebar_panel.set_anchor(SIDE_RIGHT, panel_anchor)
	_sidebar_toggle_rail.set_anchor(SIDE_LEFT, panel_anchor)
	_sidebar_toggle_rail.set_anchor(SIDE_RIGHT, panel_anchor)
	_sidebar_toggle_rail.set_offset(
		SIDE_LEFT,
		0.0 if _sidebar_is_rtl else -_sidebar_handle_width
	)
	_sidebar_toggle_rail.set_offset(
		SIDE_RIGHT,
		_sidebar_handle_width if _sidebar_is_rtl else 0.0
	)


func _set_sidebar_slot_width(width: float) -> void:
	var clamped_width := clampf(
		width, _sidebar_handle_width, _sidebar_expanded_width
	)
	_sidebar_slot.custom_minimum_size.x = clamped_width
	var collapse_progress := inverse_lerp(
		_sidebar_expanded_width,
		_sidebar_handle_width,
		clamped_width
	)
	var panel_shift := _sidebar_handle_width * collapse_progress
	_sidebar_panel.set_offset(
		SIDE_LEFT,
		panel_shift if _sidebar_is_rtl else -_sidebar_expanded_width - panel_shift
	)
	_sidebar_panel.set_offset(
		SIDE_RIGHT,
		_sidebar_expanded_width + panel_shift if _sidebar_is_rtl else -panel_shift
	)


func _update_sidebar_toggle_button(collapsed: bool) -> void:
	var points_toward_content := collapsed != _sidebar_is_rtl
	_sidebar_toggle_button.icon = get_theme_icon(
		"ArrowRight" if points_toward_content else "ArrowLeft",
		"EditorIcons"
	)
	var accessible_label := tr(
		"Show sidebar" if collapsed else "Hide sidebar"
	)
	_sidebar_toggle_button.tooltip_text = accessible_label
	_sidebar_toggle_button.accessibility_name = accessible_label
	_sidebar_toggle_rail.tooltip_text = accessible_label if collapsed else ""
	_sidebar_toggle_rail.mouse_filter = (
		Control.MOUSE_FILTER_PASS if collapsed else Control.MOUSE_FILTER_IGNORE
	)
	_sidebar_toggle_rail.mouse_default_cursor_shape = (
		Control.CURSOR_POINTING_HAND if collapsed else Control.CURSOR_ARROW
	)


func _on_local_latest_stable_download() -> void:
	await _remote_editors.request_latest_stable_editor_download()


func _notification(what: int) -> void:
	if NOTIFICATION_APPLICATION_FOCUS_OUT == what:
		OS.low_processor_usage_mode_sleep_usec = 100000
	elif NOTIFICATION_APPLICATION_FOCUS_IN == what:
		OS.low_processor_usage_mode_sleep_usec = ProjectSettings.get(
			"application/run/low_processor_mode_sleep_usec"
		)
		_remote_editors.sync_stable_download_buttons_if_idle()


func _enter_tree() -> void:
	TranslationServer.set_locale(Config.language.ret("en") as String)
	theme_source.set_scale(Config.edscale)
	theme = theme_source.create_custom_theme(null)
	
	var window := get_window()
	# When embedded, the editor owns the game view's size and position.
	var embedded := Engine.is_embedded_in_editor()
	var scale_factor := maxf(1, Config.edscale * 0.75)
	if scale_factor > 1 and not embedded:
		var window_size := DisplayServer.window_get_size()
		var screen_rect := DisplayServer.screen_get_usable_rect(DisplayServer.window_get_current_screen())
		
		window_size *= scale_factor
		
		DisplayServer.window_set_size(window_size)
		if screen_rect.size != Vector2i():
			var window_position := Vector2i(
				screen_rect.position.x + int((screen_rect.size.x - window_size.x) / 2.0),
				screen_rect.position.y + int((screen_rect.size.y - window_size.y) / 2.0)
			)
			DisplayServer.window_set_position(window_position)

	# The sidebar needs the extra vertical room at compact UI scales; width is
	# kept responsive by the wrapping list toolbars.
	window.min_size = WINDOW_BASE_MIN_SIZE * Config.edscale
	if Config.remember_window_size.ret() and not embedded:
		var rect := Config.last_window_rect.ret(Rect2i(
			window.position,
			window.min_size
		)) as Rect2i
		if DisplayServer.get_screen_from_rect(rect) != -1:
			window.size = rect.size
			window.position = rect.position
	
	_local_remote_switch_context = LocalRemoteEditorsSwitchContext.new(
		_local_editors,
		_remote_editors,
		_tab_container
	)
	_local_remote_switch_context.editor_download_requested.connect(
		_on_project_editor_download_requested
	)
	
	_local_editors_service = LocalEditors.List.new(
		Config.EDITORS_CONFIG_PATH
	)
	_projects_service = Projects.List.new(
		Config.PROJECTS_CONFIG_PATH,
		_local_editors_service,
		preload("res://assets/default_project_icon.svg")
	)
	
	if _templates_jobs == null:
		_templates_jobs = ExportTemplatesJobs.new()
		_templates_jobs.name = "ExportTemplatesJobs"
		add_child(_templates_jobs)
	# A removed editor's job has no row left to show it, and an editor added later at
	# that path is another one.
	_local_editors_service.editor_removed.connect(_templates_jobs.dismiss)

	_use_ctx().add(self, _local_remote_switch_context)
	_use_ctx().add(self, _local_editors_service)
	_use_ctx().add(self, _projects_service)
	_use_ctx().add(self, _templates_jobs)
	
	_on_exit_tree_callbacks.append(func() -> void:
		_local_editors_service.cleanup()
		_projects_service.cleanup()
		
		_use_ctx().erase(self, _local_editors_service)
		_use_ctx().erase(self, _projects_service)
		_use_ctx().erase(self, _local_remote_switch_context)
		_use_ctx().erase(self, _templates_jobs)
	)


func _use_ctx() -> UseContextAutoload:
	return Context as UseContextAutoload


func _exit_tree() -> void:
	for callback in _on_exit_tree_callbacks:
		callback.call()
	# An embedded run's rect is the editor's game view, not a window to restore.
	if not Engine.is_embedded_in_editor():
		var window := get_window()
		Config.last_window_rect.put(Rect2i(window.position, window.size))


func _setup_deferred_loading() -> void:
	var deferred_tabs: Array[Control] = [_local_editors, _asset_lib_projects, _godots_releases, _news]
	for tab in deferred_tabs:
		_create_loading_overlay(tab)
		_initialized[tab] = false

	var current_tab := _tab_container.get_current_tab_control()
	if current_tab in deferred_tabs:
		# If the user last left the app on a deferred tab, init it immediately
		# so they don't see a perpetual "Loading..." overlay.
		_initialize_tab(current_tab)

	for tab in deferred_tabs:
		if not _initialized.get(tab, false):
			_pending_background_inits.append(tab)
	_start_background_init()


func _create_loading_overlay(tab: Control) -> void:
	var center := CenterContainer.new()
	center.name = "LoadingOverlay"
	center.mouse_filter = Control.MOUSE_FILTER_IGNORE
	if tab is Container:
		center.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		center.size_flags_vertical = Control.SIZE_EXPAND_FILL
	else:
		center.set_anchors_preset(Control.PRESET_FULL_RECT)

	var label := Label.new()
	label.text = tr("Loading...")
	label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	label.add_theme_font_size_override("font_size", int(20 * Config.EDSCALE))
	label.add_theme_color_override("font_color", get_theme_color("font_color", "Editor"))

	center.add_child(label)
	tab.add_child(center)
	_loading_overlays[tab] = center


func _show_loading_overlay(tab: Control) -> void:
	var overlay: Control = _loading_overlays.get(tab) as Control
	if not overlay:
		return
	# For Container tabs, hide other children so the overlay fills the whole space.
	if tab is Container:
		for child: Node in tab.get_children():
			if child != overlay and child is Control:
				(child as Control).visible = false
	overlay.visible = true


func _hide_loading_overlay(tab: Control) -> void:
	var overlay: Control = _loading_overlays.get(tab) as Control
	if not overlay:
		return
	overlay.visible = false
	# Restore visibility of other children in Container tabs.
	if tab is Container:
		for child: Node in tab.get_children():
			if child != overlay and child is Control:
				(child as Control).visible = true


func _initialize_tab(tab: Control) -> void:
	if _initialized.get(tab, false) or _initializing.get(tab, false):
		return
	_initializing[tab] = true

	_show_loading_overlay(tab)
	# Only yield a frame when the tab is visible so the overlay actually renders.
	# Background-init of off-screen tabs doesn't need this delay.
	if tab.is_visible_in_tree():
		await get_tree().process_frame

	if tab == _local_editors:
		# The Install Editor modal puts its download rows on the Installs page.
		_remote_editors.init(_local_editors.add_download_item)
		_local_editors.init(_local_editors_service)
		_remote_editors.sync_stable_download_buttons_if_idle()
	elif tab == _asset_lib_projects:
		_setup_asset_lib_projects()
	elif tab == _godots_releases:
		_setup_godots_releases()
	elif tab == _news:
		# News self-initializes on visibility change.
		pass

	_hide_loading_overlay(tab)
	_initializing[tab] = false
	_initialized[tab] = true


func _on_project_editor_download_requested(
	version_hint: String, require_mono: bool, on_installed: Callable
) -> void:
	# The modal gets its downloads area when the Installs page initializes.
	while not _initialized.get(_local_editors, false):
		await get_tree().process_frame
	_remote_editors.request_editor_download(version_hint, require_mono, on_installed)


func _start_background_init() -> void:
	if _background_init_active:
		return
	_background_init_active = true
	while _pending_background_inits.size() > 0:
		var frame_start := Time.get_ticks_usec()
		while _pending_background_inits.size() > 0:
			var tab := _pending_background_inits[0]
			_initialize_tab(tab)
			var idx := _pending_background_inits.find(tab)
			if idx != -1:
				_pending_background_inits.remove_at(idx)
			# Budget ~8 ms per frame so cheap tabs can batch together
			# while heavy tabs still yield promptly.
			if Time.get_ticks_usec() - frame_start > 8000:
				break
		await get_tree().process_frame
	_background_init_active = false


func _on_tab_needs_init(tab: Control) -> void:
	var idx := _pending_background_inits.find(tab)
	if idx != -1:
		_pending_background_inits.remove_at(idx)
	_initialize_tab(tab)


# TODO type


func _popup_manage_tags(item_tags: Array, all_tags: Array, on_confirm: Callable) -> void:
	var manage_tags := $ManageTags as ManageTagsControl
	manage_tags.popup_centered(Vector2(500, 0) * Config.edscale)
	manage_tags.init(item_tags, all_tags, on_confirm)


func _setup_asset_lib_projects() -> void:
	var version_src := GodotVersionOptionButton.SrcGithubYml.new(
		RemoteEditorsTreeDataSourceGithub.YmlSourceGithub.new()
	)
#	var version_src = GodotVersionOptionButton.SrcMock.new(["4.1"])
	
	var request := HTTPRequest.new()
	add_child(request)
	var asset_lib_factory := AssetLib.FactoryDefault.new(request)
	
	var category_src := AssetCategoryOptionButton.SrcRemote.new()
	
	_asset_lib_projects.download_requested.connect(func(item: AssetLib.Item, icon: Texture2D) -> void:
		var asset_download := _asset_download.instantiate() as AssetDownload
		(%DownloadsContainer as DownloadsContainer).add_download_item(asset_download)
		if icon != null:
			asset_download.icon.texture = icon
		asset_download.start(
			item.download_url, 
			(Config.downloads_path.ret() as String) + "/", 
			"project.zip",
			item.title
		)
		asset_download.downloaded.connect(func(abs_zip_path: String) -> void:
			if not item.download_hash.is_empty():
				var download_hash := FileAccess.get_sha256(abs_zip_path)
				if item.download_hash != download_hash:
					asset_download.set_status(tr("Failed SHA-256 hash check"))
					var error := tr("Bad download hash, assuming file has been tampered with.") + "\n"
					error += tr("Expected:") + " " + item.download_hash + "\n" + tr("Got:") + " " + download_hash
					asset_download.popup_error_dialog(error)
					return
			var zip_reader := ZIPReader.new()
			var unzip_err := zip_reader.open(abs_zip_path)
			if unzip_err != OK:
				zip_reader.close()
				return
			_projects.install_zip(
				zip_reader,
				item.title
			)
		)
	)
	
	_asset_lib_projects.init(
		asset_lib_factory,
		category_src,
		version_src,
#		RemoteImageSrc.AlwaysBroken.new(self)
		RemoteImageSrc.LoadFileBuffer.new(
#			RemoteImageSrc.FileByUrlSrcAsIs.new(),
			RemoteImageSrc.FileByUrlCachedEtag.new(),
			self.get_theme_icon("FileBrokenBigThumb", "EditorIcons")
		)
	)


func _setup_godots_releases() -> void:
	var godots_releases := GodotsReleases.Default.new(
		GodotsReleases.SrcGithub.new()
	)
	var godots_downloads := GodotsDownloads.Default.new(
		(%DownloadsContainer as DownloadsContainer),
		_asset_download
	)
	var godots_install: GodotsInstall.I
	if OS.has_feature("template"):
		godots_install = GodotsInstall.Default.new(
			OS.get_executable_path(),
			get_tree()
		)
	else:
		godots_install = GodotsInstall.Forbidden.new(self)
	godots_install.cleanup_previous_update()

	var update_cache := GodotsRecentReleases.Cached.new(
		GodotsRecentReleases.Default.new(godots_releases)
	)
	update_cache.invalidate()
	_auto_updates.init(
		update_cache, 
		func() -> void:
			_run_quick_update(godots_releases, godots_downloads, godots_install)
	)
	_godots_releases.init(
		godots_releases,
		godots_downloads,
		godots_install
	)


func _run_quick_update(
	releases: GodotsReleases.I,
	downloads: GodotsDownloads.I,
	installer: GodotsInstall.I,
) -> void:
	if _quick_update_running:
		return
	_quick_update_running = true
	_update_button.disabled = true
	@warning_ignore("redundant_await")
	await releases.async_load()
	for release in releases.all():
		if not release.is_ready_to_update:
			continue
		for asset in release.assets:
			if asset.is_godots_bin_for_current_platform(installer.is_appimage()):
				downloads.download(
					asset.browser_download_url,
					func(abs_update_path: String) -> void:
						var install_error := installer.install(abs_update_path)
						if install_error != OK:
							_show_update_message(tr("The update could not be installed (error %d).") % install_error)
						_quick_update_running = false
						_update_button.disabled = false
				)
				return
	_show_update_message(tr("No new compatible update found."))
	_quick_update_running = false
	_update_button.disabled = false


func _show_update_message(message: String) -> void:
	var dialog := AcceptDialog.new()
	dialog.visibility_changed.connect(func() -> void:
		if not dialog.visible:
			dialog.queue_free()
	)
	dialog.dialog_text = message
	add_child(dialog)
	dialog.popup_centered()


class _BadgeDot extends Control:
	func _init() -> void:
		mouse_filter = Control.MOUSE_FILTER_IGNORE
	
	func _draw() -> void:
		var r := minf(size.x, size.y) * 0.5
		draw_circle(Vector2(r, r), r, Color(0.95, 0.2, 0.2))


class SidebarNavButton extends Button:
	var _icon_name: String
	var _badge: Control
	
	func _init(icon: String, text: String, tab_container: TabContainer, tab_controls: Array) -> void:
		_icon_name = icon
		self.text = text
		self.toggle_mode = true
		self.focus_mode = Control.FOCUS_NONE
		self.alignment = HORIZONTAL_ALIGNMENT_LEFT
		self.icon_alignment = HORIZONTAL_ALIGNMENT_LEFT
		self.vertical_icon_alignment = VERTICAL_ALIGNMENT_CENTER
		self.theme_type_variation = "SidebarNavButton"
		
		self.pressed.connect(func() -> void:
			var idx := tab_controls.find(tab_container.get_current_tab_control())
			idx = wrapi(idx + 1, 0, len(tab_controls))
			tab_container.current_tab = tab_container.get_tab_idx_from_control(tab_controls[idx] as Control)
			set_pressed_no_signal(true)
		)
		tab_container.tab_changed.connect(func(idx: int) -> void:
			set_pressed_no_signal(
				tab_controls.any(func(tab_control: Control) -> bool: 
					return tab_container.get_tab_idx_from_control(tab_control) == idx\
				)
			)
		)
		
		self.ready.connect(func() -> void:
			set_pressed_no_signal(
				tab_controls.any(func(tab_control: Control) -> bool: 
					return tab_container.get_tab_idx_from_control(tab_control) == tab_container.current_tab\
				)
			)
			add_theme_font_override("font", get_theme_font("main_button_font", "EditorFonts"))
			add_theme_font_size_override("font_size", get_theme_font_size("main_button_font_size", "EditorFonts"))
			
			var dot_size := 8.0
			_badge = _BadgeDot.new()
			_badge.set_anchors_preset(Control.PRESET_TOP_RIGHT)
			_badge.offset_left = -(dot_size + 2.0)
			_badge.offset_top = 4.0
			_badge.offset_right = -2.0
			_badge.offset_bottom = dot_size + 4.0
			_badge.visible = false
			add_child(_badge)
		)
	
	func set_has_badge(value: bool) -> void:
		if _badge != null:
			_badge.visible = value
	
	func _notification(what: int) -> void:
		if what == NOTIFICATION_THEME_CHANGED:
			if _icon_name:
				self.icon = get_theme_icon(_icon_name, "EditorIcons")
